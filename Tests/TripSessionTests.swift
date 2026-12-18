import ActivityKit
import AVFoundation
import CoreLocation
import XCTest
@testable import Coast

/// Stands in for the board session. Records boundaries; never touches a radio. Observable, as `BoardSession` is, so
/// the trip sees a ride land without any view.
@MainActor @Observable
final class FollowRides: TripRideControl {
    var connected = true
    var recording: (id: UUID, trip: UUID?)?
    var awaitingMileage = false
    var link: UUID? = UUID()
    /// Like the real session, a start waits for its mileage reading until `land()`.
    var startWaits = false
    private(set) var boundaries: [MileageBoundary] = []
    private(set) var saved: [TripRecord] = []

    func requestBoundary(_ purpose: MileageBoundary) {
        boundaries.append(purpose)
        switch purpose {
        case .start: if startWaits { awaitingMileage = true } else { recording = (UUID(), nil) }
        case .finish: recording = nil
        case .restartTrip: break
        }
    }

    /// The waiting start's reading arrives and the ride begins.
    func land() {
        awaitingMileage = false
        recording = (UUID(), nil)
    }

    func tagActiveRide(trip: UUID) {
        guard let ride = recording, ride.trip == nil else { return }
        recording = (ride.id, trip)
    }

    func saveTrip(_ record: TripRecord) { saved.append(record) }
}

@MainActor
final class FakeLocation: TripLocating {
    var state = TripLocation.State.off
    var onFixes: (([TripFix]) -> Void)?
    private(set) var starts: [TripLocation.Precision] = []
    private(set) var stops = 0

    func start(_ precision: TripLocation.Precision) {
        starts.append(precision)
        if state == .off { state = .on }
    }

    func stop() {
        stops += 1
        state = .off
    }

    var running: Bool { state != .off }
}

@MainActor
final class FakeSpeech: SpeechOutput {
    var style = TurnVoice.Style.normal
    var fails = false
    var onInterruption: ((Bool) -> Void)?
    private(set) var said: [String] = []
    private(set) var stops = 0

    func speak(_ text: String, started: @escaping @MainActor (Bool) -> Void) {
        if !fails { said.append(text) }
        started(!fails)
    }

    func stop() { stops += 1 }
}

@MainActor
final class FakeTripHost: TripActivityHost {
    var allowed = true
    var onGone: (() -> Void)?
    private(set) var started: [TripAttributes.ContentState] = []
    private(set) var updates: [TripAttributes.ContentState] = []
    private(set) var alerts: [String] = []
    private(set) var ended: [TripAttributes.ContentState?] = []
    /// When each started or updated content shows as "Check Coast".
    private(set) var staleDates: [Date?] = []

    func start(_ attributes: TripAttributes, _ content: ActivityContent<TripAttributes.ContentState>) throws {
        started.append(content.state)
        staleDates.append(content.staleDate)
    }

    func update(_ content: ActivityContent<TripAttributes.ContentState>, alert: AlertConfiguration?) {
        updates.append(content.state)
        staleDates.append(content.staleDate)
        if alert != nil { alerts.append(content.state.text) }
    }

    func end(_ content: ActivityContent<TripAttributes.ContentState>?, dismissAt: Date?) { ended.append(content?.state) }
}

@MainActor
final class FakeWatch: NavSending {
    private(set) var sent: [WatchNav] = []
    func send(nav: WatchNav) { sent.append(nav) }
    var taps: [WatchNav.Tap] { sent.compactMap(\.tap) }
}

/// The phone's side of the Watch workout. Records every call; never touches HealthKit.
@MainActor
final class FakeWorkouts: TripWorkoutStarting {
    /// A Watch is paired with this iPhone. Read from WatchConnectivity, not HealthKit, so not counted in `asked`.
    var paired = true
    var installed = true
    /// The rider denied saving workouts.
    var denied = false
    var starts = true
    /// Starts wait for `answer(_:)`, as a slow Watch launch does.
    var answersLater = false
    /// Every call: a readiness check, which reads HealthKit in production, or a start.
    private(set) var asked = 0
    /// Each start's activity: true for skating sports, false for walking.
    private(set) var started: [Bool] = []
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    var unanswered: Int { waiting.count }
    var ready: Bool {
        asked += 1
        return paired && installed && !denied
    }
    func start(skating: Bool) async -> Bool {
        asked += 1
        started.append(skating)
        guard answersLater else { return starts }
        return await withCheckedContinuation { waiting.append($0) }
    }
    /// Answers the oldest start still waiting.
    func answer(_ started: Bool) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: started)
    }
}

@MainActor
final class FakeOpener: MapsOpening {
    var hasGoogle = false
    var waypoints = true
    var succeeds = true
    private(set) var opened: [DirectionsHandoff] = []
    func open(_ handoff: DirectionsHandoff) async -> Bool {
        opened.append(handoff)
        return succeeds
    }
}

struct FakeFollowRoutes: FollowRouteSource {
    let result: Result<[FrozenRoute], PlanFailure>
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute] { try result.get() }
}

/// Counts audio session starts and stops, from any thread.
final class AudioCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0, stopped = 0
    var deactivations: Int { lock.withLock { stopped } }
    func activate() -> Int { lock.withLock { started += 1; return started } }
    func deactivate() { lock.withLock { stopped += 1 } }
}

/// Which threads a closure ran on.
final class Threads: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []
    var main: [Bool] { lock.withLock { seen } }
    func note() { lock.withLock { seen.append(Thread.isMainThread) } }
}

/// A relay that always answers `live`.
private struct Answering: LiveSource {
    let live: LiveTransit
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit { live }
}

/// No signal: every fetch fails and leaves the live times as they were, as the relay's does.
private struct Unchanged: LiveSource {
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit { current }
}

final class TestClock: @unchecked Sendable {
    var now = Grid.start
}

@MainActor
final class TripSessionTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var folder: URL!
    private let clock = TestClock()
    private var rides: FollowRides!
    private var location: FakeLocation!
    private var speech: FakeSpeech!
    private var host: FakeTripHost!
    private var watch: FakeWatch!
    private var workouts: FakeWorkouts!
    /// "Track trips as Watch workouts", as the app reads it at each Start.
    private var tracksTrips = true
    /// Demo opens no real Watch workout, and doesn't decide the trip's choice either.
    private var demo = false
    private var trips: TripSession!

    override func setUp() async throws {
        suite = "trip-session-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        clock.now = Grid.start
        rides = FollowRides()
        trips = makeSession()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private var store: TripStore { TripStore(url: folder.appending(path: "trip.json")) }

    private func makeSession(routes: any FollowRouteSource = FakeFollowRoutes(result: .failure(.offline))) -> TripSession {
        location = FakeLocation()
        speech = FakeSpeech()
        host = FakeTripHost()
        watch = FakeWatch()
        let clock = clock
        let session = TripSession(location: location, voice: TurnVoice(output: speech, defaults: defaults),
                                  activity: TripActivity(host: host, ride: nil), watch: watch, store: store, routes: routes,
                                  defaults: defaults, clock: { clock.now })
        workouts = FakeWorkouts()
        session.workouts = workouts
        session.tracksTrips = { [weak self] in self.map { $0.demo ? nil : $0.tracksTrips } ?? true }
        // No real timetable in tests: a resumed trip gets the one a test sets, or none.
        session.loadSchedule = { [weak self] in self?.schedule }
        return session
    }

    /// The timetable a resumed trip loads.
    private var schedule: (any ScheduleSource)?

    // MARK: Trips

    private func skateOption() -> TripOption {
        let move = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(200, 100), toward: "", miles: 300 / 1609.344, minutes: 1)
        return TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
    }

    /// Walk to Bedford Av, the L three stops to 1 Av, then skate route A from there. The line's drawing has `shape`
    /// segments; its calls are the timetable's four stops, 400 m and 2 min apart from 3 min after the start. Without
    /// `calls` it is a ride whose stops are unknown.
    private func mixedOption(walk: Double = 1, calls: Bool = true, shape: Int = 3, run: RunKey? = nil,
                             departs: Date? = nil, swapped: Bool = false, toward: String = "8 Av") -> TripOption {
        let stops = (0...3).map { Grid.spot(Double($0) * 400, 1000) }
        let names = ["Bedford Av", "Lorimer St", "Graham Av", "1 Av"]
        let from = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: stops[0], accessible: true, bus: false)
        let to = TransitStop(index: 3, id: "L06", name: "1 Av", spot: stops[3], accessible: true, bus: false)
        var ride = TransitRide(route: "L", toward: toward, from: from, to: to,
                               path: (0...shape).map { Grid.spot(Double($0) * 1200 / Double(shape), 1000) },
                               scheduledWait: 3, scheduled: 6, wait: 3, minutes: 6)
        if calls {
            ride.calls = ["L08", "L07", "L09", "L06"].enumerated().map { index, id in
                let at = Grid.start + 180 + Double(index) * 120
                return StopCall(stop: id, name: names[index], spot: stops[index], arrives: at, departs: at)
            }
        }
        ride.run = run
        if swapped { ride.liveStops = 3 }
        ride.scheduledDeparts = departs
        ride.scheduledArrives = departs.map { $0 + 360 }
        let walk = TransitMove(from: Grid.spot(0, 900), to: stops[0], toward: "Bedford Av", miles: 0.06, minutes: walk, walking: true)
        let skate = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(200, 100), toward: "", miles: 300 / 1609.344, minutes: 1)
        return TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride), .move(skate)], extraFares: 0))
    }

    private func guide(_ option: TripOption) -> TripGuide {
        let clock = clock
        return TripGuide(option: option, alternatives: [], destination: "Kent Ave", live: LiveTransit(), control: rides,
                         source: NoLiveTimes(), clock: { clock.now })
    }

    /// Feeds fixes through the location stream, as Core Location would, advancing the clock to each.
    private func drive(_ fixes: [TripFix]) {
        for fix in fixes {
            clock.now = fix.time
            location.onFixes?([fix])
        }
    }

    // MARK: Following

    func testFollowsTheAcceptedRouteOnEverySurfaceAndArrives() {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertEqual(location.starts.last, .street, "Precise while following a street leg")
        XCTAssertEqual(rides.boundaries, [.start], "The skate leg records, as before")
        XCTAssertEqual(trips.follower?.cues.map(\.turn), [.left, .right, .arrive])
        XCTAssertEqual(host.started.count, 1)

        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        XCTAssertEqual(speech.said.last, "In 150 feet, turn left onto North St")
        XCTAssertEqual(host.alerts, ["Turn left onto North St"], "One Lock Screen and Watch alert per turn, on approach")
        XCTAssertEqual(trips.state.phase, .turn)
        XCTAssertEqual(trips.state.symbol, "arrow.turn.up.left")
        XCTAssertEqual(watch.sent.last?.symbol, "arrow.turn.up.left")
        XCTAssertEqual(watch.taps.map(\.kind), [.turn])

        drive(Grid.fixes([(90, 0), (100, 10), (100, 30)], from: Grid.start + 18))
        XCTAssertTrue(speech.said.contains("Turn left onto North St"))
        XCTAssertEqual(watch.taps.count, 2, "A second tap at the corner")
        XCTAssertEqual(trips.state.text, "Turn right onto Kent Ave")

        drive(Grid.fixes([(100, 100), (150, 100), (185, 100), (195, 100)], from: Grid.start + 40))
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(rides.boundaries, [.start], "An automatic arrival leaves the ride to the rider")
        XCTAssertTrue(trip.offersFinish, "End ride is the decision")
        XCTAssertEqual(speech.said.last, "You’ve arrived.")
        XCTAssertFalse(location.running, "The trip's location stops at arrival; the ride records on")
        XCTAssertNil(location.onFixes)
        XCTAssertEqual(host.ended.last??.phase, .arrived)
        XCTAssertEqual(watch.sent.last?.ended, true)
        XCTAssertNil(store.load(at: clock.now), "Nothing left to resume")
    }

    func testTheWatchGetsAShortSliceOfTheLineAndOnlyChangesOrAHeartbeat() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        let count = watch.sent.count
        let last = watch.sent.last
        XCTAssertLessThanOrEqual(last?.path.count ?? 99, WatchNav.maximumPoints)
        XCTAssertGreaterThan(last?.path.count ?? 0, 1)
        XCTAssertNotNil(last?.position)
        // Standing still: the same screen isn't sent again within five seconds.
        drive([TripFix(spot: Grid.spot(10, 0), accuracy: 5, time: Grid.start + 3)])
        XCTAssertEqual(watch.sent.count, count)
        drive([TripFix(spot: Grid.spot(10, 0), accuracy: 5, time: Grid.start + 9)])
        XCTAssertEqual(watch.sent.count, count + 1)
        XCTAssertEqual(watch.sent.map(\.sequence), watch.sent.map(\.sequence).sorted(), "Sequences only grow")
    }

    /// Watches with the arm64_32 slice have a 32-bit `Int`. A sequence past its range fails to decode there and the
    /// whole packet is dropped, so every sequence the phone sends must fit, also after a resume.
    func testWatchSequencesFitAThirtyTwoBitWatch() throws {
        struct Narrow: Decodable { let sequence: Int32 }
        clock.now = Date(timeIntervalSince1970: 1_800_000_000)
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)], from: clock.now))
        XCTAssertFalse(watch.sent.isEmpty)
        for nav in watch.sent {
            XCTAssertLessThanOrEqual(Int64(nav.sequence), Int64(Int32.max))
            XCTAssertNoThrow(try JSONDecoder().decode(Narrow.self, from: nav.encoded()), "Decodes as a 32-bit Watch would")
        }
    }

    // MARK: Board session, without a view

    /// The ride lands with no trip screen drawn (scene disconnected in the background). The trip itself tags it.
    func testARideThatLandsWithoutAViewIsTaggedForTheTrip() async {
        rides.startWaits = true
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertTrue(rides.awaitingMileage)
        rides.land()
        await settle { trip.recording }
        XCTAssertTrue(trip.recording, "Tagged with the trip, so the Lock Screen and Watch show it recording")
        XCTAssertEqual(trip.rides.count, 1)
    }

    /// A start that lands after the rider arrived is finished by the trip, not left recording for ten minutes.
    func testARideThatLandsAfterArrivalIsFinishedWithoutAView() async {
        rides.startWaits = true
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.state, .arrived)
        rides.land()
        await settle { rides.boundaries.count == 2 }
        XCTAssertEqual(rides.boundaries, [.start, .finish])
        XCTAssertNil(rides.recording)
    }

    func testEndStopsEverythingAndLeavesTheRideRecording() {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        trips.end()
        XCTAssertEqual(trip.state, .ended)
        XCTAssertEqual(rides.boundaries, [.start], "End keeps the ride, as before")
        XCTAssertEqual(location.stops, 1)
        XCTAssertEqual(host.ended.count, 2, "Leftovers swept at Start, then this one")
        XCTAssertNil(host.ended.last!, "Removed at once")
        trips.close()
        XCTAssertNil(trips.guide)
    }

    // MARK: Edge cases

    func testLocationDeniedLeavesTheStepsByHand() {
        trips.start(guide(mixedOption()), routes: [2: Grid.routeA], navigator: .coast)
        location.state = .denied
        XCTAssertEqual(trips.status, "Location off · Tap the button at each step.")
        trips.next()
        trips.next()
        XCTAssertEqual(trips.guide?.index, 2)
        XCTAssertNotNil(trips.follower, "The skate leg still has its route for when location comes back")
        trips.becameActive()
        XCTAssertEqual(location.starts.last, .street, "Returning to Coast restarts location")
    }

    func testReducedAccuracyAsksForPreciseLocation() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        location.state = .approximate
        XCTAssertEqual(trips.status, "Precise Location needed for turns.")
    }

    /// Before Start, the chooser names the legs that have no street route, so no turns.
    func testTheChooserNamesLegsWithoutAStreetRoute() {
        let opener = FakeOpener()
        XCTAssertEqual(trips.choices(guide(skateOption()), routes: [0: Grid.routeA], opener: opener).coast, "Keeps this exact route.")
        XCTAssertEqual(trips.choices(guide(mixedOption()), routes: [2: Grid.routeA], opener: opener).coast,
                       "Keeps this exact route. No street directions for Walk to Bedford Av.")
        XCTAssertEqual(trips.choices(guide(mixedOption()), routes: [:], opener: opener).coast,
                       "No street directions for Walk to Bedford Av and Skate to Kent Ave.")
    }

    /// A few steps to the station entrance never had a street route to follow, so nothing is missing.
    func testAShortWalkToTheStationNeedsNoStreetRoute() {
        var steps = mixedOption().itinerary.steps
        // 70 m to the entrance in a straight line, so the planner never asked Apple; its guess adds a third for corners.
        steps[0] = .move(TransitMove(from: Grid.spot(0, 930), to: Grid.spot(0, 1000), toward: "Bedford Av", miles: 0.0565, minutes: 1,
                                     walking: true))
        let option = TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: steps, extraFares: 0))
        XCTAssertEqual(trips.choices(guide(option), routes: [2: Grid.routeA], opener: FakeOpener()).coast, "Keeps this exact route.")
        trips.start(guide(option), routes: [2: Grid.routeA], navigator: .coast)
        XCTAssertNil(trips.status)
    }

    func testALegWithoutAStreetRouteSaysSo() {
        trips.start(guide(skateOption()), routes: [:], navigator: .coast)
        XCTAssertNil(trips.follower)
        XCTAssertEqual(location.starts.last, .coarse, "No precise GPS without a route to follow")
        XCTAssertEqual(trips.status, "Street directions unavailable")
    }

    func testAGPSGapPausesTurnsAndSaysSoEverywhere() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (20, 0)]))
        let stops = speech.stops
        clock.now = Grid.start + 30
        trips.tick()
        XCTAssertEqual(trips.status, "GPS weak · Turns paused")
        XCTAssertEqual(host.updates.last?.phase, .paused)
        XCTAssertGreaterThan(speech.stops, stops, "A waiting prompt is dropped")
        drive(Grid.fixes([(60, 0), (70, 0)], from: Grid.start + 31))
        XCTAssertEqual(trips.follower?.phase, .following)
        XCTAssertNil(trips.status)
    }

    /// Lifecycle L8: nothing new to show while turns are paused, so the Lock Screen isn't refreshed every 20 seconds.
    func testAPausedTripDoesntRefreshTheLockScreenWithNothingNew() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (20, 0)]))
        let before = host.updates.count
        for second in 30...90 {
            clock.now = Grid.start + TimeInterval(second)
            trips.tick()
        }
        XCTAssertEqual(host.updates.last?.phase, .paused)
        XCTAssertEqual(host.updates.count - before, 1, "Once, when the phase changed, over a minute without GPS")
    }

    func testAPhoneCallSilencesTurnsWithoutReplayingThem() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        speech.onInterruption?(true)
        let said = speech.said.count
        drive(Grid.fixes([(50, 0), (90, 0)], from: Grid.start + 10))
        XCTAssertEqual(speech.said.count, said, "Nothing spoken during the call")
        XCTAssertEqual(watch.taps.count, 2, "The Watch still taps")
        XCTAssertEqual(trips.status, "Voice paused")
        speech.onInterruption?(false)
        drive(Grid.fixes([(100, 10), (100, 60), (100, 120)], from: Grid.start + 20))
        XCTAssertFalse(speech.said.contains { $0.contains("left") }, "The missed left is never said late")
        XCTAssertTrue(speech.said.contains { $0.contains("turn right onto Kent Ave") })
    }

    /// Apple: the legacy end of an interruption may never arrive. The voice must not stay silent for later trips.
    func testAnInterruptionWhoseEndNeverArrivesDoesntSilenceTheNextTrip() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        speech.onInterruption?(true)
        trips.end()
        trips.close()
        let said = speech.said.count
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertEqual(speech.said.count, said + 1, "A new trip speaks again")
        XCTAssertEqual(speech.said.last, "Skate to Kent Ave")
    }

    /// Within one trip too: after a minute the next prompt tries the audio again. A call still in progress refuses it.
    func testAnInterruptionWhoseEndNeverArrivesExpiresWithinTheTrip() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        speech.onInterruption?(true)
        clock.now += 61
        drive(Grid.fixes([(20, 0), (50, 0)], from: clock.now))
        XCTAssertEqual(speech.said.last, "In 150 feet, turn left onto North St", "The turn is spoken once the hold has lapsed")
    }

    func testComingBackToCoastClearsAStuckInterruption() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        speech.onInterruption?(true)
        XCTAssertTrue(trips.voice.paused)
        trips.becameActive()
        XCTAssertFalse(trips.voice.paused)
    }

    func testTheSystemInterruptionNoticePausesAndResumesTheVoice() {
        let voice = TurnVoice(output: SystemSpeech(), defaults: defaults)
        func post(_ type: AVAudioSession.InterruptionType) {
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
        }
        post(.began)
        XCTAssertTrue(voice.paused, "A call took the audio")
        post(.ended)
        XCTAssertFalse(voice.paused)
    }

    /// After a media-services reset the old synthesizer and session state are stale. Coast forgets them, so the next
    /// prompt activates a fresh session instead of waiting on a prompt that will never finish.
    func testAMediaServicesResetStartsTheVoiceAfresh() async throws {
        let calls = AudioCalls()
        let speech = SystemSpeech(activate: { _ = calls.activate(); return true }, deactivate: { calls.deactivate() })
        var started: [Bool] = []
        speech.speak("Turn left onto North St") { started.append($0) }
        await settle { started.count == 1 }
        XCTAssertNotNil(speech.current)
        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance())
        XCTAssertNil(speech.current, "The old prompt is gone with the old services")
        XCTAssertFalse(speech.active)
        speech.speak("Turn right onto Kent Ave") { started.append($0) }
        await settle { started.count == 2 }
        XCTAssertEqual(started, [true, true])
        XCTAssertNotNil(speech.current)
        speech.stop()
    }

    func testACancelledPromptLeavesTheAudioToTheOneThatReplacedIt() async {
        let speech = SystemSpeech(activate: { true }, deactivate: {})
        var started: [Bool] = []
        speech.speak("In 150 feet, turn left onto North St") { started.append($0) }
        speech.stop()
        speech.speak("Turn left onto North St") { started.append($0) }
        await settle { !started.isEmpty }
        XCTAssertEqual(started, [true], "Only the prompt still wanted starts")
        // The first prompt's cancel arrives after the second has started.
        speech.speechSynthesizer(AVSpeechSynthesizer(), didCancel: AVSpeechUtterance(string: "In 150 feet, turn left onto North St"))
        XCTAssertTrue(speech.active, "Other audio stays ducked until the new prompt is done")
        speech.stop()
    }

    /// The prompt being replaced can report its cancel while the next one waits for the audio. That cancel must not
    /// hand the audio back, or the next prompt plays without ducking or is cut off.
    func testALateCancelLeavesTheAudioToThePromptWaitingForIt() async throws {
        let gate = DispatchSemaphore(value: 0), calls = AudioCalls()
        let speech = SystemSpeech(activate: { if calls.activate() > 1 { gate.wait() }; return true }, deactivate: { calls.deactivate() })
        var started: [Bool] = []
        speech.speak("In 150 feet, turn left onto North St") { started.append($0) }
        await settle { started.count == 1 }
        let first = try XCTUnwrap(speech.current)
        speech.speak("Turn left onto North St") { started.append($0) }
        let before = calls.deactivations
        speech.speechSynthesizer(AVSpeechSynthesizer(), didCancel: first)
        gate.signal()
        await settle { started.count == 2 }
        XCTAssertEqual(calls.deactivations, before, "The audio stays with the new prompt")
        XCTAssertTrue(speech.active)
        speech.stop()
    }

    /// Starting the audio session blocks, so it never runs on the main thread. A session that won't start says so.
    func testTheAudioSessionStartsOffTheMainThread() async {
        let threads = Threads()
        let speech = SystemSpeech(activate: { threads.note(); return false }, deactivate: { threads.note() })
        var started: [Bool] = []
        speech.speak("Turn left onto North St") { started.append($0) }
        await settle { !started.isEmpty }
        XCTAssertEqual(started, [false])
        XCTAssertEqual(threads.main, [false])
        XCTAssertFalse(speech.active)
    }

    /// Long names from Apple or the timetable are cut at a word, so the Watch packet stays short and readable.
    func testLongTextReachesTheWatchCutAtAWord() {
        let long = "Turn left onto the Frederick Douglass Boulevard service road toward the Harlem River Drive and the bridge"
        let route = FrozenRoute(path: Grid.routeA.path, steps: Grid.routeA.steps.enumerated().map { index, step in
            index == 1 ? FrozenStep(instructions: long, notice: nil, meters: step.meters, path: step.path) : step
        }, mode: .cycling, meters: 300, notices: [])
        trips.start(guide(skateOption()), routes: [0: route], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (20, 0)]))
        let text = watch.sent.last?.text ?? ""
        XCTAssertLessThanOrEqual(text.count, WatchNav.maximumText)
        XCTAssertTrue(text.hasSuffix("…"), text)
        XCTAssertTrue(long.hasPrefix(String(text.dropLast())) && long.dropFirst(text.count - 1).first == " ", text)
        XCTAssertEqual(trips.state.text, long, "The phone shows it whole")
        XCTAssertEqual(WatchNav.clip("Turn left onto Kent Ave"), "Turn left onto Kent Ave")
    }

    // MARK: Core Location

    /// The real `TripLocation` on a manager whose authorization the test changes, as Settings would.
    private func coreLocation() -> (StubManager, TripLocation) {
        let manager = StubManager()
        let location = TripLocation(makeManager: { manager })
        trips = TripSession(location: location, voice: TurnVoice(output: speech, defaults: defaults),
                            activity: TripActivity(host: host, ride: nil), watch: watch, store: store, defaults: defaults,
                            clock: { [clock] in clock.now })
        return (manager, location)
    }

    /// Lifecycle M2: a guided ride that starts with the phone locked can't start its own location updates, so it
    /// records with the trip's fixes, which keep coming in the background, until Coast is opened.
    func testARideStartedInTheBackgroundRecordsWithTheTripsFixes() {
        let manager = StubManager()
        let location = TripLocation(makeManager: { manager })
        let rideManager = StubManager()
        let gps = RideGPS(makeManager: { rideManager })
        location.lend(to: gps)
        location.start(.street)
        let now = Date.now
        gps.start(at: now - 20, foreground: false)
        XCTAssertTrue(gps.waitingForForeground)
        let points = (0..<10).map { second in
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 40.72 + Double(second) * 0.00005, longitude: -73.95), altitude: 0,
                       horizontalAccuracy: 5, verticalAccuracy: -1, course: 0, courseAccuracy: 5, speed: 5.5, speedAccuracy: 0.5,
                       timestamp: now - 10 + Double(second))
        }
        for point in points { location.locationManager(manager, didUpdateLocations: [point]) }
        XCTAssertTrue(gps.hasFix, "The ride gets the trip's fixes")
        XCTAssertGreaterThan(gps.miles, 0)
        XCTAssertEqual(gps.status, "Recording")
        XCTAssertEqual(gps.takeFixes().count, 10, "And its on-device route")
        XCTAssertFalse(rideManager.updating, "No second location stream from the background")

        gps.resume(rideStart: now - 20)
        XCTAssertTrue(rideManager.updating, "In front, the ride's own updates start")
        let miles = gps.miles
        location.locationManager(manager, didUpdateLocations: [CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.7206, longitude: -73.95), altitude: 0, horizontalAccuracy: 5,
            verticalAccuracy: -1, course: 0, courseAccuracy: 5, speed: 5.5, speedAccuracy: 0.5, timestamp: now)])
        XCTAssertEqual(gps.miles, miles, "Then the trip's fixes aren't counted twice")
    }

    /// Bluetooth L4: the board session is told while the trip's background updates keep Coast running, and when
    /// they stop, so its background read chain neither doubles the clock's reads nor leaves nothing in flight.
    func testTheTripsLocationSaysWhileItKeepsCoastRunning() {
        let manager = StubManager()
        let location = TripLocation(makeManager: { manager })
        var running: [Bool] = []
        location.onRunning = { running.append($0) }
        location.start(.street)
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(running, [true])
        location.start(.coarse)
        XCTAssertEqual(running, [true], "Only changes are told")
        manager.status = .denied
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(running, [true, false], "Denied in Settings: updates stop")
        manager.status = .authorizedWhenInUse
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(running, [true, false, true])
        location.stop()
        XCTAssertEqual(running, [true, false, true, false])
    }

    private func deliver(_ fixes: [TripFix], to location: TripLocation, from manager: StubManager) {
        for fix in fixes {
            clock.now = fix.time
            let point = CLLocation(coordinate: CLLocationCoordinate2D(latitude: fix.spot.lat, longitude: fix.spot.lon), altitude: 0,
                                   horizontalAccuracy: fix.accuracy, verticalAccuracy: -1, timestamp: fix.time)
            location.locationManager(manager, didUpdateLocations: [point])
        }
    }

    func testLocationRevokedMidTripLeavesTheStepsByHandUntilAllowedAgain() {
        let (manager, location) = coreLocation()
        trips.start(guide(mixedOption()), routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        trips.next()
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertTrue(manager.updating)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates, "Turns keep coming with the phone locked")
        XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
        deliver(Grid.fixes([(0, 0), (10, 0), (50, 0)]), to: location, from: manager)
        XCTAssertEqual(trips.state.phase, .turn)

        manager.status = .denied
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertFalse(manager.updating)
        XCTAssertEqual(trips.status, "Location off · Tap the button at each step.")
        XCTAssertTrue(trips.active, "The trip carries on by hand")

        manager.status = .authorizedWhenInUse
        trips.becameActive()
        XCTAssertTrue(manager.updating, "Back from Settings, location restarts")
        XCTAssertNotEqual(trips.status, "Location off · Tap the button at each step.")
        trips.end()
        XCTAssertFalse(manager.updating)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates, "GPS stops with the trip")
    }

    func testReducedAccuracyStopsTurnsButNotATrainLeg() {
        let (manager, location) = coreLocation()
        manager.accuracy = .reducedAccuracy
        trips.start(guide(mixedOption()), routes: [0: Grid.routeA, 2: Grid.routeA], navigator: .coast)
        location.locationManagerDidChangeAuthorization(manager)
        XCTAssertFalse(manager.updating)
        XCTAssertEqual(trips.status, "Precise Location needed for turns.")
        trips.next()
        XCTAssertTrue(manager.updating, "Approximate is enough to count stops on the train")
        XCTAssertNil(trips.status)
    }

    func testAnAudioSessionThatWontStartPausesTheVoiceUntilAPromptPlays() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        speech.fails = true
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        XCTAssertEqual(trips.status, "Voice paused")
        speech.fails = false
        drive(Grid.fixes([(90, 0), (100, 10), (100, 30)], from: Grid.start + 18))
        XCTAssertTrue(speech.said.contains("Turn left onto North St"), "No interruption notice follows a session that never started")
        XCTAssertFalse(trips.voice.paused)
    }

    /// Voice off mutes the voice only. The Lock Screen and Watch alert still comes: with the screen off it is what the
    /// rider feels.
    func testMutedTurnsStillTrackTapAndAlertButDontSpeak() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        trips.setVoice(false)
        let said = speech.said.count
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        XCTAssertEqual(speech.said.count, said)
        XCTAssertEqual(host.alerts, ["Turn left onto North St"])
        XCTAssertEqual(watch.taps.count, 1)
        XCTAssertFalse(makeSession().voice.on, "Remembered")
    }

    private func walkOption() -> TripOption {
        let move = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(200, 100), toward: "", miles: 300 / 1609.344, minutes: 4,
                               walking: true)
        return TripOption(id: "walk", kind: .walk, draft: Itinerary(steps: [.move(move)], extraFares: 0))
    }

    /// A walking trip, Coast closed, the wrist down and voice off: each turn still reaches the Lock Screen and the Watch
    /// as a Live Activity alert, and the Watch gets its tap. No ride starts on a walk. With "Track trips as Watch
    /// workouts" on, the Watch also gets a walking workout, which keeps its turns coming with the wrist down.
    func testAWalkWithCoastClosedAndVoiceOffStillAlertsEveryTurn() async {
        walkClosedWithVoiceOff()
        await settle { !workouts.started.isEmpty }
        XCTAssertEqual(workouts.started, [false], "A walking workout on the Watch")
        XCTAssertNil(trips.watchNote)
        XCTAssertTrue(watch.sent.allSatisfy { $0.workout == true }, "Every packet says the trip holds the workout")
    }

    /// The same walk with the setting off: every alert still comes, through the Live Activity and the Watch's tap,
    /// with no workout and nothing asked of HealthKit; the trip view says the Watch app must be open.
    func testAWalkWithCoastClosedVoiceOffAndNoWorkoutStillAlertsEveryTurn() async {
        tracksTrips = false
        walkClosedWithVoiceOff()
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(workouts.asked, 0, "Nothing asked of HealthKit")
        XCTAssertEqual(trips.watchNote, TripSession.watchOpenNote)
        XCTAssertTrue(watch.sent.allSatisfy { $0.workout == nil })
    }

    private func walkClosedWithVoiceOff(file: StaticString = #filePath, line: UInt = #line) {
        let walk = FrozenRoute(path: Grid.routeA.path, steps: Grid.routeA.steps, mode: .walking, meters: 300, notices: [])
        trips.setVoice(false)
        trips.start(guide(walkOption()), routes: [0: walk], navigator: .coast)
        trips.resignedActive()
        // At a walk, about 1.4 m/s: a fix every 5 s.
        let stops = [(0.0, 0.0), (7, 0), (14, 0), (21, 0), (28, 0), (35, 0), (42, 0), (49, 0), (56, 0), (63, 0), (70, 0), (77, 0),
                     (84, 0), (91, 0), (98, 0), (100, 5), (100, 12), (100, 19), (100, 26), (100, 33), (100, 40), (100, 47),
                     (100, 54), (100, 61), (100, 68), (100, 75), (100, 82), (100, 89), (100, 96), (103, 100), (110, 100)]
        drive(stops.enumerated().map { TripFix(spot: Grid.spot($1.0, $1.1), accuracy: 5, time: Grid.start + Double($0) * 5) })
        XCTAssertEqual(host.alerts, ["Turn left onto North St", "Turn right onto Kent Ave"], file: file, line: line)
        XCTAssertTrue(speech.said.isEmpty, file: file, line: line)
        XCTAssertGreaterThanOrEqual(watch.taps.filter { $0.kind == .turn }.count, 2, file: file, line: line)
        XCTAssertTrue(rides.boundaries.isEmpty, "A walk records nothing", file: file, line: line)
    }

    func testEarlyArrivalByHandFinishesTheRide() {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        trips.next()
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(rides.boundaries, [.start, .finish])
        XCTAssertEqual(location.stops, 1)
    }

    /// The fake route source answers at once; this only lets its task hop back to the main actor.
    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    // MARK: Navigators

    func testChooserNotesComeFromTheFirstLegBeforeTheTripStarts() {
        let trip = guide(skateOption())
        let opener = FakeOpener()
        var choices = trips.choices(trip, routes: [0: Grid.routeA], opener: opener)
        XCTAssertEqual(choices.preferred, .coast)
        XCTAssertEqual(choices.maps.note, "Maps gets 2 stops on your route. Streets between may differ.")
        XCTAssertNil(choices.google, "Google Maps only when installed")
        opener.hasGoogle = true
        opener.waypoints = false
        choices = trips.choices(trip, routes: [0: Grid.routeA], opener: opener)
        XCTAssertEqual(choices.maps.note, "Maps picks its own streets. They may differ from your route.")
        XCTAssertEqual(choices.google?.note, "Google Maps gets 2 stops on your route. Streets between may differ.")
        XCTAssertNil(trips.guide, "Choosing doesn't start anything")
    }

    func testTheChooserHighlightsTheLastPickWhileItCanStillOpen() async {
        let opener = FakeOpener()
        opener.hasGoogle = true
        await trips.start(guide(skateOption()), routes: [0: Grid.routeA], choosing: .google, opener: opener)
        trips.end()
        let next = guide(skateOption())
        XCTAssertEqual(trips.choices(next, routes: [0: Grid.routeA], opener: opener).preferred, .google)
        opener.hasGoogle = false
        XCTAssertEqual(trips.choices(next, routes: [0: Grid.routeA], opener: opener).preferred, .coast, "Google Maps was removed")
    }

    func testStartingInMapsKeepsTheTripInCoastAndRemembersMaps() async {
        let opener = FakeOpener()
        await trips.start(guide(skateOption()), routes: [0: Grid.routeA], choosing: .apple, opener: opener)
        XCTAssertNotNil(trips.guide)
        XCTAssertEqual(opener.opened.count, 1)
        XCTAssertEqual(trips.navigator, .apple)
        XCTAssertEqual(trips.preferred, .apple)
        XCTAssertEqual(location.starts.last, .coarse, "Maps has the turns, so Coast's GPS stays coarse")
    }

    func testStartingInMapsWithoutMapsFollowsInCoast() async {
        let opener = FakeOpener()
        opener.succeeds = false
        await trips.start(guide(skateOption()), routes: [0: Grid.routeA], choosing: .apple, opener: opener)
        XCTAssertEqual(trips.navigator, .coast)
        XCTAssertNotNil(trips.follower)
        XCTAssertEqual(trips.status, "Couldn’t open Apple Maps. Stay in Coast.")
        XCTAssertTrue(trips.status?.hasPrefix(TripMaps.openFailure) == true, "Plan's words for the same failure")
    }

    /// Screens M1: a train leg has no turn banner, so the step card says Maps didn't open, once.
    func testAFailedHandoffOnATrainLegIsShownInTheStepCard() async {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        let opener = FakeOpener()
        opener.succeeds = false
        await trips.handOff(to: .apple, opener: opener)
        XCTAssertEqual(TripGuideView.stepProblem(trips, follows: false, missed: false), "Couldn’t open Apple Maps. Stay in Coast.")
        XCTAssertNil(TripGuideView.stepProblem(trips, follows: true, missed: false), "Said in the turn banner instead")
        XCTAssertNil(TripGuideView.stepProblem(trips, follows: false, missed: true), "Said in the missed-connection card instead")
        trips.next()
        XCTAssertNil(TripGuideView.stepProblem(trips, follows: false, missed: false), "Gone at the next step")
    }

    func testMapsNotInstalledStaysInCoast() async {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        let opener = FakeOpener()
        opener.succeeds = false
        await trips.handOff(to: .apple, opener: opener)
        XCTAssertEqual(trips.navigator, .coast)
        XCTAssertEqual(trips.status, "Couldn’t open Apple Maps. Stay in Coast.")
        XCTAssertNotNil(trips.follower)
        XCTAssertEqual(trips.preferred, .coast, "A failed choice isn't remembered")
    }

    func testSwitchingToMapsAndBackKeepsTheTripAndTheRecording() async {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (30, 0)]))
        let opener = FakeOpener()
        await trips.handOff(to: .apple, opener: opener)
        XCTAssertEqual(trips.navigator, .apple)
        XCTAssertNil(trips.follower, "Coast turns pause")
        XCTAssertEqual(location.starts.last, .coarse)
        XCTAssertEqual(trips.status, "Using Maps · Coast turns paused")
        XCTAssertEqual(trips.preferred, .apple)
        XCTAssertEqual(opener.opened.first?.via.count, 2, "Stops just past the two turns still ahead")
        XCTAssertEqual(host.updates.last?.phase, .maps)

        trips.followInCoast()
        XCTAssertEqual(trips.navigator, .coast)
        XCTAssertEqual(trips.follower?.cues.map(\.turn), [.left, .right, .arrive], "The same accepted route")
        XCTAssertEqual(location.starts.last, .street)
        XCTAssertEqual(trips.preferred, .coast)
        XCTAssertTrue(trip === trips.guide)
        XCTAssertEqual(rides.boundaries, [.start], "No new ride, no restart")
    }

    func testMapsForTheTrainThenCoastTakesTheNextStreetLeg() async {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        let opener = FakeOpener()
        await trips.handOff(to: .apple, opener: opener)
        XCTAssertEqual(opener.opened.last?.mode, .transit)
        XCTAssertEqual(opener.opened.last?.from, trip.leg.ride?.from.spot)
        XCTAssertEqual(trips.navigator, .apple)
        trips.next()
        XCTAssertEqual(trips.navigator, .coast)
        XCTAssertNotNil(trips.follower)
        XCTAssertEqual(location.starts.last, .street)
    }

    // MARK: Transit legs

    /// On scheduled times, as underground, a late train must never lead to getting off early. A
    /// minute before the timetable's arrival, with no stop counted, the Watch says Ride, not Exit, and gives the next
    /// stop as an estimate. A counted stop still names the next as fact (below and in the test after).
    func testScheduledTimesNeverSayExitOrNameTheNextStopAsFact() throws {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        let arrives = try XCTUnwrap(trip.shownArrival(now: clock.now)?.arrives)
        clock.now = arrives - 30
        // A fix between stops, nowhere near a station: nothing is counted.
        drive([TripFix(spot: Grid.spot(200, 1300), accuracy: 30, time: clock.now)])
        XCTAssertEqual(trips.stopsPassed, 0)
        let transit = try XCTUnwrap(watch.sent.last?.transit)
        XCTAssertEqual(transit.source, "scheduled")
        XCTAssertEqual(transit.action, "Ride", "Never Exit on the timetable's time alone")
        XCTAssertNil(transit.next, "No next stop as fact")
        XCTAssertNotNil(transit.nextAbout)
        XCTAssertFalse(transit.rows(stopsLeft: nil).contains { $0.hasPrefix("Next: ") })

        drive([TripFix(spot: Grid.spot(400, 1010), accuracy: 30, time: clock.now + 5)])
        XCTAssertEqual(watch.sent.last?.transit?.next, "Graham Av", "A counted stop: the next is known")
        XCTAssertNil(watch.sent.last?.transit?.nextAbout)
    }

    /// A line the live feed swapped in goes "to" the stop to get off, on the Watch as on the phone.
    func testASwappedLineReadsToItsExitOnTheWatch() throws {
        let trip = guide(mixedOption(swapped: true))
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.leg.title, "Board the L to 1 Av at Bedford Av")
        let transit = try XCTUnwrap(watch.sent.last?.transit)
        XCTAssertNil(transit.toward, "Not toward the stop to get off")
        XCTAssertEqual(transit.rows(stopsLeft: nil)[1], "L to 1 Av")
    }

    /// A run whose sign isn't known also goes "to" the stop to get off, on the Watch as on the phone.
    func testAnUnknownSignReadsToItsExitOnTheWatch() throws {
        let trip = guide(mixedOption(toward: ""))
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.leg.title, "Board the L to 1 Av at Bedford Av")
        let transit = try XCTUnwrap(watch.sent.last?.transit)
        XCTAssertNil(transit.toward, "No empty direction")
        XCTAssertEqual(transit.rows(stopsLeft: nil)[1], "L to 1 Av")
    }

    func testATransitLegShowsTheLineAndCountsStopsAboveGround() {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        XCTAssertNil(trips.follower, "No street route for the walk in this trip")
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertEqual(location.starts.last, .coarse, "No precise GPS on the train")
        XCTAssertEqual(watch.sent.last?.transit, WatchNav.Transit(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: nil,
                                                                  action: "Board", toward: "8 Av", departs: Grid.start + 180,
                                                                  source: "scheduled", next: nil,
                                                                  arrives: trip.shownArrival(now: clock.now)?.arrives, nextAbout: "Lorimer St"),
                       "On the platform: board, toward 8 Av, the plan's average wait, scheduled, the arrival the Watch "
                       + "shows once aboard, and the next stop by the timetable as an estimate, not a "
                       + "fact")
        drive([TripFix(spot: Grid.spot(400, 1010), accuracy: 30, time: Grid.start + 60)])
        XCTAssertEqual(trips.stopsPassed, 1)
        XCTAssertEqual(watch.sent.last?.transit?.stopsLeft, 2)
        XCTAssertEqual(watch.sent.last?.transit?.action, "Ride", "A stop passed means aboard")
        XCTAssertEqual(watch.sent.last?.transit?.next, "Graham Av")
        drive([TripFix(spot: Grid.spot(800, 1010), accuracy: 30, time: Grid.start + 120)])
        XCTAssertEqual(watch.sent.last?.transit?.stopsLeft, 1)
        XCTAssertEqual(watch.sent.last?.transit?.action, "Exit", "One stop left: get ready to get off")
        trips.next()
        XCTAssertEqual(trip.leg.kind, .skate)
        XCTAssertNotNil(trips.follower)
        XCTAssertEqual(location.starts.last, .street)
        XCTAssertEqual(speech.said.last, "Skate to Kent Ave")
    }

    /// Delta audit R1: stops are the timetable's calls, saved with the trip and counted from those. A dense shape is
    /// never counted, before or after Coast is closed, and a ride without calls shows no number at all.
    func testStopsCountTheCallsNeverTheShapeAndSurviveResume() throws {
        let trip = guide(mixedOption(shape: 199))
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(watch.sent.last?.transit?.stops, 3)
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft)
        drive([TripFix(spot: Grid.spot(200, 1005), accuracy: 20, time: Grid.start + 60)])
        XCTAssertEqual(trips.stopsPassed, 0, "Between stations, next to shape points but no stop")
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft)
        drive([TripFix(spot: Grid.spot(400, 1010), accuracy: 30, time: Grid.start + 120)])
        XCTAssertEqual(trips.stopsPassed, 1)
        XCTAssertEqual(watch.sent.last?.transit?.stopsLeft, 2)

        // Coast is killed. The saved trip still has the calls, and the resumed ride counts them.
        store.flush()
        let saved = try XCTUnwrap(store.load(at: clock.now))
        let ride = try XCTUnwrap(saved.option.rides.first)
        XCTAssertEqual(ride.path.count, 200)
        XCTAssertEqual(ride.calls.map(\.stop), ["L08", "L07", "L09", "L06"])
        XCTAssertEqual(ride.stops, 3)
        let reopened = makeSession()
        reopened.loadResumable()
        rides.recording = nil
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.guide?.leg.ride?.stops, 3)
        clock.now = Grid.start + 180
        location.onFixes?([TripFix(spot: Grid.spot(800, 990), accuracy: 30, time: clock.now)])
        XCTAssertEqual(reopened.stopsPassed, 2)
        XCTAssertEqual(watch.sent.last?.transit?.stopsLeft, 1)
    }

    /// The plan's 3-minute run leaves before the rider reaches the platform. Next boards the
    /// 10-minute run, which skips Lorimer St. The Watch, the resume file and a relaunch all carry that run: its
    /// departure, arrival, calls, next stop and stop count, never the missed one's.
    func testBoardingALaterRunCarriesItToTheWatchAndTheResumeFile() throws {
        let stops = (0...3).map { Grid.spot(Double($0) * 400, 1000) }
        func call(_ index: Int, _ seconds: Double) -> StopCall {
            StopCall(stop: ["L08", "L07", "L09", "L06"][index], name: ["Bedford Av", "Lorimer St", "Graham Av", "1 Av"][index],
                     spot: stops[index], arrives: Grid.start + seconds, departs: Grid.start + seconds)
        }
        let planned = RideDeparture(departs: Grid.start + 180, arrives: Grid.start + 540, source: .scheduled, route: "L", toward: "8 Av",
                                    run: key("now", match: 1), calls: [call(0, 180), call(1, 300), call(2, 420), call(3, 540)], fetched: nil)
        let later = RideDeparture(departs: Grid.start + 600, arrives: Grid.start + 900, source: .scheduled, route: "L", toward: "8 Av",
                                  run: key("now", match: 2), calls: [call(0, 600), call(2, 750), call(3, 900)], fetched: nil)
        let timetable = FixedSchedule([planned, later], generation: "now")
        var option = mixedOption(run: key("now", match: 1), departs: Grid.start + 180)
        guard case .ride(var ride) = option.itinerary.steps[1] else { return XCTFail("The ride") }
        ride.calls = planned.calls
        option = TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: [option.itinerary.steps[0], .ride(ride), option.itinerary.steps[2]],
                                                                          extraFares: 0))
        let clock = clock
        let trip = TripGuide(option: option, alternatives: [], destination: "Kent Ave", live: LiveTransit(schedule: timetable), control: rides,
                             source: NoLiveTimes(), clock: { clock.now })
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        XCTAssertEqual(trip.aim?.departs, Grid.start + 180)
        clock.now = Grid.start + 150
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertEqual(trip.boardedRun?.departs, Grid.start + 600, "Too late for the 3-minute run: the 10-minute one")
        let transit = try XCTUnwrap(watch.sent.last?.transit)
        XCTAssertEqual(transit.departs, Grid.start + 600)
        XCTAssertEqual(transit.arrives, Grid.start + 900)
        XCTAssertEqual(transit.stops, 2, "That run skips Lorimer St")
        // By the timetable alone, the next stop is an estimate, so it comes as "about".
        XCTAssertEqual(transit.nextAbout, "Graham Av")
        XCTAssertNil(transit.next)
        XCTAssertEqual(transit.action, "Board")
        XCTAssertEqual(trips.transitNote, "Arrive \((Grid.start + 900).formatted(date: .omitted, time: .shortened)) · scheduled")

        store.flush()
        let saved = try XCTUnwrap(store.load(at: clock.now))
        let kept = try XCTUnwrap(saved.option.rides.first)
        XCTAssertEqual(kept.run?.match, 2)
        XCTAssertEqual(kept.scheduledDeparts, Grid.start + 600)
        XCTAssertEqual(kept.scheduledArrives, Grid.start + 900)
        XCTAssertEqual(kept.calls.map(\.stop), ["L08", "L09", "L06"])

        // Killed on the platform and relaunched: the trip waits for the run it boarded.
        clock.now = Grid.start + 300
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        let resumed = try XCTUnwrap(reopened.guide)
        XCTAssertNil(reopened.ending)
        XCTAssertEqual(resumed.boardedRun?.departs, Grid.start + 600)
        XCTAssertEqual(resumed.moment(at: clock.now).rideArrival, Grid.start + 900)
        XCTAssertEqual(resumed.leg.ride?.stops, 2)
        reopened.close()
    }

    /// The change starts at the trip's start with 3 min of walking to the platform, and
    /// the only run leaves 2 min in. It leaves after the leg starts but before the rider can reach it, so Next finds no
    /// run: no time and no Board on the phone, the Watch, the resume file or a relaunch, even once a relaunched trip's
    /// refresh brings the timetable back: it still counts from the platform time, not the leg's start.
    func testATrainLeavingBeforeThePlatformIsNeverOfferedToBoard() async throws {
        let only = RideDeparture(departs: Grid.start + 120, arrives: Grid.start + 480, source: .scheduled, route: "L", toward: "8 Av",
                                 run: key("now", match: 1), calls: [], fetched: nil)
        let clock = clock
        let trip = TripGuide(option: mixedOption(walk: 3, run: key("now", match: 1), departs: Grid.start + 120), alternatives: [],
                             destination: "Kent Ave", live: LiveTransit(schedule: FixedSchedule([only], generation: "now")), control: rides,
                             source: NoLiveTimes(), clock: { clock.now })
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        XCTAssertNil(trip.aim, "Out of reach from the start")
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertNil(trip.boardedRun)
        XCTAssertNil(trip.shownArrival(now: clock.now), "No time on the phone")
        XCTAssertNotEqual(trip.scheduledArrival, Grid.start + 480)
        let transit = try XCTUnwrap(watch.sent.last?.transit)
        XCTAssertNotEqual(transit.action, "Board", "Nothing to board")
        XCTAssertNil(transit.departs)
        XCTAssertNil(transit.arrives)
        XCTAssertNil(transit.source)
        XCTAssertNil(trips.transitNote)
        // No "Board the L" in the guide, the voice, the Lock Screen or the Watch heading.
        let neutral = "L from Bedford Av · no trains listed"
        XCTAssertEqual(trip.leg.title, neutral)
        XCTAssertEqual(speech.said.last, "L from Bedford Av, no trains listed", "Said on the leg change, with a pause for the dot")
        XCTAssertFalse(speech.said.contains { $0.contains("Board") })
        XCTAssertEqual(trips.state.text, neutral, "The Live Activity's text")
        XCTAssertEqual(watch.sent.last?.title, neutral)

        store.flush()
        let saved = try XCTUnwrap(store.load(at: clock.now))
        let kept = try XCTUnwrap(saved.option.rides.first)
        XCTAssertNil(kept.run)
        XCTAssertNil(kept.scheduledDeparts)
        XCTAssertNil(kept.departs)

        clock.now = Grid.start + 30
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: Answering(live: LiveTransit(schedule: FixedSchedule([only], generation: "now"))))
        let resumed = try XCTUnwrap(reopened.guide)
        XCTAssertNil(resumed.boardedRun)
        XCTAssertNil(resumed.shownArrival(now: clock.now))
        XCTAssertNotEqual(watch.sent.last?.transit?.action, "Board", "Nor after a relaunch")
        XCTAssertEqual(watch.sent.last?.title, neutral)
        await resumed.refresh()
        XCTAssertNil(resumed.boardedRun, "The run still leaves before the platform")
        XCTAssertNil(resumed.shownArrival(now: clock.now))
        reopened.close()
    }

    /// The feed cancels both runs left, so Next finds none. Killed on the platform and relaunched with
    /// no signal, the trip loads the timetable again before any fetch. The resume file kept the cancellations with their
    /// feed time, so the timetable never offers either run back, through adoption or an offline refresh.
    func testAnOfflineResumeNeverBringsBackACancelledRun() async throws {
        let ids = ["060000_L..N01R", "061000_L..N01R"]
        func run(_ trip: String, at seconds: Double) -> RideDeparture {
            departure(at: seconds, key: RunKey(part: .subway, generation: "now", day: ServiceDay(value: 20270115), trip: 1,
                                               match: Timetable.fnv1a(LiveTrain.key(trip)!)))
        }
        let runs = [run(ids[0], at: 600), run(ids[1], at: 1200)]
        var cancelling = LiveTransit(schedule: FixedSchedule(runs, generation: "now"))
        cancelling.set(SubwayFeed(updated: Grid.start + 30, trains: [],
                                  cancelled: ids.map { LiveTrain(route: "L", calls: [], trip: $0, start: "20270115") }), for: "gtfs-l")
        let clock = clock
        let trip = TripGuide(option: mixedOption(run: runs[0].run, departs: Grid.start + 600), alternatives: [], destination: "Kent Ave",
                             live: LiveTransit(schedule: FixedSchedule(runs, generation: "now")), control: rides,
                             source: Answering(live: cancelling), clock: { clock.now })
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        XCTAssertEqual(trip.aim?.departs, Grid.start + 600)
        clock.now = Grid.start + 30
        await trip.refresh()
        clock.now = Grid.start + 60
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertNil(trip.boardedRun, "Both runs cancelled")
        XCTAssertEqual(trip.leg.ride?.unserved, true)
        // Underground: the feed goes stale and the next fetch brings nothing newer. The cancellations still hold.
        clock.now = Grid.start + 400
        trips.wakeUp()
        await trips.fetching?.value
        XCTAssertNil(trip.boardedRun, "A stale feed never brings a cancelled run back")
        XCTAssertNil(trip.shownArrival(now: clock.now))

        store.flush()
        let saved = try XCTUnwrap(store.load(at: clock.now))
        XCTAssertEqual(Set(saved.exclusions?.map(\.key) ?? []), Set(runs.compactMap(\.run)), "The cancellations are kept")

        clock.now = Grid.start + 430
        schedule = FixedSchedule(runs, generation: "now")
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: Unchanged())
        await reopened.loading?.value
        let resumed = try XCTUnwrap(reopened.guide)
        XCTAssertNil(resumed.boardedRun, "The timetable can't bring a cancelled run back")
        XCTAssertNil(resumed.shownArrival(now: clock.now))
        XCTAssertEqual(resumed.leg.ride?.unserved, true)
        XCTAssertNotEqual(watch.sent.last?.transit?.action, "Board")
        clock.now = Grid.start + 460
        await resumed.refresh()
        XCTAssertNil(resumed.boardedRun, "Nor an offline refresh")
        XCTAssertNil(resumed.shownArrival(now: clock.now))
        reopened.close()
    }

    /// On a ride with no run left, the Lock Screen note never borrows a later ride's time.
    func testAnUnservedRideNeverShowsALaterRidesTime() {
        let only = RideDeparture(departs: Grid.start + 120, arrives: Grid.start + 480, source: .scheduled, route: "L", toward: "8 Av",
                                 run: key("now", match: 1), calls: [], fetched: nil)
        let later = RideDeparture(departs: Grid.start + 1200, arrives: Grid.start + 1500, source: .scheduled, route: "G",
                                  toward: "Church Av", run: key("now", match: 7), calls: [], fetched: nil)
        let base = mixedOption(walk: 3, run: key("now", match: 1), departs: Grid.start + 120)
        guard case .ride(let first) = base.itinerary.steps[1] else { return XCTFail("The ride") }
        var second = first
        second.route = "G"
        second.toward = "Church Av"
        second.run = nil
        second.scheduledDeparts = nil
        second.scheduledArrives = nil
        let option = TripOption(id: "two", kind: .transit,
                                draft: Itinerary(steps: [base.itinerary.steps[0], .ride(first), .ride(second), base.itinerary.steps[2]],
                                                 extraFares: 0))
        let clock = clock
        let trip = TripGuide(option: option, alternatives: [], destination: "Kent Ave",
                             live: LiveTransit(schedule: FixedSchedule([only, later], generation: "now")), control: rides,
                             source: NoLiveTimes(), clock: { clock.now })
        trips.start(trip, routes: [3: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertNil(trip.shownArrival(now: clock.now))
        XCTAssertNil(trips.transitNote, "No time for a ride with no run")
    }

    func testARideWithoutCallsShowsNoStopCount() {
        trips.start(guide(mixedOption(calls: false, shape: 199)), routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(watch.sent.last?.transit?.line, "L")
        XCTAssertNil(watch.sent.last?.transit?.stops, "No number without the timetable's calls")
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft)
        drive([TripFix(spot: Grid.spot(400, 1010), accuracy: 30, time: Grid.start + 60)])
        XCTAssertEqual(trips.stopsPassed, 0, "Nothing to count")
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft)
    }

    /// §3.7.3 item 4: the line's drawing has 200 points and the ride three stops. Stops come from the ride's calls, so
    /// a fix on the drawing near the start counts nothing, and one at the next stop counts one.
    func testTwoHundredPointShapeStillCountsThreeStops() throws {
        let trip = guide(mixedOption(shape: 200))
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        let ride = try XCTUnwrap(trip.leg.ride)
        XCTAssertEqual(ride.path.count, 201)
        XCTAssertEqual(ride.stops, 3)
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft, "No fix yet: nothing counted, nothing guessed")
        drive([TripFix(spot: Grid.spot(30, 1005), accuracy: 30, time: Grid.start + 30)])
        XCTAssertEqual(trips.stopsPassed, 0, "The drawing's points aren't stops")
        XCTAssertNil(watch.sent.last?.transit?.stopsLeft)
        drive([TripFix(spot: Grid.spot(400, 1010), accuracy: 30, time: Grid.start + 60)])
        XCTAssertEqual(trips.stopsPassed, 1)
        XCTAssertEqual(watch.sent.last?.transit?.stopsLeft, 2)
        XCTAssertEqual(watch.sent.last?.transit?.arrives, trip.shownArrival(now: clock.now)?.arrives,
                       "Aboard, the Watch shows the arrival")
        XCTAssertNotNil(watch.sent.last?.transit?.arrives)
    }

    /// RidesWatch M1: underground there are no fixes and nothing republishes. The train leg names the stop to get off
    /// at, which doesn't age, so the Lock Screen keeps it rather than turning to "Check Coast" after 30 seconds.
    func testATrainLegUndergroundDoesntTurnToCheckCoast() throws {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        let stale = try XCTUnwrap(host.staleDates.last ?? nil)
        XCTAssertGreaterThan(stale, clock.now + 60, "No fix for a minute underground, and the stop still shows")
        XCTAssertNotEqual(host.updates.last?.phase, .turn)
    }

    // MARK: Resume

    /// The resume file is rebuilt by any trip, so it stays out of iCloud and computer backups, after every save.
    func testTheResumeFileIsNotBackedUp() throws {
        trips.start(guide(mixedOption()), routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        store.flush()
        let url = try XCTUnwrap(store.url)
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// The whole trip, with every frozen polyline, is encoded and written off the main actor, in order, and a failed
    /// save is reported rather than swallowed.
    func testTheResumeFileIsWrittenOffTheMainActorAndFailuresAreReported() throws {
        let queue = DispatchQueue(label: "test.trip-store")
        let url = folder.appending(path: "queued.json")
        let store = TripStore(url: url, queue: queue)
        let snapshot = TripSnapshot(guide(mixedOption()), routes: [2: Grid.routeA], navigator: .coast, at: clock.now)
        queue.suspend()
        store.save(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "Nothing is written on the caller's thread")
        queue.resume()
        XCTAssertEqual(store.load(at: clock.now), snapshot, "A load waits for the writes before it")
        store.clear()
        XCTAssertNil(store.load(at: clock.now), "In order: the clear after the save wins")

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notAFolder = folder.appending(path: "plain-file")
        try Data("x".utf8).write(to: notAFolder)
        XCTAssertThrowsError(try TripStore.write(snapshot, to: notAFolder.appending(path: "trip.json")))
    }

    func testATripPicksUpAfterCoastIsClosed() {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [2: Grid.routeA], navigator: .coast)
        trips.next()
        trips.next()
        XCTAssertEqual(trip.index, 2)

        // Coast is killed; a new launch finds the trip.
        let reopened = makeSession()
        reopened.loadResumable()
        XCTAssertEqual(reopened.resumable?.destination, "Kent Ave")
        XCTAssertEqual(reopened.resumable?.leg, 2)
        rides.recording = nil
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.guide?.id, trip.id, "Same trip, so its rides group together")
        XCTAssertEqual(reopened.guide?.index, 2)
        XCTAssertEqual(reopened.guide?.started, trip.started)
        XCTAssertEqual(reopened.routes[2], Grid.routeA)
        XCTAssertNotNil(reopened.follower)
        XCTAssertEqual(location.starts.last, .street)
        XCTAssertEqual(reopened.guide?.legs.map(\.kind), [.walk, .ride, .skate])
    }

    /// §3.7.3 item 6: a resume file from before S21 has no run, source, calls or exit. It still decodes, and the trip
    /// resumes on the plan's averages.
    func testResumeOldSnapshotWithoutRuns() async throws {
        trips.start(guide(mixedOption(run: key("old", match: 7), departs: Grid.start + 180)), routes: [2: Grid.routeA], navigator: .coast)
        store.flush()
        let url = try XCTUnwrap(store.url)
        // Strip every S21 field, as an older build wrote it.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["steps"] = try XCTUnwrap(json["steps"] as? [[String: Any]]).map { step in
            step.mapValues { value in
                guard var fields = (value as? [String: Any])?["_0"] as? [String: Any] else { return value }
                for key in ["run", "source", "calls", "scheduledDeparts", "scheduledArrives", "entrance"] { fields[key] = nil }
                return ["_0": fields]
            }
        }
        let old = try JSONSerialization.data(withJSONObject: json)
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("calls"))
        try old.write(to: url)

        schedule = FixedSchedule([departure(at: 300, key: key("new", match: 7))], generation: "new")
        let reopened = makeSession()
        reopened.loadResumable()
        let snapshot = try XCTUnwrap(reopened.resumable, "An old file decodes")
        guard case .ride(let saved) = snapshot.steps[1] else { return XCTFail("The ride") }
        XCTAssertNil(saved.run)
        XCTAssertNil(saved.calls)
        rides.recording = nil
        reopened.resume(control: rides, source: NoLiveTimes())
        await reopened.loading?.value
        let ride = try XCTUnwrap(reopened.guide?.legs[1].ride)
        XCTAssertNil(ride.stops, "No calls in an older file, so no count is guessed from the drawing")
        XCTAssertNil(ride.run, "Nothing to find again without a saved run")
        XCTAssertEqual(ride.source, .scheduled)
        XCTAssertEqual(reopened.guide?.index, 0)
    }

    /// §3.7.3 item 6: the timetable changed generation while Coast was closed. The saved run is found again by its match
    /// key on the same day, not by a run at the same time; without that key, by the line and stop pair at the time.
    func testResumeAcrossGenerations() async throws {
        trips.start(guide(mixedOption(run: key("old", match: 7), departs: Grid.start + 180)), routes: [2: Grid.routeA], navigator: .coast)
        store.flush()
        let decoy = departure(at: 180, key: key("new", match: 9))
        schedule = FixedSchedule([decoy, departure(at: 240, key: key("new", match: 7))], generation: "new")
        var reopened = makeSession()
        reopened.loadResumable()
        rides.recording = nil
        reopened.resume(control: rides, source: NoLiveTimes())
        await reopened.loading?.value
        var ride = try XCTUnwrap(reopened.guide?.legs[1].ride)
        XCTAssertEqual(ride.run?.generation, "new")
        XCTAssertEqual(ride.run?.match, 7, "The same run, by its match key")
        XCTAssertEqual(ride.scheduledDeparts, Grid.start + 240, "Its new time, not the decoy's at the old time")
        XCTAssertEqual(reopened.guide?.aim, TripGuide.Aim(leg: 1, departs: Grid.start + 180, trip: nil, source: .scheduled),
                       "The guide aims for the first run it can catch, scheduled")
        XCTAssertEqual(reopened.guide?.legs[1].ride?.calls.count, 4, "The saved calls came back")

        // The new generation lost the key: the line and stop pair at the saved time.
        trips.start(guide(mixedOption(run: key("old", match: 7), departs: Grid.start + 180)), routes: [2: Grid.routeA], navigator: .coast)
        store.flush()
        schedule = FixedSchedule([departure(at: 150, key: key("new", match: 3)), departure(at: 200, key: key("new", match: 9))],
                                 generation: "new")
        reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        await reopened.loading?.value
        ride = try XCTUnwrap(reopened.guide?.legs[1].ride)
        XCTAssertEqual(ride.run?.match, 3, "The first run from a minute before the saved time")
        XCTAssertEqual(ride.scheduledDeparts, Grid.start + 150)
    }

    private func key(_ generation: String, match: UInt64) -> RunKey {
        RunKey(part: .subway, generation: generation, day: ServiceDay(value: 20270115), trip: UInt32(match), match: match)
    }

    /// A scheduled L run from Bedford Av, `seconds` after the start.
    private func departure(at seconds: Double, key: RunKey) -> RideDeparture {
        RideDeparture(departs: Grid.start + seconds, arrives: Grid.start + seconds + 360, source: .scheduled, route: "L", toward: "8 Av",
                      run: key, calls: [], fetched: nil)
    }

    /// Release20-Bluetooth M2: Resume asks to follow the trip again, not to record. On a skate leg with the board on,
    /// it offers Start skating.
    func testResumingOffersTheRideInsteadOfStartingOne() {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertEqual(rides.boundaries, [.start])
        // Killed: the ride was saved as interrupted. The board is on its stand, connected.
        rides.recording = nil
        let reopened = makeSession()
        reopened.loadResumable()
        let before = rides.boundaries
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(rides.boundaries, before, "No ride starts on resume")
        XCTAssertEqual(reopened.guide?.offersSkate, true)
        reopened.startSkating()
        XCTAssertEqual(rides.boundaries, before + [.start], "One tap records")
    }

    /// S22 never stops a recording. The route follower's own arrival with the phone locked used to
    /// finish the ride (Release20-Bluetooth M1); now it arrives and offers End ride, and the ride keeps recording.
    func testTheFollowersArrivalLeavesTheRideRecordingInTheBackground() {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        trips.resignedActive()
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0), (90, 0), (100, 10), (100, 50), (100, 100), (150, 100), (185, 100), (195, 100)]))
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(rides.boundaries, [.start])
        XCTAssertTrue(trip.offersFinish)
        XCTAssertNotNil(rides.recording)
    }

    func testAResumedTripStillReachesTheWatch() throws {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        var inbox = WatchNavInbox()
        for nav in watch.sent { _ = inbox.receive(try nav.encoded(), now: nav.sentAt) }
        XCTAssertNotNil(inbox.current)

        let reopened = makeSession()
        reopened.loadResumable()
        rides.recording = nil
        reopened.resume(control: rides, source: NoLiveTimes())
        let resumed = try XCTUnwrap(watch.sent.last)
        _ = inbox.receive(try resumed.encoded(), now: resumed.sentAt)
        XCTAssertEqual(inbox.current, resumed, "The Watch takes the resumed trip's packets, not only ones numbered past the old count")
    }

    func testAnOldTripIsNotOffered() {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        clock.now += TripSnapshot.keptFor + 1
        let reopened = makeSession()
        reopened.loadResumable()
        XCTAssertNil(reopened.resumable)
        XCTAssertNil(store.load(at: Grid.start), "Removed")
    }

    // MARK: The deadline follows the option and the leg

    private func skateOption(id: String, minutes: Double) -> TripOption {
        let move = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(2000, 0), toward: "", miles: 2000 / 1609.344, minutes: minutes)
        return TripOption(id: id, kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
    }

    /// S22's overdue time for a trip planned at `planned` seconds from `start`.
    private func overdue(_ planned: TimeInterval, from start: Date = Grid.start) -> Date {
        start + planned + max(TripMonitor.overdueMinimum, TripMonitor.overdueShare * planned)
    }

    private func guide(_ option: TripOption, or other: TripOption) -> TripGuide {
        let clock = clock
        return TripGuide(option: option, alternatives: [other], destination: "Kent Ave", live: LiveTransit(), control: rides,
                         source: NoLiveTimes(), clock: { clock.now })
    }

    func testSwitchingToAShorterWayBringsTheDeadlineIn() throws {
        // No Watch workout, so no keep-alive: the deadline is the trip's one timer.
        tracksTrips = false
        let long = skateOption(id: "long", minutes: 60), short = skateOption(id: "short", minutes: 10)
        let trip = guide(long, or: short)
        trips.start(trip, routes: [:], navigator: .coast)
        let before = try XCTUnwrap(trips.deadline)
        trips.choose(short, routes: [:])
        XCTAssertEqual(trip.option.id, "short")
        let after = try XCTUnwrap(trips.deadline)
        XCTAssertEqual(after, overdue(trip.planned()), "The short way's own plan")
        XCTAssertLessThan(after, before)
        XCTAssertEqual(trips.wakeAt, after, "The timer moved with it")
        clock.now = after
        trips.wakeUp()
        XCTAssertEqual(trips.ending?.reason, .overdue)
    }

    func testSwitchingToALongerWayMovesTheDeadlineOut() throws {
        let short = skateOption(id: "short", minutes: 10), long = skateOption(id: "long", minutes: 60)
        let trip = guide(short, or: long)
        trips.start(trip, routes: [:], navigator: .coast)
        let old = try XCTUnwrap(trips.deadline)
        trips.choose(long, routes: [:])
        XCTAssertEqual(trips.deadline, overdue(trip.planned()), "The long way's own plan")
        clock.now = old
        trips.wakeUp()
        XCTAssertNil(trips.ending, "The short way's deadline no longer applies")
        XCTAssertEqual(trip.state, .active)
    }

    /// A long walk, then Next onto a short ride, then no fix at all: the ride's arrival plus 15 min still ends it.
    func testNextOntoAShortRideThenSilenceStillEndsAtItsDeadline() throws {
        // No Watch workout, so no keep-alive: the deadline is the trip's one timer.
        tracksTrips = false
        let trip = guide(mixedOption(walk: 30))
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now += 60
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        let due = try XCTUnwrap(trip.moment(at: clock.now).rideArrival) + TripMonitor.rideGrace
        XCTAssertEqual(trips.deadline, due)
        XCTAssertEqual(trips.wakeAt, due, "Re-armed on the leg change")
        clock.now = due
        trips.wakeUp()
        XCTAssertEqual(trips.ending?.reason, .overdue)
    }

    /// Killed on the train, reopened after its arrival plus 15 min: the leg's own start comes back, so the trip ends
    /// at its deadline rather than timing the ride again from the reopen.
    func testATrainTripReopenedPastItsDeadlineEnds() throws {
        let trip = guide(mixedOption())
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now += 60
        trips.next()
        let due = try XCTUnwrap(trip.moment(at: clock.now).rideArrival) + TripMonitor.rideGrace
        clock.now = due + 60
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertEqual(reopened.ending?.at, due)
        XCTAssertEqual(reopened.guide?.legStarted, Grid.start + 60)
    }

    // MARK: Watch workout

    private var walkRoute: FrozenRoute {
        FrozenRoute(path: Grid.routeA.path, steps: Grid.routeA.steps, mode: .walking, meters: 300, notices: [])
    }

    func testATripStartsTheWatchWorkoutWhenTheSettingIsOn() async {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        XCTAssertEqual(workouts.started, [true], "A skate leg: skating sports")
        XCTAssertNil(trips.watchNote)
        XCTAssertEqual(watch.sent.last?.workout, true, "The Watch holds the workout for the trip")
    }

    func testAWalkingTripStartsAWalkingWorkout() async {
        trips.start(guide(walkOption()), routes: [0: walkRoute], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        XCTAssertEqual(workouts.started, [false])
    }

    func testWithTheSettingOffThereIsNoWorkoutAndNoHealthKit() async {
        tracksTrips = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(workouts.asked, 0, "No startWatchApp, no HealthKit read, no permission request")
        XCTAssertEqual(trips.watchNote, "Watch turns need the Coast Watch app open.")
        XCTAssertNil(watch.sent.last?.workout)
    }

    /// A paired Watch that can't run the workout, saving workouts denied: no start, and the one line.
    func testAWatchThatCantStartAWorkoutFallsBackWithOneLine() async {
        workouts.denied = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(workouts.started.isEmpty)
        XCTAssertEqual(trips.watchNote, "Watch turns need the Coast Watch app open.")
    }

    /// A paired Watch without the Coast Watch app: no start, and one line that says to install it, as there's no app
    /// to open. The same with the setting off.
    func testAWatchWithoutCoastFallsBackWithOneLine() async {
        workouts.installed = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(workouts.started.isEmpty)
        XCTAssertEqual(trips.watchNote, "Install the Coast Watch app for turns on your wrist.")
        trips.end()
        trips.close()
        tracksTrips = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertEqual(trips.watchNote, TripSession.watchInstallNote)
    }

    /// Another trip's late launch answer says nothing about this trip, even when both opened their workout at the same
    /// moment of their own trip.
    func testAnotherTripsLateAnswerDoesNotReachThisTrip() async throws {
        workouts.answersLater = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { workouts.unanswered == 1 }
        let first = try XCTUnwrap(watch.sent.last?.attempt)
        trips.end()
        trips.close()
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { workouts.unanswered == 2 }
        XCTAssertEqual(watch.sent.last?.attempt, first, "The same moment of each trip")
        workouts.answer(false)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(trips.watchNote, "The ended trip's answer")
        drive(Grid.fixes([(0, 0), (10, 0)], from: clock.now))
        XCTAssertEqual(watch.sent.last?.workout, true, "This trip still holds its workout")
    }

    /// No Watch paired: the line would speak of a Watch the rider doesn't have, so it never shows, with the setting
    /// on or off, and with it off nothing reaches HealthKit.
    func testAPhoneWithNoWatchShowsNoWatchLine() async {
        workouts.paired = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(workouts.started.isEmpty)
        XCTAssertNil(trips.watchNote, "Setting on, no Watch")
        trips.end()
        trips.close()
        tracksTrips = false
        let asked = workouts.asked
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(trips.watchNote, "Setting off, no Watch")
        XCTAssertEqual(workouts.asked, asked, "Nothing asked of HealthKit")
    }

    func testAFailedStartFallsBackWithOneLine() async {
        workouts.starts = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { trips.watchNote != nil }
        XCTAssertEqual(trips.watchNote, "Watch turns need the Coast Watch app open.")
        XCTAssertNil(watch.sent.last?.workout, "Nothing for the Watch to hold")
    }

    /// The setting is read at Start: turning it off mid-trip leaves this trip's workout, and the next trip has none.
    func testASettingChangeMidTripWaitsForTheNextTrip() async {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        tracksTrips = false
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        XCTAssertEqual(watch.sent.last?.workout, true, "This trip keeps its workout")
        trips.end()
        trips.close()
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(workouts.started.count, 1, "The next trip follows the change")
        XCTAssertEqual(trips.watchNote, "Watch turns need the Coast Watch app open.")
    }

    /// A long ride underground: no fix, so nothing else reaches the Watch, whose 30 min silence would end the trip's
    /// workout. While the trip holds one, the phone repeats its last packet every 10 min. The
    /// repeat is no fresher than what it repeats, so nothing old passes for current on the Watch.
    func testATripWithAWorkoutKeepsTheWatchListeningThroughALongSilence() async throws {
        let trip = guide(mixedOption(walk: 30))
        trips.start(trip, routes: [:], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        clock.now += 60
        trips.next()
        XCTAssertEqual(trip.leg.kind, .ride, "On the train, underground")
        let last = try XCTUnwrap(watch.sent.last)
        XCTAssertEqual(last.workout, true)
        let due = last.sentAt + WatchNav.keepAlive
        XCTAssertLessThan(due, try XCTUnwrap(trips.deadline), "Long before the trip's own deadline")
        XCTAssertEqual(trips.wakeAt, due, "The timer wakes for it")
        clock.now = due
        trips.wakeUp()
        XCTAssertEqual(watch.sent.count, watch.sent.firstIndex(of: last)! + 2, "One keep-alive")
        let alive = try XCTUnwrap(watch.sent.last)
        XCTAssertEqual(alive.trip, last.trip)
        XCTAssertGreaterThan(alive.sequence, last.sequence)
        XCTAssertEqual(alive.sentAt, due)
        XCTAssertEqual(alive.workout, true)
        XCTAssertEqual(alive.attempt, last.attempt)
        XCTAssertFalse(alive.ended)
        XCTAssertNil(alive.tap)
        XCTAssertEqual(alive.transit, last.transit)
        XCTAssertEqual(alive.validUntil, last.validUntil, "No fresher than what it repeats")
        XCTAssertEqual(trips.wakeAt, due + WatchNav.keepAlive, "And the next")
    }

    /// Without a workout the Watch holds nothing, so nothing is repeated.
    func testATripWithoutAWorkoutSendsNoKeepAlive() throws {
        tracksTrips = false
        let trip = guide(mixedOption(walk: 30))
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now += 60
        trips.next()
        let count = watch.sent.count, last = try XCTUnwrap(watch.sent.last)
        XCTAssertNotEqual(trips.wakeAt, last.sentAt + WatchNav.keepAlive)
        clock.now = last.sentAt + WatchNav.keepAlive
        trips.wakeUp()
        XCTAssertEqual(watch.sent.count, count, "No keep-alive")
    }

    /// Resume after an automatic end is a new attempt at the same trip's workout. The earlier attempt's launch failing
    /// late says nothing about this one, and each attempt's packets say which they are.
    func testAnEarlierAttemptsLateAnswerDoesNotReachAResume() async throws {
        workouts.answersLater = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { workouts.unanswered == 1 }
        let first = try XCTUnwrap(watch.sent.last?.attempt)
        clock.now = try XCTUnwrap(trips.deadline) + 1
        trips.wakeUp()
        XCTAssertNotNil(trips.ending, "Ended on its own")
        trips.resumeEnded()
        await settle { workouts.unanswered == 2 }
        let second = try XCTUnwrap(watch.sent.last?.attempt)
        XCTAssertGreaterThan(second, first)
        workouts.answer(false)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(trips.watchNote, "Not this attempt's answer")
        drive(Grid.fixes([(0, 0), (10, 0)], from: clock.now))
        XCTAssertEqual(watch.sent.last?.workout, true, "The resumed trip still holds its workout")
        workouts.answer(false)
        await settle { trips.watchNote != nil }
        XCTAssertEqual(trips.watchNote, TripSession.watchOpenNote, "Its own answer counts")
    }

    /// The setting is fixed when the trip first starts: Resume after an end keeps it, whatever the setting says now.
    func testAResumeKeepsTheTripsWorkoutChoice() async throws {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { workouts.started.count == 1 }
        tracksTrips = false
        clock.now = try XCTUnwrap(trips.deadline) + 1
        trips.wakeUp()
        trips.resumeEnded()
        await settle { workouts.started.count == 2 }
        XCTAssertEqual(workouts.started.count, 2, "Resumed with its workout")
        XCTAssertNil(trips.watchNote)
    }

    /// The same across a relaunch: a trip started with the setting off resumes without a workout, and asks nothing of
    /// HealthKit, after the setting was turned on.
    func testAResumeAfterAKillKeepsTheTripsWorkoutChoice() async throws {
        tracksTrips = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        clock.now += 60
        tracksTrips = true
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.guide?.state, .active)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(workouts.asked, 0, "Off at Start stays off")
        XCTAssertTrue(watch.sent.allSatisfy { $0.workout == nil })
    }

    /// A trip started in Demo opens no workout, but Demo doesn't fix the trip's choice: resumed after leaving Demo,
    /// after a kill, it follows the rider's own setting.
    func testADemoStartDoesntFixTheTripsWorkoutChoice() async throws {
        demo = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(workouts.asked, 0, "Demo asks nothing of HealthKit")
        XCTAssertNil(trips.watchNote, "and says nothing of a Watch")
        clock.now += 60
        demo = false
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        await settle { workouts.started.count == 1 }
        XCTAssertEqual(workouts.started.count, 1, "The rider's setting, On, now applies")
    }

    // MARK: The Watch's answer (R3)

    /// The Watch says the trip's workout couldn't start, as when Health is refused on the Watch: the phone stops
    /// promising turns with the wrist down, says so in the one line, and sends no more keep-alives.
    func testAWatchThatRefusesTheWorkoutFallsBackWithOneLine() async throws {
        let trip = guide(mixedOption(walk: 30))
        trips.start(trip, routes: [:], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        let attempt = try XCTUnwrap(watch.sent.last?.attempt)
        trips.watchWorkout(WatchWorkoutAck(state: .refused, trip: UUID(), attempt: attempt, at: clock.now))
        XCTAssertNil(trips.watchNote, "Another trip's answer")
        trips.watchWorkout(WatchWorkoutAck(state: .refused, trip: trip.id, attempt: attempt + 1, at: clock.now))
        XCTAssertNil(trips.watchNote, "Another attempt's answer")
        trips.watchWorkout(WatchWorkoutAck(state: .refused, trip: trip.id, attempt: attempt, at: clock.now))
        XCTAssertEqual(trips.watchNote, TripSession.watchOpenNote)
        clock.now += 60
        trips.next()
        let last = try XCTUnwrap(watch.sent.last)
        XCTAssertNil(last.workout, "Nothing for the Watch to hold")
        XCTAssertNotEqual(trips.wakeAt, last.sentAt + WatchNav.keepAlive, "No keep-alive")
    }

    /// `startWatchApp` can answer false for a Watch that is only slow to launch. The Watch's word that the workout runs
    /// wins: the line goes and the packets hold the workout again. Only an answer naming this trip and attempt counts:
    /// one naming no trip, even within the launch's window, could be another trip's.
    func testAWatchThatSaysItsWorkoutRunsOverridesALaunchFailure() async throws {
        workouts.starts = false
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { trips.watchNote != nil }
        // The attempt the Watch heard, in the packets sent before the launch answered.
        let attempt = try XCTUnwrap(watch.sent.compactMap(\.attempt).last)
        trips.watchWorkout(WatchWorkoutAck(state: .running, trip: nil, attempt: nil, at: clock.now + 5))
        XCTAssertEqual(trips.watchNote, TripSession.watchOpenNote, "An anonymous answer within the window changes nothing")
        trips.watchWorkout(WatchWorkoutAck(state: .running, trip: trip.id, attempt: nil, at: clock.now + 5))
        XCTAssertEqual(trips.watchNote, TripSession.watchOpenNote, "Nor one without its attempt")
        trips.watchWorkout(WatchWorkoutAck(state: .running, trip: trip.id, attempt: attempt, at: clock.now + 5))
        XCTAssertNil(trips.watchNote)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        XCTAssertEqual(watch.sent.last?.workout, true)
    }

    /// The Watch's word can come before `startWatchApp` answers. A late false then changes nothing.
    func testALateLaunchFailureDoesntOverrideTheWatchsWord() async throws {
        workouts.answersLater = true
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { workouts.unanswered == 1 }
        let attempt = try XCTUnwrap(watch.sent.last?.attempt)
        trips.watchWorkout(WatchWorkoutAck(state: .running, trip: trip.id, attempt: attempt, at: clock.now))
        workouts.answer(false)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(trips.watchNote)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        XCTAssertEqual(watch.sent.last?.workout, true)
    }

    /// With the setting off the phone never asked, so no answer from the Watch turns a workout on.
    func testAWatchAnswerWithoutALaunchChangesNothing() async throws {
        tracksTrips = false
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        let note = trips.watchNote
        trips.watchWorkout(WatchWorkoutAck(state: .running, trip: trip.id, attempt: nil, at: clock.now))
        XCTAssertEqual(trips.watchNote, note)
        drive(Grid.fixes([(0, 0), (10, 0)]))
        XCTAssertNil(watch.sent.last?.workout)
    }

    /// With the trip's workout off, the ride the guide starts for a skate leg is the trip's: "Start with iPhone rides"
    /// mustn't open a Watch workout for it. With no trip, a ride is the rider's own.
    func testAGuidedRideOnATripWithoutWorkoutsOpensNoWatchWorkout() async {
        XCTAssertFalse(trips.guidedRideWithoutWorkout, "No trip")
        tracksTrips = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertNotNil(rides.recording, "The guide started the skate leg's ride")
        XCTAssertTrue(trips.guidedRideWithoutWorkout)
        trips.end()
        trips.close()
        XCTAssertFalse(trips.guidedRideWithoutWorkout, "The trip is over")
        rides.recording = nil
        tracksTrips = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        XCTAssertFalse(trips.guidedRideWithoutWorkout, "The trip's own workout: the ride's launch just reuses it")
    }

    /// With the trip's workouts off, the guide's ride carries that choice in every packet, through a
    /// reconnect, a relaunched Watch and the trip's end, so neither the phone's launcher nor the Watch's own join starts
    /// a workout for it. A ride the rider starts on their own stays theirs.
    func testATripRideWithoutWorkoutsPassesNeitherWatchGate() throws {
        tracksTrips = false
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertTrue(trips.guidedRideWithoutWorkout)
        var settings = WatchDashboard()
        settings.startsWithPhoneRide = true
        let ride = clock.now
        func packet(_ at: Date, ride: Date) -> WatchPacket {
            var packet = WatchPacket(sentAt: at, connected: true, recording: true, dashboard: settings, setup: "", readings: [:],
                                     rideStart: ride)
            trips.stampRide(&packet)
            return try! JSONDecoder().decode(WatchPacket.self, from: JSONEncoder().encode(packet))
        }
        func passes(_ packet: WatchPacket, at now: Date) -> (phone: Bool, watch: Bool) {
            var launcher = WatchAutoStart(), link = WatchRideLink()
            return (launcher.launches(for: packet, at: now),
                    link.observe(packet, at: now, workoutRunning: false, foreground: true) == .startWorkout)
        }
        let first = packet(clock.now, ride: ride)
        XCTAssertEqual(first.rideWorkout, false)
        XCTAssertTrue(passes(first, at: clock.now) == (false, false), "Neither gate starts a workout")
        clock.now += 30
        XCTAssertTrue(passes(packet(clock.now, ride: ride), at: clock.now) == (false, false), "A reconnect's fresh packet")
        trips.end()
        trips.close()
        clock.now += 30
        XCTAssertTrue(passes(packet(clock.now, ride: ride), at: clock.now) == (false, false), "The ride records on after the trip")

        let own = packet(clock.now, ride: clock.now - 5)
        XCTAssertNil(own.rideWorkout)
        XCTAssertTrue(passes(own, at: clock.now) == (true, true), "The rider's own ride joins as before")
    }

    /// With trip workouts Off, the guide's start is still waiting for its reading when the rider
    /// taps "I've arrived", or closes the trip. The ride's first packet comes after that and still carries Off through
    /// both Watch gates. A ride the rider then starts by hand joins as before.
    func testAGuideStartThatLandsAfterArrivalStillCarriesWorkoutsOff() async throws {
        tracksTrips = false
        var settings = WatchDashboard()
        settings.startsWithPhoneRide = true
        func packet(ride: Date) -> WatchPacket {
            var packet = WatchPacket(sentAt: clock.now, connected: true, recording: true, dashboard: settings, setup: "", readings: [:],
                                     rideStart: ride)
            trips.stampRide(&packet)
            return try! JSONDecoder().decode(WatchPacket.self, from: JSONEncoder().encode(packet))
        }
        func passes(_ packet: WatchPacket) -> (phone: Bool, watch: Bool) {
            var launcher = WatchAutoStart(), link = WatchRideLink()
            return (launcher.launches(for: packet, at: clock.now),
                    link.observe(packet, at: clock.now, workoutRunning: false, foreground: true) == .startWorkout)
        }
        for closes in [false, true] {
            rides.startWaits = true
            let trip = guide(skateOption())
            trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
            XCTAssertTrue(rides.awaitingMileage)
            trips.next()
            XCTAssertEqual(trip.state, .arrived)
            if closes { trips.close() }
            clock.now += 3
            rides.land()
            // The board publishes the ride's first packet before the trip hears the start landed.
            let first = packet(ride: clock.now)
            XCTAssertEqual(first.rideWorkout, false, closes ? "Closed first" : "Arrived first")
            XCTAssertTrue(passes(first) == (false, false), "Neither gate starts a workout")
            await settle { !rides.awaitingMileage }
            clock.now += 30
            XCTAssertTrue(passes(packet(ride: first.rideStart!)) == (false, false), "Nor a later packet of that ride")
            trips.close()

            rides.startWaits = false
            clock.now += 60
            let own = packet(ride: clock.now)
            XCTAssertNil(own.rideWorkout)
            XCTAssertTrue(passes(own) == (true, true), "The rider's own ride joins as before")
            rides.recording = nil
            clock.now += 60
        }
    }

    /// The guide's start fails after the trip closed, as the board lets a start's reading
    /// come only within 6 s. A ride the rider starts by hand soon after is theirs and joins; so is a new trip's ride
    /// with workouts On, started while the old start was still waiting.
    func testAFailedGuideStartNeverMarksTheNextRide() async throws {
        var settings = WatchDashboard()
        settings.startsWithPhoneRide = true
        func packet(ride: Date) -> WatchPacket {
            var packet = WatchPacket(sentAt: clock.now, connected: true, recording: true, dashboard: settings, setup: "", readings: [:],
                                     rideStart: ride)
            trips.stampRide(&packet)
            return packet
        }
        tracksTrips = false
        rides.startWaits = true
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertTrue(rides.awaitingMileage)
        trips.next()
        trips.close()
        clock.now += 6
        rides.awaitingMileage = false
        clock.now += 6
        XCTAssertNil(packet(ride: clock.now).rideWorkout, "The rider's own ride, after the guide's start failed")

        clock.now += 60
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        XCTAssertTrue(rides.awaitingMileage)
        trips.end()
        trips.close()
        tracksTrips = true
        rides.awaitingMileage = false
        clock.now += 2
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        clock.now += 1
        rides.land()
        XCTAssertNil(packet(ride: clock.now).rideWorkout, "A new trip with workouts On")
    }

    /// A trip's last packet holds no place, even mid-train: no line, position, distance or station.
    func testAnEndDuringATrainHoldsNoPlace() throws {
        trips.start(guide(mixedOption()), routes: [:], navigator: .coast)
        trips.end()
        let last = try XCTUnwrap(watch.sent.last)
        XCTAssertTrue(last.ended)
        XCTAssertEqual(last.title, "")
        XCTAssertTrue(last.path.isEmpty)
        XCTAssertNil(last.position)
        XCTAssertNil(last.transit)
        XCTAssertNil(last.distance)
    }

    /// The last packet of a trip with a workout: ended, held for the workout, with a tap and why.
    /// `tap`: the last tap's kind. An automatic end warns (`.alert`); an arrival or the rider's own end taps gently
    /// (`.turn`); an end found long after the fact, at launch, doesn't tap at all.
    private func assertWorkoutEnded(_ text: String, tap: WatchNav.Tap.Kind?, trip: UUID? = nil, sent: [WatchNav]? = nil,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let last = (sent ?? watch.sent).last
        XCTAssertEqual(last?.ended, true, "Ended", file: file, line: line)
        XCTAssertEqual(last?.workout, true, "The Watch ends and saves its workout", file: file, line: line)
        XCTAssertEqual(last?.tap?.kind, tap, "The last tap", file: file, line: line)
        XCTAssertEqual(last?.text, text, file: file, line: line)
        if let trip { XCTAssertEqual(last?.trip, trip, file: file, line: line) }
        // Nothing of a place in an end.
        XCTAssertEqual(last?.title, "", file: file, line: line)
        XCTAssertEqual(last?.path, [], file: file, line: line)
        XCTAssertNil(last?.position, file: file, line: line)
        XCTAssertNil(last?.distance, file: file, line: line)
        XCTAssertNil(last?.transit, file: file, line: line)
    }

    /// Killed mid-trip; reopened after the deadline but inside Resume's 10 min. The Watch's workout is told the trip
    /// ended, and a second kill still leaves Resume to offer.
    func testATripThatRanOutWhileClosedEndsTheWorkoutAndKeepsResume() async throws {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        let due = try XCTUnwrap(trips.deadline)
        clock.now = due + 60
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertTrue(reopened.canResume)
        assertWorkoutEnded("Trip ended · Took much longer than planned", tap: .alert, trip: trip.id)

        // Killed again two minutes later.
        clock.now += 120
        let again = makeSession()
        again.loadResumable()
        XCTAssertEqual(again.resumable?.ended?.reason, .overdue, "Resume is still offered")
    }

    func testArrivalEndsTheWorkoutWithATap() async {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0), (90, 0), (100, 10), (100, 50), (100, 100), (150, 100), (185, 100), (195, 100)]))
        XCTAssertEqual(trip.state, .arrived)
        assertWorkoutEnded("You’ve arrived", tap: .turn)
    }

    func testAnAutomaticEndEndsTheWorkout() async throws {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        clock.now = try XCTUnwrap(trips.deadline)
        trips.wakeUp()
        XCTAssertEqual(trips.ending?.reason, .overdue)
        assertWorkoutEnded("Trip ended · Took much longer than planned", tap: .alert)
    }

    func testEndEndsTheWorkout() async {
        trips.start(guide(skateOption()), routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        trips.end()
        assertWorkoutEnded("Trip ended", tap: .turn)
    }

    /// Resume lapses: nothing starts again, and nothing but the end reached the Watch after it.
    func testResumeExpiryLeavesNoWorkoutRunning() async throws {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        clock.now = try XCTUnwrap(trips.deadline)
        trips.wakeUp()
        let sent = watch.sent.count
        clock.now += TripSession.resumeWindow + 1
        trips.wakeUp()
        XCTAssertFalse(trips.canResume)
        XCTAssertEqual(workouts.started.count, 1)
        XCTAssertTrue(watch.sent.dropFirst(sent).allSatisfy(\.ended))
        assertWorkoutEnded("Trip ended · Took much longer than planned", tap: .alert, trip: trip.id)
    }

    /// Killed after an automatic end and reopened once Resume has lapsed: the Watch is told again, in case the first
    /// end never reached it.
    func testAnEndedTripFoundAfterItsResumeWindowEndsTheWorkout() async throws {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        clock.now = try XCTUnwrap(trips.deadline)
        trips.wakeUp()
        clock.now += TripSession.resumeWindow + 1
        let reopened = makeSession()
        reopened.loadResumable()
        XCTAssertNil(reopened.resumable)
        // Found at launch, more than 10 min after the trip ended: no buzz on the wrist for it.
        assertWorkoutEnded("Trip ended · Took much longer than planned", tap: nil, trip: trip.id)
    }

    /// Killed mid-trip; at the next launch the rider declines Resume: the Watch's workout for it ends.
    func testDecliningResumeEndsTheWorkout() async {
        let trip = guide(skateOption())
        trips.start(trip, routes: [0: Grid.routeA], navigator: .coast)
        await settle { !workouts.started.isEmpty }
        drive(Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        let reopened = makeSession()
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable)
        reopened.dropResumable()
        assertWorkoutEnded("Trip ended", tap: .turn, trip: trip.id)
    }

    // MARK: Live Activity

    func testTheRideActivityStepsAsideForTheTrip() {
        let rideHost = FakeRideHost()
        let ride = RideActivity(host: rideHost)
        let activity = TripActivity(host: host, ride: ride)
        activity.start(.init(phase: .leg, symbol: "map", text: "Skate"), at: Grid.start)
        XCTAssertTrue(ride.yielding)
        activity.end(nil)
        XCTAssertFalse(ride.yielding)
    }

    func testASwipedAwayTripActivityBringsBackTheRideActivity() {
        let ride = RideActivity(host: FakeRideHost())
        let activity = TripActivity(host: host, ride: ride)
        activity.start(.init(phase: .leg, symbol: "map", text: "Skate"), at: Grid.start)
        host.onGone?()
        XCTAssertFalse(ride.yielding, "The recording shows again")
        activity.update(.init(phase: .turn, symbol: "arrow.up", text: "Go"), at: Grid.start + 5)
        XCTAssertTrue(host.updates.isEmpty, "Gone until the next trip")
    }

    func testARefusedActivityLeavesTheRideActivityAlone() {
        host.allowed = false
        let ride = RideActivity(host: FakeRideHost())
        let activity = TripActivity(host: host, ride: ride)
        activity.start(.init(phase: .leg, symbol: "map", text: "Skate"), at: Grid.start)
        XCTAssertFalse(ride.yielding)
        activity.update(.init(phase: .turn, symbol: "arrow.up", text: "Go"), at: Grid.start + 5)
        XCTAssertTrue(host.updates.isEmpty)
    }

    func testTheActivityUpdatesOnChangeAndBeforeGoingStale() {
        let activity = TripActivity(host: host, ride: nil)
        let state = TripAttributes.ContentState(phase: .turn, symbol: "arrow.up", distance: "200 ft", text: "Go")
        activity.start(state, at: Grid.start)
        activity.update(state, at: Grid.start + 2)
        XCTAssertTrue(host.updates.isEmpty, "Nothing changed")
        var next = state
        next.distance = "150 ft"
        activity.update(next, at: Grid.start + 2.5)
        XCTAssertEqual(host.updates.count, 1)
        activity.update(next, at: Grid.start + 3)
        XCTAssertEqual(host.updates.count, 1, "At most once a second")
        activity.update(next, at: Grid.start + 2.5 + TripActivity.freshFor - 9)
        XCTAssertEqual(host.updates.count, 2, "Refreshed before it goes stale")
    }

    /// a live transit time on the Lock Screen goes stale when its feed does, not at the trip's
    /// deadline. A turn keeps its 30 s; with no live time the deadline applies as before.
    func testALiveTransitNoteGoesStaleWithItsFeed() {
        let leg = TripAttributes.ContentState(phase: .leg, symbol: "tram.fill", text: "Board the L", note: "Arrive 2:15 AM · live")
        let deadline = Grid.start + 3600, expires = Grid.start + 200
        XCTAssertEqual(TripActivity.staleDate(leg, at: Grid.start, deadline: deadline, liveUntil: expires), expires)
        XCTAssertEqual(TripActivity.staleDate(leg, at: Grid.start, deadline: deadline, liveUntil: nil), deadline)
        XCTAssertEqual(TripActivity.staleDate(leg, at: Grid.start, deadline: nil, liveUntil: expires), expires)
        let turn = TripAttributes.ContentState(phase: .turn, symbol: "arrow.up", distance: "200 ft", text: "Go")
        XCTAssertEqual(TripActivity.staleDate(turn, at: Grid.start, deadline: deadline, liveUntil: expires), Grid.start + TripActivity.freshFor)

        // Same text, but the feed's expiry is now sooner than the stale date showing: updated at once.
        let activity = TripActivity(host: host, ride: nil)
        activity.start(leg, at: Grid.start, deadline: deadline)
        activity.update(leg, at: Grid.start + 5, deadline: deadline, liveUntil: expires)
        XCTAssertEqual(host.staleDates.last ?? nil, expires)
    }

    /// A turn carries the live transit note too, so it goes stale at the sooner of its
    /// 30 s and the feed's expiry, never showing the note past it. A feed already expired leaves one second.
    func testATurnWithALiveNoteGoesStaleWithItsFeedToo() {
        let turn = TripAttributes.ContentState(phase: .turn, symbol: "arrow.up", distance: "200 ft", text: "Go", note: "L 1:45 AM · live")
        let deadline = Grid.start + 3600, expires = Grid.start + 12
        XCTAssertEqual(TripActivity.staleDate(turn, at: Grid.start, deadline: deadline, liveUntil: expires), expires)
        XCTAssertEqual(TripActivity.staleDate(turn, at: Grid.start, deadline: nil, liveUntil: expires), expires)
        XCTAssertEqual(TripActivity.staleDate(turn, at: Grid.start, deadline: deadline, liveUntil: Grid.start - 5), Grid.start + 1)
        XCTAssertEqual(TripActivity.staleDate(turn, at: Grid.start, deadline: Grid.start + 8, liveUntil: expires), Grid.start + 8)

        let activity = TripActivity(host: host, ride: nil)
        activity.start(turn, at: Grid.start, deadline: deadline)
        activity.update(turn, at: Grid.start + 2, deadline: deadline, liveUntil: expires)
        XCTAssertEqual(host.staleDates.last ?? nil, expires, "Sent at once")
    }
}

@MainActor
final class FakeRideHost: RideActivityHost {
    var allowed = true
    func start(_ attributes: RideAttributes, _ content: ActivityContent<RideAttributes.ContentState>) throws {}
    func update(_ content: ActivityContent<RideAttributes.ContentState>) {}
    func end(_ content: ActivityContent<RideAttributes.ContentState>?, dismissAt: Date?) {}
}

/// Core Location's manager with the authorization a test sets. Never asks, never starts the radio.
final class StubManager: CLLocationManager {
    var status = CLAuthorizationStatus.authorizedWhenInUse
    var accuracy = CLAccuracyAuthorization.fullAccuracy
    private(set) var updating = false
    private var background = false

    override var authorizationStatus: CLAuthorizationStatus { status }
    override var accuracyAuthorization: CLAccuracyAuthorization { accuracy }
    override var allowsBackgroundLocationUpdates: Bool {
        get { background }
        set { background = newValue }
    }
    override func requestWhenInUseAuthorization() {}
    override func startUpdatingLocation() { updating = true }
    override func stopUpdatingLocation() { updating = false }
}
