import XCTest
@testable import Coast

/// The Watch's trip workout and trip transport.
final class WatchTripDeskTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_800_000_000)

    /// The Watch app around the desk, making the calls `WatchRideController` makes, with a workout that starts and ends
    /// on cue. Only the desk's owner survives a kill, as only it is saved.
    private struct WatchApp {
        var desk: WatchTripDesk
        var phase = WatchWorkoutPhase.idle
        var rideLinked = false
        private(set) var taps: [WatchNav.Tap.Kind] = []
        /// Each end asked of the workout: true when it ends without saving.
        private(set) var ends: [Bool] = []
        private(set) var starts = 0

        init(owner: WatchWorkoutOwner? = nil, next: WatchWorkoutOwner? = nil) { desk = WatchTripDesk(owner: owner, next: next) }

        mutating func perform(_ command: WatchTripDesk.Command) {
            switch command {
            case .none: break
            case .start:
                starts += 1
                phase = .starting
            case .end(let discard):
                // RideWorkout.end ends only a running workout.
                guard phase == .running else { return }
                ends.append(discard)
                phase = .ending
            }
        }

        mutating func phoneStart(_ now: Date, activity: UInt? = nil) {
            perform(desk.phoneStart(now: now, phase: phase, activity: activity))
        }
        mutating func riderStart(_ now: Date) {
            desk.riderStart(now: now)
            starts += 1
            phase = .starting
        }
        mutating func run(_ now: Date) {
            phase = .running
            perform(desk.running(now: now))
        }
        mutating func finish(_ now: Date) {
            phase = .idle
            perform(desk.ended(now: now))
        }
        mutating func receive(_ nav: WatchNav, _ now: Date) throws {
            let result = desk.receive(try nav.encoded(), now: now, phase: phase, rideLinked: rideLinked)
            if let tap = result.tap { taps.append(tap) }
            perform(result.command)
        }
        mutating func check(_ now: Date) { perform(desk.check(now: now, phase: phase, rideLinked: rideLinked)) }
        /// The workout couldn't start: HealthKit refused, or the session failed.
        mutating func failStart(_ now: Date) {
            phase = .idle
            perform(desk.startFailed(now: now))
        }
        /// The launch's recovery found no workout.
        mutating func noWorkoutToRecover(_ now: Date) { perform(desk.nothingRecovered(now: now)) }
        mutating func rideEnded() {
            rideLinked = false
            perform(desk.rideEnded())
        }

        /// Killed and relaunched: the saved owner comes back from disk, nothing else.
        func relaunched() throws -> WatchApp {
            let saved = try JSONDecoder().decode(WatchWorkoutOwner?.self, from: JSONEncoder().encode(desk.owner))
            let next = try JSONDecoder().decode(WatchWorkoutOwner?.self, from: JSONEncoder().encode(desk.next))
            return WatchApp(owner: saved, next: next)
        }

        /// Recovery found the workout still running.
        mutating func recover(_ now: Date) {
            phase = .running
            perform(desk.recovered(now: now, rideLinked: rideLinked))
        }
    }

    private func live(_ trip: UUID, _ sequence: Int64, at: Date, attempt: Int? = 1, tap: WatchNav.Tap? = nil) -> WatchNav {
        var nav = WatchNav(trip: trip, sequence: sequence, sentAt: at, validUntil: at + 10, leg: .skate, title: "Skate to Kent Ave",
                           symbol: "arrow.up", distance: "200 ft", text: "Turn left", progress: 0.2, tap: tap)
        nav.path = [.init(lat: 40.7, lon: -74), .init(lat: 40.71, lon: -74)]
        nav.position = .init(lat: 40.705, lon: -74)
        nav.workout = true
        nav.attempt = attempt
        return nav
    }

    private func end(_ trip: UUID, _ sequence: Int64, at: Date, attempt: Int? = 1,
                     tap: WatchNav.Tap.Kind? = .turn) -> WatchNav {
        .end(trip: trip, sequence: sequence, at: at, text: "You’ve arrived", tap: tap.map { .init(id: "end", kind: $0) },
             workout: true, attempt: attempt)
    }

    // MARK: Start and end, in any order (R3)

    /// The trip's first packet and the phone's start can reach the Watch in either order. Either way the trip holds the
    /// workout, and its end ends it, saved.
    func testBothOrdersOfStartAndFirstPacketGiveTheTripItsWorkout() throws {
        let trip = UUID()
        var packetFirst = WatchApp()
        try packetFirst.receive(live(trip, 1, at: at), at)
        packetFirst.phoneStart(at + 1)
        packetFirst.run(at + 2)
        XCTAssertEqual(packetFirst.desk.owner?.trip, trip)
        try packetFirst.receive(end(trip, 9, at: at + 60), at + 60)
        XCTAssertEqual(packetFirst.ends, [false])

        var startFirst = WatchApp()
        startFirst.phoneStart(at)
        startFirst.run(at + 1)
        try startFirst.receive(live(trip, 1, at: at + 2), at + 2)
        XCTAssertEqual(startFirst.desk.owner?.trip, trip)
        try startFirst.receive(end(trip, 9, at: at + 60), at + 60)
        XCTAssertEqual(startFirst.ends, [false])
    }

    /// Start a walk and end it at once. The end that comes while the workout still starts ends it as soon as it runs.
    func testAnEndWhileTheWorkoutStartsEndsItOnceItRuns() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        try app.receive(live(trip, 1, at: at), at)
        try app.receive(end(trip, 2, at: at + 1), at + 1)
        XCTAssertEqual(app.ends, [], "Still starting")
        app.run(at + 2)
        XCTAssertEqual(app.ends, [false], "Ended as soon as it ran")
    }

    /// Both packets came before the late start: nothing claims it, so it ends unsaved after the claim window, never
    /// running on without a timer.
    func testALateStartAfterTheTripEndedEndsUnsaved() throws {
        let trip = UUID()
        var app = WatchApp()
        try app.receive(live(trip, 1, at: at), at)
        try app.receive(end(trip, 2, at: at + 1), at + 1)
        app.phoneStart(at + 3)
        app.run(at + 4)
        XCTAssertNil(app.desk.owner?.trip, "An ended trip doesn't claim it")
        XCTAssertEqual(app.desk.nextCheck, at + 4 + WatchTripDesk.claimWindow, "From when it runs")
        app.check(at + 4 + WatchTripDesk.claimWindow - 1)
        XCTAssertEqual(app.ends, [])
        app.check(at + 4 + WatchTripDesk.claimWindow)
        XCTAssertEqual(app.ends, [true], "Ended without saving")
    }

    /// A second phone start while the workout starts or runs reuses it: Apple Watch runs one workout at a time.
    func testADuplicateStartReusesTheWorkout() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.phoneStart(at + 1)
        app.run(at + 2)
        try app.receive(live(trip, 1, at: at + 2), at + 2)
        app.phoneStart(at + 3)
        XCTAssertEqual(app.starts, 1)
        XCTAssertEqual(app.desk.owner?.trip, trip)
    }

    // MARK: A silent phone (R3, N2)

    /// The phone opened the workout and never said a word: it ends unsaved after the claim window, counted from when
    /// it runs.
    func testAStartThePhoneNeverFollowsUpEndsUnsaved() {
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at + 1)
        app.check(at + 1 + WatchTripDesk.claimWindow)
        XCTAssertEqual(app.ends, [true])
    }

    /// A claimed trip whose phone went quiet for 30 min, killed or out of reach: its workout ends, saved.
    func testAQuietPhoneEndsTheTripWorkoutAfterHalfAnHour() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        app.check(at + WatchTripDesk.quiet - 1)
        XCTAssertEqual(app.ends, [])
        app.check(at + WatchTripDesk.quiet)
        XCTAssertEqual(app.ends, [false])
    }

    /// A long ride underground: no fix, so no turn and no distance reach the Watch. The phone's keep-alive every
    /// 10 min holds the trip's workout; the 30 min silence counts from the last one.
    func testKeepAlivesHoldTheTripWorkoutThroughALongSilence() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        XCTAssertLessThan(WatchNav.keepAlive * 2, WatchTripDesk.quiet, "A missed keep-alive is forgiven")
        for (index, minute) in [0.0, 10, 20, 30, 40, 50, 60].enumerated() {
            let sent = at + minute * 60
            try app.receive(live(trip, Int64(index + 1), at: sent), sent)
            app.check(sent + WatchNav.keepAlive)
        }
        XCTAssertEqual(app.ends, [], "Never ended while the keep-alives came")
        app.check(at + 3600 + WatchTripDesk.quiet)
        XCTAssertEqual(app.ends, [false], "30 min after the last keep-alive, the phone is gone")
    }

    // MARK: Whose end (R3)

    /// A late end from another trip, before or after the trip claims the workout, ends nothing.
    func testAStaleEndFromAnotherTripEndsNothing() throws {
        let old = UUID(), trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(end(old, 50, at: at + 1), at + 1)
        XCTAssertEqual(app.ends, [], "Not claimed yet: another trip's end isn't this one's")
        try app.receive(live(trip, 1, at: at + 2), at + 2)
        try app.receive(end(old, 60, at: at + 3), at + 3)
        XCTAssertEqual(app.ends, [])
        XCTAssertEqual(app.desk.owner?.trip, trip)
    }

    /// A workout the rider started on the Watch is theirs: a trip that reuses it never holds it, so the trip's end or
    /// a quiet phone never ends it.
    func testATripNeverHoldsAWorkoutTheRiderStarted() throws {
        let trip = UUID()
        var app = WatchApp()
        app.riderStart(at)
        app.run(at)
        app.phoneStart(at + 1)
        try app.receive(live(trip, 1, at: at + 1), at + 1)
        XCTAssertNil(app.desk.owner?.trip)
        app.check(at + WatchTripDesk.quiet + 60)
        try app.receive(end(trip, 9, at: at + 60), at + 60)
        XCTAssertEqual(app.ends, [])
        XCTAssertNil(app.desk.nextCheck, "No timer runs on the rider's own workout")
    }

    /// A ride still recording when the trip ends keeps the workout: the ride's own end ends it, as for any ride.
    func testATripEndingDuringARideLeavesTheWorkoutToTheRide() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        app.rideLinked = true
        try app.receive(end(trip, 2, at: at + 60), at + 60)
        app.check(at + WatchTripDesk.quiet + 60)
        XCTAssertEqual(app.ends, [], "The ride keeps it")
        app.rideEnded()
        XCTAssertEqual(app.ends, [false], "and ends it")
    }

    /// A ride on the way that ends mid-trip leaves the workout to the trip.
    func testARideEndingMidTripLeavesTheWorkoutToTheTrip() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        app.rideLinked = true
        app.check(at + 10)
        app.rideEnded()
        XCTAssertEqual(app.ends, [])
        try app.receive(end(trip, 9, at: at + 600), at + 600)
        XCTAssertEqual(app.ends, [false])
    }

    /// A ride only holds the workout while its link stands. The link can go without a ride-ended packet, as when Coast
    /// on the Watch is killed: the saved ride doesn't hold the workout after that, so the phone's silence still ends it,
    /// saved, as a ride.
    func testARideGoneWithoutItsEndLeavesNoWorkoutRunningForever() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        app.rideLinked = true
        app.check(at + 10)
        try app.receive(end(trip, 2, at: at + 60), at + 60)
        XCTAssertEqual(app.ends, [], "The ride keeps it")

        var relaunched = try app.relaunched()
        relaunched.recover(at + 120)
        XCTAssertEqual(relaunched.desk.owner?.ride, false, "No link after the kill")
        XCTAssertEqual(relaunched.ends, [], "Not at once: the ride may still be recording")
        let due = try XCTUnwrap(relaunched.desk.nextCheck, "A timer still runs")
        XCTAssertEqual(due, at + 60 + WatchTripDesk.quiet, "From the phone's last word")
        relaunched.check(due)
        XCTAssertEqual(relaunched.ends, [false], "Ended, and saved: it was a ride")

        // In the running app too: a link gone quiet without its end lets the trip's timer run again.
        var running = WatchApp()
        running.phoneStart(at)
        running.run(at)
        try running.receive(live(trip, 1, at: at), at)
        running.rideLinked = true
        running.check(at + 10)
        running.rideLinked = false
        running.check(at + 20)
        XCTAssertEqual(running.desk.owner?.ride, false)
        XCTAssertEqual(running.desk.nextCheck, at + 10 + WatchTripDesk.quiet, "From the link's last word")
    }

    /// The phone ride's join comes while the trip's workout still starts: it can't take the workout from the trip.
    func testAPhoneRideJoiningWhileTheTripsWorkoutStartsLeavesItToTheTrip() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        try app.receive(live(trip, 1, at: at), at)
        XCTAssertEqual(app.phase, .starting)
        XCTAssertFalse(app.desk.rideJoin(now: at + 1, phase: app.phase), "Nothing to start")
        XCTAssertEqual(app.desk.owner?.kind, .phone)
        XCTAssertEqual(app.desk.owner?.trip, trip)
        app.run(at + 2)
        try app.receive(end(trip, 9, at: at + 60), at + 60)
        XCTAssertEqual(app.ends, [false], "The trip's end still ends it")

        var idle = WatchApp()
        XCTAssertTrue(idle.desk.rideJoin(now: at, phase: idle.phase), "With no workout, the join starts one")
        XCTAssertEqual(idle.desk.owner?.kind, .rider)
    }

    /// A start that fails lets its owner go, so no timer wakes for it.
    func testAFailedStartLetsItsOwnerGo() {
        var app = WatchApp()
        app.phoneStart(at)
        app.failStart(at + 5)
        XCTAssertNil(app.desk.owner)
        XCTAssertNil(app.desk.nextCheck)

        // And if the failure was missed, the first check finds no workout and lets it go.
        var missed = WatchApp()
        missed.phoneStart(at)
        missed.phase = .idle
        missed.check(at + WatchTripDesk.claimWindow)
        XCTAssertNil(missed.desk.owner)
        XCTAssertNil(missed.desk.nextCheck, "No wake every second")
    }

    /// Health authorization can take longer than the claim window. The window counts from when the workout runs.
    func testTheClaimWindowCountsFromRunning() throws {
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at + 100)
        app.check(at + WatchTripDesk.claimWindow)
        XCTAssertEqual(app.ends, [], "Not yet: it has run for 20 s")
        try app.receive(live(UUID(), 1, at: at + 110), at + 110)
        XCTAssertNotNil(app.desk.owner?.trip, "Claimed by its trip")
    }

    /// The launch's recovery finds no workout just as a phone start comes in: the start keeps its owner, and only the
    /// owner saved before the launch goes.
    func testNoWorkoutToRecoverLeavesANewStartItsOwner() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        var relaunched = try app.relaunched()
        // HealthKit hands over a start before the workout's own task has begun.
        _ = relaunched.desk.phoneStart(now: at + 60, phase: .idle)
        relaunched.noWorkoutToRecover(at + 61)
        XCTAssertEqual(relaunched.desk.owner?.since, at + 60, "The new start's owner stays")

        var quiet = try app.relaunched()
        quiet.noWorkoutToRecover(at + 61)
        XCTAssertNil(quiet.desk.owner, "The saved owner goes")
    }

    // MARK: Delivery order (R3)

    /// The application context, without the tap, can come before the live message of the same packet. Its state counts
    /// once and its tap still plays, once; for an end too, which ends the workout once.
    func testTheContextArrivingFirstStillTapsAndEndsOnce() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        let turn = live(trip, 5, at: at, tap: .init(id: "1.2.approach", kind: .turn))
        try app.receive(turn.contextEntry, at)
        try app.receive(turn, at + 1)
        try app.receive(turn, at + 1)
        XCTAssertEqual(app.taps, [.turn])
        let last = end(trip, 9, at: at + 60, tap: .alert)
        try app.receive(last.contextEntry, at + 60)
        try app.receive(last, at + 61)
        try app.receive(last, at + 62)
        XCTAssertEqual(app.taps, [.turn, .alert], "The end's tap once")
        XCTAssertEqual(app.ends, [false], "The end once")
        XCTAssertNil(app.desk.showing(at: at + 62))
    }

    /// An end older than the Watch keeps a trip says nothing new.
    func testAnEndTooOldToMatterIsIgnored() throws {
        var inbox = WatchNavInbox()
        let late = end(UUID(), 9, at: at)
        XCTAssertNil(inbox.receive(try late.encoded(), now: at + WatchNav.forgetAfter))
        XCTAssertNil(inbox.latest)
    }

    // MARK: Killed on the Watch (R3)

    /// Killed and relaunched: the saved owner arms the silence timeout at launch, and recovery ends a workout whose
    /// phone has gone quiet.
    func testRecoveryAfterAKillEndsAWorkoutThePhoneWentQuietOn() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        var relaunched = try app.relaunched()
        XCTAssertEqual(relaunched.desk.nextCheck, at + WatchTripDesk.quiet, "Armed at launch")
        relaunched.recover(at + WatchTripDesk.quiet + 1)
        XCTAssertEqual(relaunched.ends, [false])
    }

    /// Recovered while the phone still follows the trip, then its end arrives through the context on activation.
    func testRecoveryAfterAKillStillEndsWithTheTrip() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 1, at: at), at)
        var relaunched = try app.relaunched()
        relaunched.recover(at + 60)
        XCTAssertEqual(relaunched.ends, [])
        try relaunched.receive(end(trip, 9, at: at + 90).contextEntry, at + 120)
        XCTAssertEqual(relaunched.ends, [false])
    }

    /// The end came while the workout started, then Coast was killed: recovery ends it.
    func testAnEndPendingAtAKillEndsTheRecoveredWorkout() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        try app.receive(live(trip, 1, at: at), at)
        try app.receive(end(trip, 2, at: at + 1), at + 1)
        var relaunched = try app.relaunched()
        relaunched.recover(at + 5)
        XCTAssertEqual(relaunched.ends, [false])
    }

    /// After a relaunch the inbox is empty, so a late end of an earlier attempt gets through it. The saved attempt
    /// keeps it from ending the resumed trip's workout.
    func testAnEarlierAttemptsLateEndAfterAKillEndsNothing() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 30, at: at, attempt: 2), at)
        var relaunched = try app.relaunched()
        relaunched.recover(at + 60)
        try relaunched.receive(end(trip, 20, at: at - 5, attempt: 1), at + 61)
        XCTAssertEqual(relaunched.ends, [])
        XCTAssertEqual(relaunched.desk.owner?.trip, trip)
    }

    /// No workout to recover: the saved owner goes.
    func testARelaunchWithNoWorkoutLetsTheOwnerGo() throws {
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        var relaunched = try app.relaunched()
        relaunched.finish(at + 60)
        XCTAssertNil(relaunched.desk.owner)
        XCTAssertNil(relaunched.desk.nextCheck)
    }

    // MARK: A start while the last workout ends (N2)

    /// Resume a moment after an automatic end: the end has the workout ending when the resumed trip's packets and its
    /// start reach the Watch. The start waits for the end, then runs, and the resumed trip holds it.
    func testAResumeWhileTheWorkoutEndsGetsItsOwnWorkout() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 10, at: at), at)
        try app.receive(end(trip, 20, at: at + 60, tap: .alert), at + 60)
        XCTAssertEqual(app.phase, .ending)
        try app.receive(live(trip, 30, at: at + 61, attempt: 2), at + 61)
        app.phoneStart(at + 62)
        XCTAssertEqual(app.starts, 1, "Not reused: it is ending")
        app.finish(at + 63)
        XCTAssertEqual(app.starts, 2, "Started once the old one ended")
        app.run(at + 64)
        XCTAssertEqual(app.desk.owner?.trip, trip)
        XCTAssertEqual(app.desk.owner?.attempt, 2)
        try app.receive(end(trip, 40, at: at + 600, attempt: 2), at + 600)
        XCTAssertEqual(app.ends, [false, false], "Its own end ends it")
    }

    /// Coast on the Watch is killed in the seconds a start waits for the last workout to end. The waiting start is
    /// saved with its activity, so the relaunch starts it once the old one is finished or found gone.
    func testAStartWaitingForAnEndSurvivesAKill() throws {
        let trip = UUID(), walking = UInt(52)
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 10, at: at), at)
        try app.receive(end(trip, 20, at: at + 60), at + 60)
        XCTAssertEqual(app.phase, .ending)
        try app.receive(live(trip, 30, at: at + 61, attempt: 2), at + 61)
        app.phoneStart(at + 62, activity: walking)
        XCTAssertNotNil(app.desk.next)

        // Recovery finds the old session stopped and finishes it.
        var finished = try app.relaunched()
        finished.phase = .ending
        finished.finish(at + 90)
        XCTAssertEqual(finished.starts, 1, "The waiting start goes")
        XCTAssertEqual(finished.desk.owner?.activity, walking, "As a walk")
        XCTAssertEqual(finished.desk.owner?.trip, trip, "Claimed by the resumed trip")
        XCTAssertEqual(finished.desk.owner?.attempt, 2)

        // Or finds nothing left to recover.
        var gone = try app.relaunched()
        gone.noWorkoutToRecover(at + 90)
        XCTAssertEqual(gone.starts, 1)
        XCTAssertEqual(gone.desk.owner?.activity, walking)
    }

    /// A saved waiting start is only good while its trip could still hold it. Opened by
    /// hand hours later, the Watch starts nothing on its own and saves nothing to Health.
    func testAStaleWaitingStartNeverStartsLater() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 10, at: at), at)
        try app.receive(end(trip, 20, at: at + 60), at + 60)
        try app.receive(live(trip, 30, at: at + 61, attempt: 2), at + 61)
        app.phoneStart(at + 62)
        XCTAssertNotNil(app.desk.next)

        var claimed = try app.relaunched()
        claimed.noWorkoutToRecover(at + 61 + WatchTripDesk.quiet + 1)
        XCTAssertEqual(claimed.starts, 0, "Its trip went quiet long ago")
        XCTAssertNil(claimed.desk.owner)
        XCTAssertNil(claimed.desk.next)

        // A start no trip ever claimed is stale after the claim window.
        var lone = WatchApp()
        lone.phoneStart(at)
        lone.run(at)
        lone.phase = .ending
        lone.phoneStart(at + 5)
        XCTAssertNotNil(lone.desk.next)
        var later = try lone.relaunched()
        later.noWorkoutToRecover(at + 5 + WatchTripDesk.claimWindow + 1)
        XCTAssertEqual(later.starts, 0)
        XCTAssertNil(later.desk.owner)

        // Within the window it still goes, as above.
        var soon = try lone.relaunched()
        soon.noWorkoutToRecover(at + 30)
        XCTAssertEqual(soon.starts, 1)
    }

    // MARK: The Watch's answer to the phone (R3)

    private func ack(_ state: WatchWorkoutAck.State, _ trip: UUID?, _ attempt: Int?, _ at: Date) -> WatchWorkoutAck {
        WatchWorkoutAck(state: state, trip: trip, attempt: attempt, at: at)
    }

    /// The phone's start runs: the Watch says so for the trip that claimed it, once per trip and attempt.
    func testTheWatchSaysItsTripWorkoutRuns() throws {
        let trip = UUID()
        var app = WatchApp()
        try app.receive(live(trip, 1, at: at), at)
        app.phoneStart(at + 1)
        XCTAssertEqual(app.desk.takeAcks(), [], "Not before it runs")
        app.run(at + 2)
        XCTAssertEqual(app.desk.takeAcks(), [ack(.running, trip, 1, at + 2)])
        try app.receive(live(trip, 2, at: at + 3), at + 3)
        XCTAssertEqual(app.desk.takeAcks(), [], "Once")

        // A start that runs before its trip's first packet says nothing until the trip claims it: an answer naming no
        // trip could be another trip's.
        var early = WatchApp()
        early.phoneStart(at)
        early.run(at + 1)
        XCTAssertEqual(early.desk.takeAcks(), [], "No answer without its trip and attempt")
        try early.receive(live(trip, 1, at: at + 2), at + 2)
        XCTAssertEqual(early.desk.takeAcks(), [ack(.running, trip, 1, at + 2)])

        // A Resume reusing the running workout is a new attempt: it hears too.
        try early.receive(live(trip, 3, at: at + 4, attempt: 2), at + 4)
        XCTAssertEqual(early.desk.takeAcks(), [ack(.running, trip, 2, at + 4)])
    }

    /// The phone's start couldn't run, Health refused on the Watch or the session failed: the Watch says so, so the
    /// phone stops promising turns with the wrist down.
    func testTheWatchSaysItsTripWorkoutCouldntStart() throws {
        let trip = UUID()
        var app = WatchApp()
        try app.receive(live(trip, 1, at: at), at)
        app.phoneStart(at + 1)
        app.failStart(at + 2)
        XCTAssertEqual(app.desk.takeAcks(), [ack(.refused, trip, 1, at + 2)])

        var rider = WatchApp()
        rider.riderStart(at)
        rider.failStart(at + 1)
        rider.riderStart(at + 2)
        rider.run(at + 3)
        XCTAssertEqual(rider.desk.takeAcks(), [], "The rider's own workout is nobody's business on the phone")
    }

    /// A start that fails before its trip's first packet names no trip. The refusal waits for the
    /// first trip packet within the claim window and goes out with its trip and attempt; a new start drops it.
    func testARefusalBeforeTheTripsPacketWaitsForItsTrip() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.failStart(at + 1)
        XCTAssertEqual(app.desk.takeAcks(), [], "Nothing anonymous")
        try app.receive(live(trip, 1, at: at + 2), at + 2)
        XCTAssertEqual(app.desk.takeAcks(), [ack(.refused, trip, 1, at + 2)])
        try app.receive(live(trip, 2, at: at + 3), at + 3)
        XCTAssertEqual(app.desk.takeAcks(), [], "Once")

        var late = WatchApp()
        late.phoneStart(at)
        late.failStart(at + 1)
        try late.receive(live(trip, 1, at: at + 2 + WatchTripDesk.claimWindow), at + 2 + WatchTripDesk.claimWindow)
        XCTAssertEqual(late.desk.takeAcks(), [], "Too late to be that start's trip")

        var again = WatchApp()
        again.phoneStart(at)
        again.failStart(at + 1)
        again.phoneStart(at + 2)
        try again.receive(live(trip, 1, at: at + 3), at + 3)
        XCTAssertFalse(again.desk.takeAcks().contains { $0.state == .refused }, "A new start isn't the refused one")
    }

    /// A's end comes while A's workout is still starting, then B starts and B's packet comes before
    /// collection begins. The pending end stays A's: the session ends as it runs, B is never told it runs on it, and B
    /// waits through A's shutdown, then starts and is told once its own session runs.
    func testAnOldEndWhileStartingNeverEndsTheNextTrip() throws {
        let a = UUID(), b = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        try app.receive(live(a, 10, at: at + 1), at + 1)
        try app.receive(end(a, 20, at: at + 2), at + 2)
        XCTAssertEqual(app.phase, .starting)
        app.phoneStart(at + 3)
        try app.receive(live(b, 1, at: at + 4), at + 4)
        app.run(at + 5)
        XCTAssertEqual(app.ends, [false], "A's end ends A's session as it runs")
        XCTAssertEqual(app.desk.takeAcks(), [], "Nobody is told it runs on a session that is ending")
        XCTAssertEqual(app.desk.next?.trip, b, "B waits through A's shutdown")
        app.finish(at + 6)
        XCTAssertEqual(app.starts, 2, "B gets its own session")
        XCTAssertEqual(app.desk.owner?.trip, b)
        app.run(at + 7)
        XCTAssertEqual(app.desk.takeAcks(), [ack(.running, b, 1, at + 7)])
        try app.receive(live(b, 2, at: at + 8), at + 8)
        XCTAssertEqual(app.ends, [false], "B's session runs on")
    }

    /// A's end comes while A's workout is starting, B starts, then A's start fails. That failure is A's,
    /// whose trip is over: it is never told to B, which starts and runs as its own.
    func testAFailedStartOfAnEndedTripIsNeverToldToTheNextOne() throws {
        let a = UUID(), b = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        try app.receive(live(a, 10, at: at + 1), at + 1)
        try app.receive(end(a, 20, at: at + 2), at + 2)
        app.phoneStart(at + 3)
        try app.receive(live(b, 1, at: at + 4), at + 4)
        app.failStart(at + 5)
        XCTAssertEqual(app.starts, 2, "B gets its own session")
        try app.receive(live(b, 2, at: at + 6), at + 6)
        XCTAssertFalse(app.desk.takeAcks().contains { $0.state == .refused }, "A's failure isn't B's")
        app.run(at + 7)
        XCTAssertEqual(app.desk.takeAcks(), [ack(.running, b, 1, at + 7)])

        // Nothing queued: the next trip's packet within the window isn't refused either.
        var alone = WatchApp()
        alone.phoneStart(at)
        try alone.receive(live(a, 10, at: at + 1), at + 1)
        try alone.receive(end(a, 20, at: at + 2), at + 2)
        alone.failStart(at + 3)
        try alone.receive(live(b, 1, at: at + 4), at + 4)
        XCTAssertFalse(alone.desk.takeAcks().contains { $0.state == .refused }, "A's failure isn't B's")
    }

    /// The same when the start comes before the resumed trip's first packet.
    func testAStartBeforeTheResumedTripsPacketsStillGetsTheWorkout() throws {
        let trip = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(trip, 10, at: at), at)
        try app.receive(end(trip, 20, at: at + 60), at + 60)
        app.phoneStart(at + 61)
        app.finish(at + 62)
        app.run(at + 63)
        try app.receive(live(trip, 30, at: at + 64, attempt: 2), at + 64)
        XCTAssertEqual(app.desk.owner?.trip, trip)
        XCTAssertEqual(app.starts, 2)
    }

    /// A new trip started while one is live: the phone ends the old trip, then starts the new one. The new trip gets
    /// its own workout once the old one has ended.
    func testANewTripStartedWhileOneIsLiveGetsItsOwnWorkout() throws {
        let old = UUID(), new = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(old, 10, at: at), at)
        try app.receive(end(old, 20, at: at + 1), at + 1)
        app.phoneStart(at + 2)
        try app.receive(live(new, 1, at: at + 2), at + 2)
        app.finish(at + 3)
        app.run(at + 4)
        XCTAssertEqual(app.desk.owner?.trip, new)
        try app.receive(end(new, 9, at: at + 60), at + 60)
        XCTAssertEqual(app.ends, [false, false])
    }

    /// The new trip ended before the old workout did: nothing is left to start.
    func testATripThatEndsWhileItsStartWaitsStartsNothing() throws {
        let old = UUID(), new = UUID()
        var app = WatchApp()
        app.phoneStart(at)
        app.run(at)
        try app.receive(live(old, 10, at: at), at)
        try app.receive(end(old, 20, at: at), at)
        app.phoneStart(at + 1)
        try app.receive(live(new, 1, at: at + 1), at + 1)
        try app.receive(end(new, 2, at: at + 2), at + 2)
        app.finish(at + 3)
        XCTAssertEqual(app.starts, 1)
        XCTAssertNil(app.desk.owner)
    }

    // MARK: Transport (R5, N3)

    /// A trip's end says who, which message, that it ended and why, and what the workout needs: nothing of a place.
    func testAnEndCarriesNoPlace() throws {
        let trip = UUID()
        let last = WatchNav.end(trip: trip, sequence: 9, at: at, text: "Trip ended · Trip ran too long",
                                tap: .init(id: "end", kind: .alert), workout: true, attempt: 3)
        let decoded = try JSONDecoder().decode(WatchNav.self, from: last.encoded())
        XCTAssertTrue(decoded.ended)
        XCTAssertEqual(decoded.trip, trip)
        XCTAssertEqual(decoded.sequence, 9)
        XCTAssertEqual(decoded.text, "Trip ended · Trip ran too long")
        XCTAssertEqual(decoded.workout, true)
        XCTAssertEqual(decoded.attempt, 3)
        XCTAssertEqual(decoded.tap?.kind, .alert)
        XCTAssertEqual(decoded.title, "")
        XCTAssertTrue(decoded.path.isEmpty)
        XCTAssertNil(decoded.position)
        XCTAssertNil(decoded.distance)
        XCTAssertNil(decoded.transit)
        XCTAssertNil(decoded.status)
    }

    /// Coordinates and stations go only in live messages: the context keeps the leg without them.
    func testTheContextKeepsNoPlace() throws {
        var nav = live(UUID(), 1, at: at, tap: .init(id: "1", kind: .turn))
        nav.transit = .init(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: 2)
        let entry = try JSONDecoder().decode(WatchNav.self, from: nav.contextEntry.encoded())
        XCTAssertTrue(entry.path.isEmpty)
        XCTAssertNil(entry.position)
        XCTAssertNil(entry.transit)
        XCTAssertNil(entry.tap)
        // Its words name streets and stations too: only the leg stays.
        XCTAssertEqual(entry.title, "Skating")
        XCTAssertEqual(entry.text, "Check iPhone")
        XCTAssertNil(entry.distance)
        XCTAssertNil(entry.status)
        XCTAssertEqual(entry.trip, nav.trip)
        XCTAssertEqual(entry.workout, true)
        XCTAssertEqual(entry.attempt, nav.attempt)
        var walking = nav
        walking.leg = .walk
        XCTAssertEqual(walking.contextEntry.title, "Walking")
        walking.leg = .transit
        XCTAssertEqual(walking.contextEntry.title, "On transit")
    }

    /// Anything queued with a place, words included, is what Forget and a trip's end cancel. An end holds none.
    func testOnlyAnEndIsFreeOfPlace() {
        let trip = UUID()
        XCTAssertTrue(live(trip, 1, at: at).holdsPlace)
        var words = live(trip, 1, at: at)
        words.path = []
        words.position = nil
        XCTAssertTrue(words.holdsPlace, "A title and turn name streets")
        XCTAssertFalse(end(trip, 9, at: at).holdsPlace)
        var titled = end(trip, 9, at: at)
        titled.title = "Bedford Av"
        XCTAssertTrue(titled.holdsPlace, "An older phone's end with a station")
    }

    /// The context changes with the leg, not with every turn, so its updates don't follow the rider's moves.
    func testTheContextChangesOnlyWithTheLeg() {
        let trip = UUID()
        var outbox = WatchNavOutbox()
        _ = outbox.send(live(trip, 1, at: at), active: true, reachable: true)
        var turn = live(trip, 2, at: at + 1)
        turn.title = "Skate to Bedford Av"
        XCTAssertEqual(outbox.send(turn, active: true, reachable: true), [.message(turn)], "A new street: same context")
        var walk = live(trip, 3, at: at + 2)
        walk.leg = .walk
        XCTAssertEqual(outbox.send(walk, active: true, reachable: true), [.message(walk), .context(walk.contextEntry)])
    }

    /// Live packets go only while the Watch is reachable and are never queued. An end goes live and queued, so it
    /// arrives even when the live message is lost; the context then holds the end.
    func testOnlyTheEndIsQueuedAndItIsAlsoSentLive() {
        let trip = UUID()
        var outbox = WatchNavOutbox()
        let first = live(trip, 1, at: at, tap: .init(id: "1", kind: .turn))
        XCTAssertEqual(outbox.send(first, active: true, reachable: true), [.message(first), .context(first.contextEntry)])
        let second = live(trip, 2, at: at + 1)
        XCTAssertEqual(outbox.send(second, active: true, reachable: true), [.message(second)], "Same leg: the context stands")
        XCTAssertEqual(outbox.send(live(trip, 3, at: at + 2, tap: .init(id: "2", kind: .turn)), active: true, reachable: false), [],
                       "Out of reach, nothing of a turn or place is queued")
        let last = end(trip, 9, at: at + 60)
        XCTAssertEqual(outbox.send(last, active: true, reachable: true), [.message(last), .queue(last), .context(last.contextEntry)])
        XCTAssertEqual(outbox.send(last, active: true, reachable: false), [.queue(last), .context(last.contextEntry)])
    }

    /// Before the session activates nothing can go: the end waits, then goes queued with the context.
    func testAnEndBeforeActivationGoesOnceActive() {
        let trip = UUID()
        var outbox = WatchNavOutbox()
        let last = end(trip, 9, at: at)
        XCTAssertEqual(outbox.send(last, active: false, reachable: false), [])
        XCTAssertEqual(outbox.activated(), [.queue(last), .context(last.contextEntry)])
        XCTAssertEqual(outbox.activated(), [.context(last.contextEntry)], "Once")
    }

    /// Forget board takes the trip out of the context.
    func testForgetTakesTheTripOutOfTheContext() {
        var outbox = WatchNavOutbox()
        _ = outbox.send(live(UUID(), 1, at: at), active: true, reachable: true)
        XCTAssertEqual(outbox.forget(), [.context(nil)])
        XCTAssertNil(outbox.context)
    }

    // MARK: Heart rate (R4, N4)

    private func trace(from start: Date, minutes: Double) -> HeartRateTrace {
        let slots = Int(minutes * 60 / HeartRateTrace.interval)
        return HeartRateTrace(start: start, bpm: Data(repeating: 120, count: slots))
    }

    /// Shared only with heart rate sharing known to be on and a ride the workout joined, trimmed to that ride: a walk
    /// around the ride shares nothing of itself, and a walking trip alone shares nothing.
    func testHeartRateGoesOnlyForTheJoinedRideTrimmedToIt() throws {
        let walk = trace(from: at, minutes: 40)
        let ride = (at + 600)...(at + 1500)
        var settings = WatchDashboard()
        XCTAssertNil(WatchHeartRate.forRide(walk, ride: nil, settings: settings), "A walking trip, no ride")
        XCTAssertNil(WatchHeartRate.forRide(walk, ride: ride, settings: nil), "Sharing not known")
        settings.showsHeartRate = false
        XCTAssertNil(WatchHeartRate.forRide(walk, ride: ride, settings: settings), "Sharing off")
        settings.showsHeartRate = true
        let shared = try XCTUnwrap(WatchHeartRate.forRide(walk, ride: ride, settings: settings))
        XCTAssertEqual(shared.rideStart, ride.lowerBound, "Named for its ride")
        XCTAssertGreaterThanOrEqual(shared.trace.start, ride.lowerBound)
        XCTAssertLessThanOrEqual(shared.trace.end, ride.upperBound + HeartRateTrace.interval)
    }

    // MARK: The setting's footer (N1, R4)

    private let off = "Off: no workout is saved, and Watch turns arrive only while the Coast Watch app is open."
    private let onSaved = "On: your Watch keeps directions on screen and taps you at turns, even with your wrist down, and each trip is saved to Apple Health as a workout."
    private let onUnsaved = "On: your Watch keeps directions on screen and taps you at turns, even with your wrist down; trips aren’t saved to Apple Health because “Save rides to Health” is off."
    private let tail = "Taps are best effort: one can come late or not at all. Changes apply from your next trip."

    /// It says what happens now: a Health workout only when one is saved, no promise without a Watch or with saving
    /// denied, taps as best effort, and that a change applies from the next trip.
    func testTheTripWorkoutsFooterSaysWhatHappens() {
        func footer(_ tracks: Bool, _ saves: Bool, _ watch: TripWorkoutWatch) -> String {
            WatchDashboard.tripWorkoutsFooter(tracks: tracks, savesToHealth: saves, watch: watch)
        }
        XCTAssertEqual(footer(true, true, .ready), "\(onSaved) \(off) \(tail)", "On")
        XCTAssertEqual(footer(true, false, .ready), "\(onUnsaved) \(off) \(tail)", "Saving off")
        XCTAssertEqual(footer(false, true, .ready), "\(off) \(onSaved) \(tail)", "Off")
        XCTAssertEqual(footer(false, false, .ready), "\(off) \(onUnsaved) \(tail)", "Off, saving off")
        XCTAssertEqual(footer(true, true, .none),
                       "No Apple Watch is paired with this iPhone, so trips don’t use one.")
        XCTAssertEqual(footer(true, true, .notInstalled),
                       "The Coast Watch app isn’t on your Apple Watch, so trips can’t use it.")
        XCTAssertEqual(footer(true, true, .denied),
                       "Apple Health doesn’t allow Coast to save workouts, so trips can’t run as Watch workouts, and Watch turns arrive only while the Coast Watch app is open. Allow it in Settings › Privacy & Security › Health › Coast. Changes apply from your next trip.")
        XCTAssertEqual(footer(false, true, .denied), "\(off) \(onSaved) \(tail)", "Off: nothing was asked of Health")
    }

    // MARK: Demo (R4)

    /// Demo swaps in its own settings but keeps the rider's Watch layout, and never opens a real Watch workout.
    @MainActor
    func testDemoKeepsTheWatchSettingsAndOpensNoWorkout() throws {
        let suite = "WatchTripDeskTests.\(UUID())"
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: storage)
        session.prefs.watchLayout.tracksTrips = false
        session.preview()
        XCTAssertFalse(session.prefs.watchLayout.tracksTrips, "Off stays off in Demo")
        session.prefs.watchLayout.tracksTrips = true
        // The closure the app hands TripSession: nil in Demo, not Off, so a trip begun there fixes no choice.
        let setting = session.tripWorkoutSetting
        XCTAssertNil(setting(), "Demo opens no real Watch workout and decides nothing")
        session.disconnect()
        XCTAssertFalse(session.prefs.watchLayout.tracksTrips, "The rider's own setting after Demo")
        XCTAssertEqual(setting(), false)
        session.prefs.watchLayout.tracksTrips = true
        XCTAssertEqual(setting(), true)
    }
}
