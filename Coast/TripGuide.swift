import CoreLocation
import Foundation
import Observation

// Step-by-step guidance for a planned trip that mixes skating and transit.
// Board safety: rides start and end only through `BoardSession.requestBoundary`, the same path as
// the ride button, and `tagActiveRide` changes only the saved ride. Nothing here writes to the board.

/// One step of the trip view, built from the plan's itinerary.
struct TripLeg: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case skate, walk, ride }
    let id: Int
    let kind: Kind
    /// Where the leg ends: the station, the stop to get off at, or the destination.
    let end: Spot
    let endName: String
    let miles: Double
    /// Skating or walking time on the street, or time on the train. Stairs and changes are kept apart,
    /// because they take the same time however far the street part has gone.
    let minutes: Double
    /// Stairs and walking through stations on a skate or walk leg.
    var stairs = 0.0
    let ride: TransitRide?
    /// A change inside the station before this ride.
    let change: String?
    /// Minutes the change takes, before the wait for this ride.
    var transfer = 0.0
    var skates: Bool { kind == .skate }
    /// Straight-line miles from the leg's start, which decide whether it gets a street route.
    var straight = 0.0
    /// Shorter than this in a straight line, a street leg gets no route from Apple: a few steps to an entrance.
    static let streetRouteMiles = 0.05
    var needsStreetRoute: Bool { kind != .ride && straight > Self.streetRouteMiles }
    /// "Exit by the stairs, northeast side": a street leg that leaves a station by an entrance the timetable knows.
    var exit: String?

    /// "Board the L toward 8 Av at Bedford Av". A line the live feed swapped in names the stop to get off instead. With
    /// no run left to board, "L from Bedford Av · no trains listed", never Board.
    var title: String {
        switch kind {
        case .ride:
            guard let ride else { return "" }
            if ride.unserved { return "\(ride.line) from \(ride.from.name) · no \(ride.bus ? "buses" : "trains") listed" }
            return "Board the \(ride.line) \(ride.way) at \(ride.from.name)"
        case .skate: return exit ?? "Skate to \(endName)"
        case .walk: return exit ?? "Walk to \(endName)"
        }
    }

    /// "Get off at 14 St–Union Sq · 3 stops", under a ride's title.
    var getOff: String? {
        guard let ride else { return nil }
        return (["Get off at \(ride.to.name)"] + [ride.stopCount].compactMap { $0 }).joined(separator: " · ")
    }

    /// How to leave the station, from the entrance the street leg starts at. Nil without an exit entrance.
    static func exitWords(_ entrance: Entrance?, station: Spot) -> String? {
        guard let entrance, entrance.exit else { return nil }
        let way: String = switch entrance.kind {
        case .stairs: "Exit by the stairs"
        case .elevator: "Exit by the elevator"
        case .escalator: "Exit by the escalator"
        case .ramp: "Exit by the ramp"
        case .other: "Exit"
        }
        // A platform's middle and its entrance a few steps apart give no useful side.
        guard station.meters(to: entrance.spot) >= 15 else { return way }
        let sides = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"]
        return "\(way), \(sides[Int((station.bearing(to: entrance.spot) + 22.5) / 45) % 8]) side"
    }

    /// Minutes this leg takes once the rider starts it: a change, the wait and the ride, or street and stairs.
    var planned: Double { transfer + (ride?.wait ?? 0) + minutes + stairs }

    static func build(_ option: TripOption, destination: String) -> [TripLeg] {
        var legs: [TripLeg] = [], change: (name: String, minutes: Double)?
        var leaving: TransitStop?
        let steps = option.itinerary.steps
        for (position, step) in steps.enumerated() {
            switch step {
            case .ride(let ride):
                legs.append(TripLeg(id: legs.count, kind: .ride, end: ride.to.spot, endName: ride.to.name, miles: 0,
                                    minutes: ride.minutes, ride: ride, change: change?.name, transfer: change?.minutes ?? 0))
                change = nil
                leaving = ride.to
            case .move(let move):
                if move.inStation { change = (move.toward, move.minutes + move.station); continue }
                let last = position == steps.count - 1
                legs.append(TripLeg(id: legs.count, kind: move.walking ? .walk : .skate, end: move.to,
                                    endName: last || move.toward.isEmpty ? destination : move.toward, miles: move.miles,
                                    minutes: move.minutes, stairs: move.station, ride: nil, change: nil,
                                    straight: move.from.miles(to: move.to),
                                    exit: leaving.flatMap { exitWords(move.entrance, station: $0.spot) }))
                leaving = nil
            }
        }
        return legs
    }
}

/// A location fix, copied out of Core Location so the guide's logic can be tested with made-up ones.
struct TripFix: Equatable, Sendable {
    let spot: Spot
    /// Meters. Negative means invalid, as in `CLLocation.horizontalAccuracy`.
    let accuracy: Double
    let time: Date
    /// Meters per second and degrees from north. Negative when Core Location doesn't know.
    var speed = -1.0
    var course = -1.0

    init(spot: Spot, accuracy: Double, time: Date, speed: Double = -1, course: Double = -1) {
        self.spot = spot
        self.accuracy = accuracy
        self.time = time
        self.speed = speed
        self.course = course
    }

    init(_ point: CLLocation) {
        spot = Spot(lat: point.coordinate.latitude, lon: point.coordinate.longitude)
        accuracy = point.horizontalAccuracy
        time = point.timestamp
        speed = point.speedAccuracy >= 0 ? point.speed : -1
        course = point.courseAccuracy >= 0 ? point.course : -1
    }
}

/// Which fixes say where the rider is now. One check before any part of the trip sees a fix: the route follower, the
/// guide and the trip monitor. Core Location can hand over a cached fix from before Start, a batch
/// queued while Coast was suspended, or, with a skewed clock, a time ahead of ours.
struct FreshFixes: Equatable, Sendable {
    /// Seconds a fix may be ahead of the phone's clock.
    static let ahead = 1.0
    /// Seconds a fix may be from before Start or Resume: the first fixes handed over can be a moment old. A cached fix
    /// from earlier than this says nothing about where the rider is now.
    static let startGrace = 5.0
    /// When the trip began listening: Start or Resume.
    let since: Date
    private(set) var last: Date?

    init(since: Date) { self.since = since }

    mutating func admit(_ fix: TripFix, now: Date) -> Bool {
        let age = now.timeIntervalSince(fix.time)
        guard fix.time >= since - Self.startGrace, (-Self.ahead...TripProgress.oldest).contains(age), fix.time > last ?? .distantPast else { return false }
        last = fix.time
        return true
    }
}

/// When a fix moves the trip to its next step. Distances are project choices. The
/// destination itself is the trip monitor's, with S22's one arrival rule.
enum TripProgress {
    /// Close enough to a station entrance. Station coordinates are the platform's middle.
    static let arriveMeters = 80.0
    /// Out of the train near the stop to get off at. Wider, because exits can be a block away.
    static let exitMeters = 250.0
    /// Fixes worse than this say nothing about which corner the rider is on.
    static let worstAccuracy = 100.0
    /// Fixes older than this are ignored. A queued fix can arrive late after the app was suspended.
    static let oldest = 30.0

    enum Result: Equatable {
        case stay
        case advance
    }

    static func check(_ legs: [TripLeg], at index: Int, fix: TripFix, now: Date) -> Result {
        guard legs.indices.contains(index), (0...worstAccuracy).contains(fix.accuracy),
              abs(now.timeIntervalSince(fix.time)) <= oldest else { return .stay }
        let leg = legs[index]
        let slack = min(fix.accuracy, 40)
        switch leg.kind {
        case .skate, .walk:
            guard index < legs.count - 1, fix.spot.meters(to: leg.end) <= arriveMeters + slack else { return .stay }
            return .advance
        case .ride:
            guard let ride = leg.ride, fix.spot.meters(to: ride.to.spot) <= exitMeters + slack,
                  fix.spot.meters(to: ride.from.spot) > exitMeters + slack else { return .stay }
            return .advance
        }
    }
}

/// Departures and leave-by times. The platform buffer is a project choice.
enum TripTiming {
    /// Minutes kept in hand on top of `LiveTransit.margin`, for ticket gates and finding the platform.
    static let platformBuffer = 1.5
    /// Streets add about 30% to the straight line, as in `TransitMap.near`.
    static let streetFactor = 1.3

    struct Board: Equatable, Sendable {
        /// Runs the rider can catch, soonest first: live where a feed has them, scheduled from the timetable otherwise.
        /// Empty with neither. No frequency is made up from one wait: each run is a real one.
        let departures: [RideDeparture]

        /// Some departure comes from a current feed.
        var live: Bool { departures.contains { $0.source != .scheduled } }
        /// The source the mark beside the first time shows: that time's own, so Live never sits beside a scheduled time.
        /// Nil with no times.
        func mark(now: Date) -> TimeSource? { departures.first.flatMap { TripTiming.shownSource($0, now: now) } }
    }

    static func board(for ride: TransitRide, live: LiveTransit, reaching arrival: Date, now: Date) -> Board {
        var runs = live.runs(for: ride, after: arrival, now: now, limit: 3)
        // Without a timetable or feed to ask, the run the plan chose, while it can still be caught, and
        // only while no current feed has cancelled or overtaken it.
        if runs.isEmpty, let departs = ride.scheduledDeparts, departs >= arrival + LiveTransit.margin, !live.excludes(ride, now: now) {
            runs = [RideDeparture(departs: departs, arrives: ride.scheduledArrives ?? departs + ride.scheduled * 60, source: .scheduled,
                                  route: ride.route, toward: ride.toward, run: ride.run, calls: ride.calls, fetched: nil)]
        }
        return Board(departures: runs)
    }

    /// A feed this old says its age rather than "in N min": the rider may be underground with no signal.
    static let showAgeAfter: TimeInterval = 120

    /// One line per source (S21 §3.7.3 item 2):
    /// - live: "1:45 AM · live, in 6 min", or "1:45 AM · live · 4 min ago" once the feed is two minutes old;
    /// - live boarding: "1:45 AM · live · arrival scheduled";
    /// - scheduled: "1:45 AM · scheduled";
    /// - aged: "about 1:45 AM · last seen 6 min ago". Live data older than `LiveTransit.staleAfter` is never called live,
    ///   and never scheduled either: it is an estimate.
    static func line(_ run: RideDeparture, now: Date) -> String {
        let time = run.departs.formatted(date: .omitted, time: .shortened)
        if let age = age(run, now: now) { return "about \(time) · last seen \(age) min ago" }
        return "\(time) · \(sourceWords(run, now: now))"
    }

    /// Live data too old to call live, and how many whole minutes old it is. Nil for live data still current and
    /// for scheduled times.
    static func age(_ run: RideDeparture, now: Date) -> Int? {
        guard run.source != .scheduled, let fetched = run.fetched, now.timeIntervalSince(fetched) >= LiveTransit.staleAfter else { return nil }
        return Int(now.timeIntervalSince(fetched) / 60)
    }

    /// The words after the time, for a departure or an arrival.
    static func sourceWords(_ run: RideDeparture, now: Date) -> String {
        if let age = age(run, now: now) { return "last seen \(age) min ago" }
        guard let source = shownSource(run, now: now), source != .scheduled else { return "scheduled" }
        let age = run.fetched.map { now.timeIntervalSince($0) } ?? 0
        var words = age >= showAgeAfter ? "live · \(Int(age / 60)) min ago" : "live, \(countdown(run.departs, now: now))"
        if source == .liveBoarding { words = age >= showAgeAfter ? words + " · arrival scheduled" : "live · arrival scheduled" }
        return words
    }

    /// What VoiceOver says for `line`: the source spelled out, never only a colour or a dot.
    static func spoken(_ run: RideDeparture, now: Date) -> String {
        let time = run.departs.formatted(date: .omitted, time: .shortened)
        if let age = age(run, now: now) { return "Leaves about \(time), estimate last seen \(age) minutes ago" }
        switch shownSource(run, now: now) {
        case .live?:
            let age = run.fetched.map { now.timeIntervalSince($0) } ?? 0
            return age >= showAgeAfter ? "Leaves \(time), live time from \(Int(age / 60)) minutes ago"
                : "Leaves \(time), live time, \(countdown(run.departs, now: now, spoken: true))"
        case .liveBoarding?:
            let age = run.fetched.map { now.timeIntervalSince($0) } ?? 0
            return age >= showAgeAfter ? "Leaves \(time), live departure from \(Int(age / 60)) minutes ago, scheduled arrival"
                : "Leaves \(time), live departure, scheduled arrival"
        case .scheduled?, nil: return "Leaves \(time), scheduled time"
        }
    }

    /// The source to show now. Nil for live data too old to trust: no longer live, and never relabeled scheduled. The guide shows the run's own timetable time instead where it has one.
    static func shownSource(_ run: RideDeparture, now: Date) -> TimeSource? {
        guard run.source != .scheduled else { return .scheduled }
        return age(run, now: now) == nil ? run.source : nil
    }

    private static func countdown(_ time: Date, now: Date, spoken: Bool = false) -> String {
        let minutes = max(0, Int((time.timeIntervalSince(now) / 60).rounded(.down)))
        if minutes == 0 { return "due now" }
        return spoken ? "in \(minutes) minute\(minutes == 1 ? "" : "s")" : "in \(minutes) min"
    }

    /// The option's first ride and the minutes it takes to reach its platform.
    static func firstRide(_ option: TripOption) -> (ride: TransitRide, minutes: Double)? {
        let legs = TripLeg.build(option, destination: "")
        guard let first = legs.firstIndex(where: { $0.kind == .ride }), let ride = legs[first].ride else { return nil }
        return (ride, legs[..<first].reduce(0) { $0 + $1.planned } + legs[first].transfer)
    }

    /// When to set off so the skate gets the rider to the platform with the buffer to spare.
    static func leaveBy(_ departure: Date, minutesToPlatform: Double) -> Date {
        departure.addingTimeInterval(-(minutesToPlatform + platformBuffer) * 60 - LiveTransit.margin)
    }

    /// Minutes still to go on the current leg. A ride leg counts its change, wait and ride down from when
    /// the leg began. A skate or walk leg goes from the last fix when there is one, otherwise from the time
    /// spent on it. The leg's own pace (SkatePace for skating) sets the rate. Only the street part scales
    /// with distance: stairs take as long near the station as far from it.
    static func minutesLeft(on leg: TripLeg, fix: TripFix?, started: Date, now: Date) -> Double {
        let spent = now.timeIntervalSince(started) / 60
        guard leg.kind != .ride else { return max(0, leg.planned - spent) }
        // An old fix, for example from before Precise Location was turned off, would freeze the estimate.
        if let fix, (0...TripProgress.worstAccuracy).contains(fix.accuracy), leg.miles > 0.01,
           abs(now.timeIntervalSince(fix.time)) <= TripProgress.oldest * 4 {
            let miles = fix.spot.miles(to: leg.end) * streetFactor
            return min(leg.minutes * 3, miles / leg.miles * leg.minutes) + leg.stairs
        }
        return max(0, leg.minutes + leg.stairs - spent)
    }

    /// The first catchable departure and when to leave for it, for the plan before the trip starts. A scheduled run
    /// gives a leave-by too (S21): the timetable's times are exact, and the line says they are scheduled.
    static func plan(_ option: TripOption, live: LiveTransit, now: Date) -> (ride: TransitRide, board: Board, leaveBy: Date?)? {
        guard let (ride, before) = firstRide(option) else { return nil }
        let board = board(for: ride, live: live, reaching: now.addingTimeInterval(before * 60), now: now)
        // Every listed departure can be caught by leaving now. Leaving later still catches the first one.
        return (ride, board, board.departures.first.map { leaveBy($0.departs, minutesToPlatform: before) })
    }

    /// "Leave by 1:38 AM", with "(scheduled)" when the departure it aims for isn't live. "Leave now" inside a minute.
    static func leaveText(_ leave: Date, for run: RideDeparture?, now: Date) -> String {
        let start = leave.timeIntervalSince(now) < 60 ? "Leave now" : "Leave by \(leave.formatted(date: .omitted, time: .shortened))"
        guard let run else { return start }
        if age(run, now: now) != nil { return start + " (estimate)" }
        return shownSource(run, now: now) == .scheduled ? start + " (scheduled)" : start
    }

    /// "L 1:45 AM · live" on the way, "Arrive about 2:15 AM · last seen 2:05 AM" aboard: the Lock Screen's transit
    /// note. It redraws only when times change, so an old time says when it was seen rather than how long ago. A live
    /// boarding time's arrival is scheduled.
    static func note(_ run: RideDeparture, arriving: Bool, now: Date) -> String {
        let time = (arriving ? run.arrives : run.departs).formatted(date: .omitted, time: .shortened)
        if age(run, now: now) != nil, let fetched = run.fetched {
            return "about \(time) · last seen \(fetched.formatted(date: .omitted, time: .shortened))"
        }
        let source = shownSource(run, now: now)
        return "\(time) · " + (source == .live || source == .liveBoarding && !arriving ? "live" : "scheduled")
    }
}

/// What trip guidance needs from the board session. `BoardSession` conforms; tests use a fake.
@MainActor
protocol TripRideControl: AnyObject {
    var connected: Bool { get }
    /// The recording ride and the trip it belongs to.
    var recording: (id: UUID, trip: UUID?)? { get }
    /// A start or finish is waiting for its mileage reading.
    var awaitingMileage: Bool { get }
    /// The current Bluetooth link. A held start runs only on the link it was asked on.
    var link: UUID? { get }
    func requestBoundary(_ purpose: MileageBoundary)
    func tagActiveRide(trip: UUID)
    func saveTrip(_ record: TripRecord)
}

extension BoardSession {
    /// "Track trips as Watch workouts", for a trip's choice fixed at its first Start. Nil in Demo, which never opens a
    /// real Watch workout and fixes no choice: a trip begun there follows the rider's own setting
    /// when resumed after it.
    var tripWorkoutChoice: Bool? { demo ? nil : prefs.watchLayout.tracksTrips }
    /// `TripSession.tracksTrips` as the app wires it. Nil, deciding nothing, once the session is gone.
    var tripWorkoutSetting: () -> Bool? { { [weak self] in self?.tripWorkoutChoice } }
}

extension BoardSession: TripRideControl {
    var link: UUID? { linkID }
    var recording: (id: UUID, trip: UUID?)? { active.map { ($0.id, $0.tripID) } }

    func saveTrip(_ record: TripRecord) {
        // Trips whose rides were all deleted go too.
        var trips = TripRecord.referenced(prefs.trips ?? [], rides: prefs.rides, active: active?.tripID)
        trips.removeAll { $0.id == record.id }
        trips.insert(record, at: 0)
        prefs.trips = Array(trips.prefix(TripRecord.kept))
    }

    /// Deletes a saved ride, and its trip's destination once no saved or recording ride belongs to that trip.
    /// Route files and caches are the caller's to remove.
    func deleteRide(_ id: UUID) {
        var next = prefs
        next.rides.removeAll { $0.id == id }
        next.trips = next.trips.map { TripRecord.referenced($0, rides: next.rides, active: active?.tripID) }
        prefs = next
    }
}

extension TripRecord {
    /// The records some saved ride, or the recording one, still belongs to.
    static func referenced(_ records: [TripRecord], rides: [Ride], active: UUID?) -> [TripRecord] {
        let kept = Set(rides.compactMap(\.tripID) + [active].compactMap { $0 })
        return records.filter { kept.contains($0.id) }
    }
}

@MainActor @Observable
final class TripGuide: Identifiable {
    enum State: Equatable { case active, arrived, ended }

    let id: UUID
    let destination: String
    private(set) var started: Date
    private(set) var option: TripOption
    private(set) var legs: [TripLeg]
    private(set) var index = 0
    private(set) var legStarted: Date
    private(set) var state = State.active
    private(set) var live: LiveTransit
    private(set) var fix: TripFix?
    /// Shown under the current step, such as a board that isn't connected.
    private(set) var notice: String?
    /// A skate leg is here but no ride is recording. One tap starts it: location, a resume or a reconnection never
    /// does (Release20-Bluetooth M2 and L5).
    private(set) var offersSkate = false
    /// A ride is still recording after the trip arrived on its own, ended, or a station radius moved on with the phone
    /// locked. Only a tap finishes it: the rider taps End ride.
    private(set) var offersFinish = false
    /// The rider tapped their arrival, so a start still waiting for its reading is finished when it lands.
    private var arrivedByTap = false
    /// Coast is on screen. `TripSession` sets it from the scene.
    @ObservationIgnored var foreground = true
    /// The option the trip started with, then the other ways the planner found, in its order.
    private let choices: [TripOption]
    /// The rider reached the destination, frozen once so the door-to-door time stops growing.
    private(set) var finishedAt: Date?
    /// Rides recorded for this trip, oldest first.
    private(set) var rides: [UUID] = []
    /// Failed live refreshes in a row, for backoff.
    private(set) var failures = 0
    /// The departure the rider set off for, kept until they reach that ride and moved as live data moves it (S23).
    /// Live or scheduled; `missed` only ever judges a live one.
    struct Aim: Equatable, Sendable {
        let leg: Int
        var departs: Date
        var trip: String?
        var source: TimeSource = .live
    }
    private(set) var aim: Aim?
    /// The whole run behind `aim`: its arrival, calls and run key.
    @ObservationIgnored private(set) var aimedRun: RideDeparture?
    /// The run aimed for when the rider reached its station, and its last known arrival at the stop to get off. The
    /// live arrival is kept when the feed goes stale underground, so a delay seen once still extends the trip (S22).
    @ObservationIgnored private var boarded: Aim?
    @ObservationIgnored private var liveArrival: Date?
    /// The run the rider is on or waiting for at the platform, with its latest times (S23).
    private(set) var boardedRun: RideDeparture?
    /// A live train or bus the rider was heading for left before they reached it. The guide aims at the next run of
    /// the same ride and keeps this until they move on, for the card that offers Maps.
    private(set) var missedRun: Aim?
    /// The next run after a miss, within `nextRunWithin`. Nil leaves only Maps to offer.
    private(set) var nextRun: RideDeparture?
    static let nextRunWithin: TimeInterval = 30 * 60
    /// What was last said about each tracked run, by leg, so a change is said once and jitter not at all.
    @ObservationIgnored private var heard: [Int: Heard] = [:]
    /// An aim `checkAim` let go of, still to be said, and each one said, by leg and departure.
    @ObservationIgnored private var dropped: Dropped?
    @ObservationIgnored private var droppedSaid: Set<String> = []
    /// A train or bus can leave this much before its last prediction. Gone from a feed nearer its time than this, a
    /// run may have left with the rider aboard, so only `noteMissed`, from where the rider is, says it was missed.
    static let leavesEarly: TimeInterval = 120
    /// A move of the aimed or ridden run smaller than this is jitter.
    static let noticeAfter: TimeInterval = 180
    /// A connection flips between catchable and not only past this much slack, so an estimate wobbling at the edge is
    /// never said twice.
    static let catchSlack: TimeInterval = 60

    @ObservationIgnored private let control: any TripRideControl
    @ObservationIgnored private let source: any LiveSource
    @ObservationIgnored private let clock: () -> Date
    /// A start this guide asked for and hasn't seen yet. Observed, so End waits for it.
    private(set) var wantsRide = false
    /// A tapped start for the next skate leg, held until this trip's previous ride has finished. Kept only for
    /// `holdFor` and only on the link it was asked on, so a late finish or a reconnection never starts a ride.
    @ObservationIgnored private var held: (until: Date, link: UUID?)?
    static let holdFor: TimeInterval = 10
    /// Picked up after Coast was closed. `begin` offers the ride instead of starting one.
    @ObservationIgnored private var resuming = false
    /// Told which skate leg of which option each ride of this trip records, counting skate legs from 0, so the
    /// plan compares that ride with that leg's time only.
    @ObservationIgnored var claimed: ((_ ride: UUID, _ option: String, _ leg: Int) -> Void)?

    static let notConnected = "Board not connected — ride won’t record."
    static let didNotStart = "Ride didn’t start. Check the board, then tap Start skating."

    init(option: TripOption, alternatives: [TripOption], destination: String, live: LiveTransit, control: any TripRideControl,
         source: any LiveSource, clock: @escaping () -> Date = { .now }, id: UUID = UUID()) {
        self.id = id
        self.option = option
        choices = [option] + alternatives.filter { $0.id != option.id }
        self.destination = destination
        self.live = live
        self.control = control
        self.source = source
        self.clock = clock
        let now = clock()
        started = now
        legStarted = now
        legs = TripLeg.build(option, destination: destination)
    }

    var leg: TripLeg { legs[index] }
    /// The guide's clock, which the view draws times from.
    var now: Date { clock() }
    /// Every way but the current one, offered until the rider boards.
    var alternatives: [TripOption] { choices.filter { $0.id != option.id } }
    var isLast: Bool { index == legs.count - 1 }
    var canSwitch: Bool { state == .active && legs[...index].allSatisfy { $0.kind != .ride } && !alternatives.isEmpty }
    /// True when a ride of this trip is recording.
    var recording: Bool { control.recording?.trip == id }
    /// A ride start is waiting for the board. Leaving now would let it record untracked, so the view waits.
    var starting: Bool { wantsRide && control.awaitingMileage }
    var hasLiveSource: Bool { !(source is NoLiveTimes) }
    /// Whether a train or bus is still ahead.
    var ridesAhead: Bool { nextRide != nil }
    /// The rider has reached a train or bus leg of this trip: Apple's re-check stops there.
    var boardedAny: Bool { legs[...index].contains { $0.kind == .ride } }
    /// Live times refresh until the rider gets off the last train or bus, not just until they board it (S23).
    var refreshes: Bool { state == .active && hasLiveSource && (leg.kind == .ride || ridesAhead) }
    /// Seconds to the next live refresh: 30, doubling after each failure up to five minutes.
    var refreshDelay: Double { min(300, 30 * pow(2, Double(min(failures, 4)))) }

    // MARK: Lifecycle

    func begin() {
        aimForNextRide()
        if let ride = control.recording {
            // Already riding: this ride is the first leg.
            if ride.trip == nil, leg.skates { claim(ride.id) }
            return
        }
        if leg.skates, resuming {
            if control.connected { offersSkate = true } else { notice = Self.notConnected }
        } else if leg.skates {
            startRide()
        } else if legs.contains(where: \.skates), !control.connected {
            notice = Self.notConnected
        }
    }

    /// What moved the trip on. Only a tap starts a ride; the station radius doesn't end one unseen.
    private enum Cause { case tap, follower, radius }

    /// Next step by hand, for when location is off or underground.
    func next() { advance(.tap) }

    /// The route follower's arrival at a station: fixes on the routed end. It may end a skate leg's ride. The
    /// destination is the trip monitor's (`reachedDestination`).
    func reached() { advance(.follower) }

    /// Picks the trip up at the leg it was on when Coast was closed. Call before `begin()`. `legStarted` is when that leg
    /// began, so a ride's times stay where they were; older files have none and the leg starts now. `platform` is when
    /// the rider was counted on that ride's platform, so runs that left before it stay out.
    /// `exclusions` are the runs a feed had ruled out, so the timetable never offers them back.
    func resume(at index: Int, started: Date, legStarted: Date? = nil, platform: Date? = nil, exclusions: [LiveTransit.Exclusion] = []) {
        guard legs.indices.contains(index) else { return }
        self.index = index
        self.started = started
        live.held = exclusions
        if let legStarted { self.legStarted = legStarted }
        reachedPlatform = leg.kind == .ride ? platform : nil
        resuming = true
        // Back on a train or bus: the run the resume file kept, followed until live data finds it.
        if leg.kind == .ride { follow(Self.planned(leg.ride)) }
    }

    /// The one-tap start, offered when the rider seems to be off the train. Only a skate leg records.
    func startSkating() {
        guard leg.skates else { offersSkate = false; return }
        startRide()
    }

    /// The rider tapped their arrival. Finishes the trip's ride.
    func arrive() { arrive(finishing: true) }

    /// Ends the recording a background station radius left running.
    func endRide() {
        offersFinish = false
        finishRide()
    }

    /// `finishing` only for a tap. Every automatic arrival leaves a recording ride to the rider (S22).
    private func arrive(finishing: Bool) {
        guard state == .active else { return }
        arrivedByTap = finishing
        if finishing { finishRide() } else { offersFinish = recording }
        state = .arrived
        finishedAt = clock()
        offersSkate = false
        close()
    }

    /// Stops guidance. A recording ride keeps going; the rider ends it like any ride, and the trip offers End ride.
    func end() {
        guard state == .active else { return }
        state = .ended
        finishedAt = clock()
        offersSkate = false
        offersFinish = recording
        held = nil
        close()
    }

    /// Resume after an automatic end (S22): the same trip, at the same leg, offering a ride rather than starting one.
    /// The rider's Resume times the leg again from now and drops the train it was aimed at or boarded and that train's
    /// last arrival: they belong to before the end, and an overdue ride would end again on its own stale arrival. On a train or bus leg the run is found again from here, as the countdown would: a
    /// timetable run that left before Resume never comes back. A relaunch checks the saved leg
    /// start before this, so its first deadline is the original.
    func reopen() {
        guard state == .ended else { return }
        state = .active
        finishedAt = nil
        resuming = true
        legStarted = clock()
        reachedPlatform = nil
        dropped = nil
        boarded = nil
        liveArrival = nil
        aim = nil
        // The rider may be on board: a run that left is no evidence against the ride, so it keeps what it knows.
        if leg.kind == .ride { rebase(from: platform, forgetting: false) }
        begin()
    }

    /// The trip monitor's arrival at the destination. Never ends a recording.
    func reachedDestination() { arrive(finishing: false) }

    // MARK: Trip monitor

    /// Where the trip set out from.
    var origin: Spot? {
        switch option.itinerary.steps.first {
        case .move(let move): move.from
        case .ride(let ride): ride.from.spot
        case nil: nil
        }
    }

    var destinationSpot: Spot? { legs.last?.end }

    /// Planned seconds from leg `from` to the door.
    func planned(from first: Int = 0) -> TimeInterval { legs[first...].reduce(0) { $0 + $1.planned } * 60 }

    /// What the trip monitor needs to know now: the ride's live or scheduled arrival, any delay live data has shown,
    /// and whether the rider is on or waiting for a train or bus.
    func moment(at now: Date) -> TripMonitor.Moment {
        var moment = TripMonitor.Moment(time: now)
        if leg.ride != nil {
            let scheduled = scheduledArrival
            trackArrival(now: now)
            moment.rideArrival = liveArrival ?? scheduled
            moment.delay = liveArrival.map { max(0, $0.timeIntervalSince(scheduled)) } ?? 0
            moment.transit = true
        } else if let next = nextRide, next == index + 1, let station = legs[next].ride?.from.spot, let fix,
                  fix.spot.meters(to: station) <= TripProgress.exitMeters {
            moment.transit = true
        }
        return moment
    }

    /// Takes another option before boarding. A recording ride carries on on a skate leg. The old leg's offer,
    /// notice and held start go: they belonged to that leg. A start still in flight stays wanted, so `sync`
    /// tags it when it lands and ends it at once if the new first leg doesn't skate.
    func choose(_ other: TripOption) {
        guard canSwitch, other.id != option.id, choices.contains(where: { $0.id == other.id }) else { return }
        option = other
        // A ride carrying on belongs to the new way now, so it no longer matches the old way's leg.
        if let ride = control.recording, ride.trip == id { claimed?(ride.id, other.id, 0) }
        legs = TripLeg.build(other, destination: destination)
        index = 0
        legStarted = clock()
        reachedPlatform = nil
        aim = nil
        aimedRun = nil
        missedRun = nil
        nextRun = nil
        heard = [:]
        dropped = nil
        droppedSaid = []
        aimForNextRide()
        offersSkate = false
        notice = nil
        held = nil
        if leg.skates {
            if !recording, !wantsRide { startRide() }
        } else {
            finishRide()
            if legs.contains(where: \.skates), !control.connected { notice = Self.notConnected }
        }
    }

    /// Saved only for trips with a recorded ride, so a destination is kept only next to rides the rider can delete.
    private func close() {
        guard !rides.isEmpty else { return }
        control.saveTrip(record)
    }

    private var record: TripRecord {
        var record = TripRecord(id: id, destination: destination, start: started)
        record.end = finishedAt
        return record
    }

    // MARK: Location

    /// A fix on a followed street leg. The route follower, not the end radius, decides when it's done.
    func track(_ fix: TripFix) {
        guard state == .active else { return }
        self.fix = fix
        checkAim(now: clock(), feeds: false)
    }

    func ingest(_ fix: TripFix) {
        guard state == .active else { return }
        self.fix = fix
        switch TripProgress.check(legs, at: index, fix: fix, now: clock()) {
        case .stay: break
        case .advance: advance(.radius)
        }
        checkAim(now: clock(), feeds: false)
    }

    private func advance(_ cause: Cause) {
        guard state == .active else { return }
        guard !isLast else { arrive(finishing: cause == .tap); return }
        let finishing = cause != .radius || foreground
        let leaving = leg
        let now = clock()
        // When the rider is on the next ride's platform, as its countdown counted it: the stairs still ahead and any
        // change inside the station. Off a train, from now.
        let platform = leaving.kind == .ride ? now.addingTimeInterval(legs[index + 1].transfer * 60) : reaching(index + 1, now: now)
        index += 1
        legStarted = now
        reachedPlatform = leg.kind == .ride ? platform : nil
        missedRun = nil
        nextRun = nil
        boarded = nil
        boardedRun = nil
        liveArrival = nil
        if leg.kind == .ride {
            // The aimed run is boarded, as service lists it now, while it can still be caught on the platform and no
            // current feed has cancelled it or taken it off this stop. Otherwise the countdown's own rule picks the run,
            // and the old aim only ever explains a miss.
            if let aim, aim.leg == index, let aimed = aimedRun, let run = eligible(aimed, aim: aim, from: platform, now: now) {
                take(run, ready: platform, now: now)
            } else {
                rebase(from: platform, forgetting: true)
            }
            // What the rider was told when they reached it: later delays are counted from here.
            let arrives = boardedRun?.arrives ?? scheduledArrival
            heard[index] = Heard(leg: index, expected: arrives, said: arrives)
        }
        aimForNextRide()
        offersSkate = false
        if leaving.skates, !leg.skates {
            if finishing { finishRide() } else { offersFinish = recording }
        }
        if leg.skates, !leaving.skates {
            if cause == .tap { startRide() } else { offersSkate = true }
        }
    }

    // MARK: Rides

    private func startRide() {
        offersSkate = false
        guard state == .active else { return }
        if let ride = control.recording {
            if ride.trip == nil { claim(ride.id) }
            // The last leg's finish is still waiting for its reading. Start once it lands, if it lands soon.
            if ride.trip == id, control.awaitingMileage { held = (clock().addingTimeInterval(Self.holdFor), control.link) }
            return
        }
        guard control.connected else { notice = Self.notConnected; return }
        notice = nil
        wantsRide = true
        control.requestBoundary(.start)
        sync()
    }

    /// A start still waiting for its reading is finished by `sync` when it lands.
    private func finishRide() {
        offersFinish = false
        if control.recording?.trip == id { control.requestBoundary(.finish) }
    }

    private func claim(_ ride: UUID) {
        control.tagActiveRide(trip: id)
        if control.recording?.trip == id, !rides.contains(ride) {
            // A first ride that lands after arrival keeps the arrival time as the trip's end.
            if rides.isEmpty { control.saveTrip(record) }
            rides.append(ride)
            if leg.skates, state == .active { claimed?(ride, option.id, legs[..<index].filter(\.skates).count) }
        }
        notice = nil
    }

    /// What `sync` reads from the board session, together, so `TripSession` can observe it with no view.
    struct SessionState: Equatable {
        let ride: UUID?
        let awaiting: Bool
        let connected: Bool
    }
    var sessionState: SessionState {
        SessionState(ride: control.recording?.id, awaiting: control.awaitingMileage, connected: control.connected)
    }

    /// Call when the session's ride or connection changes. `TripSession` does, from the model, so it runs with the
    /// phone locked and the scene disconnected.
    func sync() {
        if offersFinish, !recording { offersFinish = false }
        if let hold = held, control.recording == nil, !control.awaitingMileage {
            held = nil
            guard leg.skates, state == .active else { return }
            if clock() <= hold.until, control.link == hold.link { startRide() } else { offersSkate = true }
            return
        }
        if wantsRide {
            if let ride = control.recording {
                wantsRide = false
                if ride.trip == nil { claim(ride.id) }
                // It began after the rider moved on: onto the train, or a tapped arrival, finishes it. After an
                // automatic arrival or an end it keeps recording, with End ride offered.
                if state == .active ? !leg.skates : (state == .arrived && arrivedByTap) {
                    finishRide()
                } else if state != .active {
                    offersFinish = recording
                }
            } else if !control.awaitingMileage {
                wantsRide = false
                notice = control.connected ? Self.didNotStart : Self.notConnected
                offersSkate = leg.skates && state == .active
            }
        } else if notice == Self.notConnected, control.connected, leg.skates, state == .active, control.recording == nil {
            // The board came back during a skate leg. Offer the ride rather than start one unasked.
            notice = nil
            offersSkate = true
        }
    }

    // MARK: Times

    /// The rider's estimated time on the platform of ride leg `target`. On a train or bus, from its latest arrival at
    /// the stop to get off, so a delay on board moves the next connection's times too (S23).
    func reaching(_ target: Int, now: Date) -> Date {
        var start = now
        var minutes = 0.0
        if leg.kind == .ride {
            start = max(now, rideArrival(now: now))
        } else {
            minutes = TripTiming.minutesLeft(on: leg, fix: fix, started: legStarted, now: now)
        }
        if target > index + 1 { minutes += legs[(index + 1)..<target].reduce(0) { $0 + $1.planned } }
        // On the platform means after any change inside the station.
        if target > index, legs.indices.contains(target) { minutes += legs[target].transfer }
        return start.addingTimeInterval(minutes * 60)
    }

    func board(for target: Int, now: Date) -> TripTiming.Board? {
        guard target > index, legs.indices.contains(target), let ride = legs[target].ride else { return nil }
        return TripTiming.board(for: ride, live: live, reaching: reaching(target, now: now), now: now)
    }

    /// The next ride leg still ahead, if the rider is heading for one.
    var nextRide: Int? { legs.indices.first { $0 > index && legs[$0].kind == .ride } }

    /// When the ride the rider is on reaches the stop to get off: live while a feed says so, then the last live time
    /// seen, else the timetable's.
    func rideArrival(now: Date) -> Date { liveArrival ?? scheduledArrival }

    /// The current ride's scheduled arrival: the scheduled run boarded, the timetable's time for the run boarded, the
    /// plan's run while it could still be caught on the platform, or the plan's averages. A run that left before the
    /// rider reached the platform, missed or before a Resume, never counts.
    var scheduledArrival: Date {
        if let run = boardedRun, run.source == .scheduled { return run.arrives }
        if boardedRun != nil, let arrives = leg.ride?.scheduledArrives { return arrives }
        if let planned = catchablePlan { return planned.arrives }
        return legStarted.addingTimeInterval(((leg.ride?.scheduledWait ?? 0) + (leg.ride?.scheduled ?? leg.minutes)) * 60)
    }

    /// The current ride's run as shown: the run boarded, with its own timetable times or as an aged estimate once its
    /// live data is too old, else the plan's run while it can be caught on the platform, or its
    /// average wait. Nil once the ride's run was ruled out with none to replace it: then no surface shows a time or
    /// says Board.
    func shownArrival(now: Date) -> RideDeparture? {
        guard let ride = leg.ride, !ride.unserved else { return nil }
        if let run = boardedRun { return run.source == .scheduled ? run : shown(run, leg: index, now: now) }
        if let planned = catchablePlan { return planned }
        // No run known at all, as without a timetable: the plan's average wait on the platform.
        return RideDeparture(departs: legStarted.addingTimeInterval(ride.scheduledWait * 60), arrives: scheduledArrival, source: .scheduled,
                             route: ride.route, toward: ride.toward, run: nil, calls: ride.calls, fetched: nil)
    }

    /// The current ride's planned run, while a rider on the platform can still catch it.
    private var catchablePlan: RideDeparture? {
        Self.planned(leg.ride).flatMap { $0.departs >= platform + LiveTransit.margin ? $0 : nil }
    }

    /// `run`, a run of ride leg `number`, as it may be shown now: itself while live data is current. Once it is too old
    /// to call live, the timetable's own times for that run where the trip knows them, labeled scheduled; otherwise
    /// itself, which every surface shows as an estimate with its age, never as scheduled.
    func shown(_ run: RideDeparture, leg number: Int, now: Date) -> RideDeparture {
        guard TripTiming.age(run, now: now) != nil, let key = run.run, let ride = legs[number].ride else { return run }
        if let timetable = timetableRun(of: run, ride: ride) { return timetable }
        guard let mine = ride.run, mine.match == key.match, mine.day == key.day,
              let departs = ride.scheduledDeparts, let arrives = ride.scheduledArrives else { return run }
        return RideDeparture(departs: departs, arrives: arrives, source: .scheduled, route: run.route, toward: run.toward, run: key,
                             calls: [], fetched: nil)
    }

    /// The timetable's own run behind a live one, by its key on its day. Nil for an added run, and without a timetable.
    private func timetableRun(of run: RideDeparture, ride: TransitRide) -> RideDeparture? {
        guard run.source != .scheduled, let key = run.run, let schedule = live.schedule else { return nil }
        return schedule.runs(for: ride, after: run.departs.addingTimeInterval(-Self.timetableSlack), limit: 12)
            .first { $0.run?.match == key.match && $0.run?.day == key.day }
    }
    /// How much earlier than its live departure a run's timetable departure is looked for.
    private static let timetableSlack: TimeInterval = 30 * 60

    /// When the rider should reach the door: the rest of this leg, then each ride at its aimed or next run.
    func doorArrival(now: Date) -> Date {
        var time = leg.kind == .ride ? max(now, rideArrival(now: now))
            : now.addingTimeInterval(TripTiming.minutesLeft(on: leg, fix: fix, started: legStarted, now: now) * 60)
        for next in legs.indices where next > index {
            let leg = legs[next]
            guard let ride = leg.ride else { time += leg.planned * 60; continue }
            time += leg.transfer * 60
            if let aim, aim.leg == next, let run = aimedRun, run.departs >= time {
                time = run.arrives
            } else if let run = live.runs(for: ride, after: time, now: now, limit: 1).first {
                time = run.arrives
            } else {
                time += (ride.scheduledWait + ride.scheduled) * 60
            }
        }
        return time
    }

    /// Fetches live times for the ride the rider is on and the rides still ahead, then moves what the guide aims for
    /// and the arrival on board to match (S23). Returns whether any came back current.
    @discardableResult
    func refresh() async -> Bool {
        guard refreshes else { return false }
        let now = clock()
        var watched = legs[(index + 1)...].compactMap(\.ride)
        if let ride = leg.ride {
            watched.insert(ride, at: 0)
            // A bus that has left the boarding stop is listed by Bus Time at the stops still ahead of it.
            if ride.bus, boarded?.trip != nil { watched.append(Self.exitWatch(ride)) }
        }
        guard !watched.isEmpty else { return false }
        let next = await source.update(live, for: watched, at: now)
        guard state == .active else { return false }
        // A failed fetch keeps the earlier feed, which may still look current, so only a newer one counts.
        // Bus visits are cleared on every update, so any that are there just arrived.
        let fresh = watched.contains { ride in
            if ride.bus { return next.buses[ride.from.id] != nil }
            guard let name = LiveTransit.feed(ride.route), next.isCurrent(name, at: now) else { return false }
            guard let updated = next.feeds[name]?.updated else { return false }
            return live.feeds[name].map { updated > $0.updated } ?? true
        }
        let held = live.held
        live = next
        // What the feeds rule out holds past them going stale, until a newer feed replaces it. The
        // guide's, whatever the source hands back.
        live.held = held
        live.held = exclusions(at: now)
        failures = fresh ? 0 : failures + 1
        retime(now: now)
        return fresh
    }

    /// A ride from the stop to get off, so the relay lists the buses due there.
    private static func exitWatch(_ ride: TransitRide) -> TransitRide {
        TransitRide(route: ride.route, toward: ride.toward, from: ride.to, to: ride.to, path: [], scheduledWait: 0, scheduled: 0, wait: 0, minutes: 0)
    }

    /// New live data: the aimed run follows its train or bus, a scheduled aim becomes live when its run turns up in a
    /// feed, and the ride on board takes its latest arrival.
    func retime(now: Date) {
        if let aim, let ride = legs[aim.leg].ride {
            let runs = live.runs(for: ride, after: now.addingTimeInterval(-LiveTransit.margin), now: now, limit: 8)
            if let run = runs.first(where: { same($0, as: aim, run: aimedRun) }) { setAim(run, leg: aim.leg, now: now) }
        }
        if let ride = leg.ride {
            // Still on the platform: the run boarded follows its train, or the first one due is taken when none was aimed.
            let runs = live.runs(for: ride, after: now.addingTimeInterval(-LiveTransit.margin), now: now, limit: 8)
            if let boarded, let run = runs.first(where: { same($0, as: boarded, run: boardedRun) }) {
                self.boarded = Aim(leg: index, departs: run.departs, trip: trip(of: run, leg: index, now: now) ?? boarded.trip, source: run.source)
                if run.source != .scheduled || boardedRun?.source != .live { boardedRun = run }
            } else if let waiting = boardedRun, let boarded,
                      (waiting.source == .scheduled || now < waiting.departs)
                        && (waiting.run.map({ live.cancels($0, now: now) }) == true || skipsBoarding(waiting, aim: boarded, now: now))
                        || now < waiting.departs - Self.leavesEarly && ruledOut(waiting, aim: boarded, now: now) {
                // The feed cancelled the run awaited, or its train no longer stops here well before its time: the next
                // one listed from here, or none, live or scheduled. A live train cancelled once it left, or gone from the list nearer its time, may carry the rider.
                rebase(from: max(now, platform), forgetting: true)
            } else if boarded == nil, let run = live.runs(for: ride, after: waitingFrom(now), now: now, limit: 1).first {
                // From the platform, as the countdown counted it: never a run that left before the rider got there.
                take(run, ready: platform, now: now)
            }
        }
        trackArrival(now: now)
        aimForNextRide()
        checkAim(now: now, feeds: true)
    }

    /// Whether `run` is the train or bus `aim` stands for: the same timetable run, the same live trip, or failing both,
    /// a departure within a minute.
    private func same(_ run: RideDeparture, as aim: Aim, run mine: RideDeparture?) -> Bool {
        if let key = run.run, let mine = mine?.run { return key.match == mine.match && key.day == mine.day }
        if let mine = aim.trip, let other = trip(of: run, leg: aim.leg, now: clock()) { return mine == other }
        return abs(run.departs.timeIntervalSince(aim.departs)) < 60
    }

    /// The live trip id behind a run, from the feed's own train or bus. Nil for scheduled runs and unnamed trips.
    private func trip(of run: RideDeparture, leg: Int, now: Date) -> String? {
        guard run.source != .scheduled, let ride = legs[leg].ride else { return nil }
        if ride.bus {
            return live.visits(ride.from.id, at: now)?.first { $0.line == run.route && abs($0.departs.timeIntervalSince(run.departs)) < 1 }?.trip
        }
        return live.trains(for: ride, after: run.departs - LiveTransit.margin - 1, now: now, limit: 8)
            .first { abs($0.departs.timeIntervalSince(run.departs)) < 1 }?.trip
    }

    private func setAim(_ run: RideDeparture?, leg: Int, now: Date) {
        guard let run else { aim = nil; aimedRun = nil; return }
        let trip = trip(of: run, leg: leg, now: now) ?? (aim?.leg == leg && run.source != .scheduled ? aim?.trip : nil)
        aim = Aim(leg: leg, departs: run.departs, trip: trip, source: run.source)
        aimedRun = run
        // Another bus or train of the line can end somewhere else: the leg names the one aimed at.
        if let position = step(of: leg), case .ride(var ride) = option.itinerary.steps[position], ride.toward != run.toward {
            ride.toward = run.toward
            write(ride, at: position)
        }
        if heard[leg] == nil { heard[leg] = Heard(leg: leg, expected: run.departs, said: run.departs) }
    }

    /// The next stop of the train on board by its own current live calls: the leg's stops in order, each passed by its
    /// live time or the one still ahead. Nil when the feed doesn't place the train, such as a feed with only the exit, or
    /// for a bus. A fresh time at the exit alone says nothing of the stops between.
    func liveNextStop(now: Date) -> StopCall? {
        guard let ride = leg.ride, !ride.bus, let trip = boarded?.trip else { return nil }
        for call in ride.calls.dropFirst() {
            guard let current = live.call(trip: trip, at: call.stop, now: now) else { return nil }
            if current.arrives > now { return call }
        }
        return nil
    }

    /// The boarded run's latest arrival at the stop to get off, from its live trip.
    private func trackArrival(now: Date) {
        guard let ride = leg.ride, let trip = boarded?.trip else { return }
        let arrives: Date?
        if ride.bus {
            arrives = live.visits(ride.to.id, at: now)?.first { $0.trip == trip }?.departs
        } else {
            arrives = live.call(trip: trip, at: ride.to.id, now: now)?.arrives
        }
        guard let arrives else { return }
        liveArrival = arrives
        // As old as the list or feed it came from, never stamped with the moment it was looked up.
        let fetched = ride.bus ? live.busesFetched(at: ride.to.id) : LiveTransit.feed(ride.route).flatMap { live.feeds[$0]?.updated }
        if let run = boardedRun ?? aimedRun {
            boardedRun = RideDeparture(departs: run.departs, arrives: arrives, source: .live, route: run.route, toward: run.toward,
                                       run: run.run, calls: run.calls, fetched: fetched ?? now)
        }
    }

    // MARK: Missed connection

    /// Remembers the first catchable departure of the next ride, live or scheduled.
    private func aimForNextRide() {
        guard let next = nextRide else { setAim(nil, leg: index, now: clock()); return }
        guard aim?.leg != next, let ride = legs[next].ride else { return }
        let now = clock()
        setAim(live.runs(for: ride, after: reaching(next, now: now), now: now, limit: 1).first, leg: next, now: now)
    }

    /// The live departure the rider was heading for has left before they reached it. Nil while the feed still lists
    /// that train, or another near its time, and when the feed is too old to tell. Nil for a scheduled aim: only live
    /// evidence claims a miss. Nil too unless a recent, accurate fix puts the rider short of the station: at the
    /// station or past it, they may be aboard. Guidance and any recording carry on: this only offers other routes.
    func missed(now: Date) -> TransitRide? {
        guard state == .active, let aim, aim.source != .scheduled, index < aim.leg, now > aim.departs,
              let ride = legs[aim.leg].ride else { return nil }
        if ride.bus {
            guard live.visits(ride.from.id, at: now) != nil else { return nil }
        } else {
            guard let feed = LiveTransit.feed(ride.route), live.isCurrent(feed, at: now) else { return nil }
        }
        // Entrances can be a block from the platform, so "away" is as wide as getting off.
        let away = TripProgress.exitMeters, station = ride.from.spot
        guard let fix, now.timeIntervalSince(fix.time) < 120, fix.accuracy <= TripProgress.worstAccuracy,
              fix.spot.meters(to: station) > away, fix.spot.meters(to: ride.to.spot) > station.meters(to: ride.to.spot) - away else { return nil }
        if let trip = aim.trip, let call = live.call(trip: trip, at: ride.from.id, now: now), call.departs >= now { return nil }
        let late = live.departures(for: ride, after: now.addingTimeInterval(-LiveTransit.margin), now: now)
            .contains { $0.timeIntervalSince(aim.departs) < 180 }
        return late ? nil : ride
    }

    /// Checks for a miss, and on one aims at the next run of the same ride within 30 min, keeping the missed one for
    /// the card. Returns the notice to say, once.
    @discardableResult
    func noteMissed(now: Date) -> LiveNotice? {
        guard let aim, missed(now: now) != nil, let ride = legs[aim.leg].ride else { return nil }
        missedRun = aim
        let next = live.runs(for: ride, after: reaching(aim.leg, now: now), now: now, limit: 1).first
            .flatMap { $0.departs.timeIntervalSince(now) <= Self.nextRunWithin ? $0 : nil }
        nextRun = next
        setAim(next, leg: aim.leg, now: now)
        if let next { heard[aim.leg] = Heard(leg: aim.leg, expected: next.departs, said: next.departs, catchable: true) }
        let time = aim.departs.formatted(date: .omitted, time: .shortened)
        let then = next.map { " · Next \(ride.line) \(TripTiming.line($0, now: now))" } ?? " · Rest of trip in Apple Maps"
        return LiveNotice(text: "The \(time) \(ride.line) has left" + then, good: false)
    }

    /// Where the rest of the trip goes from: the missed ride's stop, to the end of the last leg.
    var recovery: (from: TransitStop, to: Spot)? {
        guard let leg = (missedRun ?? aim)?.leg, let ride = legs[leg].ride, let end = legs.last?.end else { return nil }
        return (ride.from, end)
    }

    // MARK: Announcements (S23)

    /// Something worth saying once: "L running 6 min late · arrive 2:15 AM". `good` picks the haptic.
    struct LiveNotice: Equatable, Sendable {
        let text: String
        let good: Bool
    }

    /// A notice `checkAim` queued: the aim and run let go of, the ones it gave way to (none when no run was left) and
    /// its key in `droppedSaid`. Said only while that is still the leg's aim, or with none, until the run let go of
    /// comes back.
    private struct Dropped {
        let notice: LiveNotice
        let gave: Aim
        let gone: RideDeparture
        let aim: Aim?
        let run: RideDeparture?
        let key: String
    }

    private struct Heard {
        let leg: Int
        /// The time first promised for this leg's run, which lateness is counted from.
        let expected: Date
        /// The time last said.
        var said: Date
        var catchable: Bool?
    }

    /// After new live data: the ride on board or aimed for moved 3 min or more since it was last said, or the
    /// connection became catchable or not. Nil for jitter and for what was already said. The first look at a leg only
    /// sets what later changes are measured from.
    func takeNotice(now: Date) -> LiveNotice? {
        if let dropped {
            self.dropped = nil
            if stillAimed(dropped) { return dropped.notice }
            // Overtaken before it was said: a fix or feed moved the aim again. It may be said if it happens again.
            droppedSaid.remove(dropped.key)
        }
        if leg.kind == .ride, let ride = leg.ride, var heard = heard[index], liveArrival != nil {
            let arrives = rideArrival(now: now)
            if abs(arrives.timeIntervalSince(heard.said)) >= Self.noticeAfter {
                heard.said = arrives
                self.heard[index] = heard
                let text = "\(ride.line) \(Self.lateness(arrives.timeIntervalSince(heard.expected))) · arrive \(arrives.formatted(date: .omitted, time: .shortened))"
                return LiveNotice(text: text, good: arrives < heard.expected)
            }
        }
        guard let aim, let ride = legs[aim.leg].ride, var heard = heard[aim.leg] else { return nil }
        let slack = aim.departs.timeIntervalSince(reaching(aim.leg, now: now).addingTimeInterval(LiveTransit.margin))
        var catchable = heard.catchable
        if slack >= Self.catchSlack { catchable = true } else if slack <= -Self.catchSlack { catchable = false }
        let moved = aim.source != .scheduled && abs(aim.departs.timeIntervalSince(heard.said)) >= Self.noticeAfter
        let flipped = heard.catchable != nil && catchable != heard.catchable
        heard.catchable = catchable
        guard moved || flipped else { self.heard[aim.leg] = heard; return nil }
        heard.said = aim.departs
        self.heard[aim.leg] = heard
        let time = aim.departs.formatted(date: .omitted, time: .shortened)
        if flipped, catchable == false {
            let later = live.runs(for: ride, after: reaching(aim.leg, now: now), now: now, limit: 1).first
            return LiveNotice(text: "Can’t make the \(time) \(ride.line)" + (later.map { " · next \(TripTiming.line($0, now: now))" } ?? ""),
                              good: false)
        }
        if flipped { return LiveNotice(text: "The \(time) \(ride.line) can be caught again", good: true) }
        return LiveNotice(text: "\(ride.line) \(Self.lateness(aim.departs.timeIntervalSince(heard.expected))) · leaves \(time)",
                          good: aim.departs < heard.expected)
    }

    /// "running 6 min late", "running 4 min early" or "back on time".
    static func lateness(_ seconds: TimeInterval) -> String {
        let minutes = Int((abs(seconds) / 60).rounded())
        guard minutes > 0 else { return "back on time" }
        return seconds > 0 ? "running \(minutes) min late" : "running \(minutes) min early"
    }

    // MARK: Timetable

    /// The timetable for re-timing, after a resume: each ride's saved run is found again in `schedule`, by its key on
    /// the same day when the generation changed, otherwise by its line and stop pair at the saved time (§3.7.3 item 6).
    func adopt(_ schedule: any ScheduleSource) {
        live.schedule = schedule
        let steps: [TransitStep] = option.itinerary.steps.map { step in
            guard case .ride(var ride) = step, let departs = ride.scheduledDeparts else { return step }
            let runs = schedule.runs(for: ride, after: departs.addingTimeInterval(-15 * 60), limit: 12)
            let found = ride.run.flatMap { key in runs.first { $0.run?.match == key.match && $0.run?.day == key.day } }
                ?? runs.filter { $0.departs >= departs.addingTimeInterval(-60) }.min { $0.departs < $1.departs }
            guard let found, found.departs.timeIntervalSince(departs) < 30 * 60 else { return step }
            ride.run = found.run
            // The nearest run may be another bus or train, with its own sign.
            ride.toward = found.toward
            ride.calls = found.calls.isEmpty ? ride.calls : found.calls
            ride.scheduledDeparts = found.departs
            ride.scheduledArrives = found.arrives
            return .ride(ride)
        }
        // Only a resumed trip adopts a timetable, and its option holds the saved steps as they were planned.
        option = TripOption(id: option.id, kind: option.kind, draft: Itinerary(steps: steps, extraFares: option.itinerary.extraFares))
        legs = TripLeg.build(option, destination: destination)
        if leg.kind == .ride, boardedRun == nil || boardedRun?.source == .scheduled {
            // The run the resume file kept, unless it left before a Resume timed the leg again: then the timetable's
            // next run from the platform, never that one. The file keeps only a run the rider could
            // board, so a live run boarded late keeps its earlier timetable time here.
            if let kept = Self.planned(leg.ride), kept.departs >= legStarted { follow(kept) } else { rebase(from: waitingFrom(clock()), forgetting: false) }
        }
        if let aim, aim.source == .scheduled { self.aim = nil; aimedRun = nil }
        aimForNextRide()
    }

    /// The runs ahead a feed ruled out, held and for the resume file: from the current ride's platform, else from now.
    func exclusions(at now: Date) -> [LiveTransit.Exclusion] {
        live.exclusions(for: legs[index...].compactMap(\.ride), after: leg.kind == .ride ? min(platform, now) : now, now: now)
    }

    /// A ride's own planned run, as the timetable gave it.
    static func planned(_ ride: TransitRide?) -> RideDeparture? {
        guard let ride, let departs = ride.scheduledDeparts, let arrives = ride.scheduledArrives else { return nil }
        return RideDeparture(departs: departs, arrives: arrives, source: .scheduled, route: ride.route, toward: ride.toward,
                             run: ride.run, calls: ride.calls, fetched: nil)
    }

    // MARK: The run boarded

    /// When the rider is on the current ride's platform: as the countdown counted it when the leg began, with any walk
    /// still left and the change inside the station, else from the leg's start.
    private var platform: Date { reachedPlatform ?? legStarted.addingTimeInterval(leg.transfer * 60) }
    /// Where a search for the current ride's run starts. A ride with no run left has no rider aboard anything, so it
    /// never looks back past now, where a run its exclusions no longer cover may have already gone.
    private func waitingFrom(_ now: Date) -> Date { leg.ride?.unserved == true ? max(now, platform) : platform }
    /// The platform time `advance` counted for the leg it moved to. Nil for a leg started any other way.
    @ObservationIgnored private(set) var reachedPlatform: Date?

    /// The current ride takes the first run the countdown would show for a rider on the platform at `platform`. With
    /// none, `forgetting` makes the leg forget the run it had, so it can't come back as a time or a Board, from a refresh
    /// or the resume file: for a rider reaching the platform or waiting there, where the
    /// countdown's rule is evidence. Resume and a relaunch may find the rider on board, so they keep the ride. The
    /// countdown already offers the plan's run while it can be caught and no current feed rules it out, so missing data
    /// keeps it.
    private func rebase(from platform: Date, forgetting: Bool) {
        guard let ride = leg.ride else { return }
        let run = TripTiming.board(for: ride, live: live, reaching: platform, now: clock()).departures.first
        if let run { take(run, ready: platform, now: clock()) } else { follow(nil, forgetting: forgetting) }
    }

    /// The run the rider is on or waiting for, as already written into the trip's option. `forgetting`, with no run:
    /// the leg drops the old run's times, key, calls and sign too.
    private func follow(_ run: RideDeparture?, forgetting: Bool = false) {
        // Another train: the last one's live arrival no longer times anything.
        if run?.run != boardedRun?.run || run?.departs != boardedRun?.departs { liveArrival = nil }
        boardedRun = run
        boarded = run.map { Aim(leg: index, departs: $0.departs, trip: trip(of: $0, leg: index, now: clock()), source: $0.source) }
        guard forgetting, run == nil, let position = step(of: index), case .ride(var ride) = option.itinerary.steps[position],
              ride.run != nil || ride.scheduledDeparts != nil || ride.departs != nil else { return }
        forget(&ride)
        write(ride, at: position)
    }

    /// A ride whose run was ruled out: no times, key, calls or sign of one, so its title names the stop to get off.
    /// A ride planned on averages has no run to forget: missing data rules nothing out.
    private func forget(_ ride: inout TransitRide) {
        ride.unserved = true
        ride.run = nil
        ride.departs = nil
        ride.source = .scheduled
        ride.fetched = nil
        ride.scheduledDeparts = nil
        ride.scheduledArrives = nil
        ride.timetableDeparts = nil
        ride.calls = []
        ride.toward = ""
    }

    /// `run`, aimed at as `aim`, as service offers it to a rider on that ride's platform at `platform`: its latest
    /// listing among the runs the countdown shows, else itself while it can still be caught and no current feed rules
    /// it out. Nil once it is cancelled, skips the stop or has passed it, or leaves before the rider can be there with
    /// `LiveTransit.margin` to spare. Missing or stale data rules nothing out.
    private func eligible(_ run: RideDeparture, aim: Aim, from platform: Date, now: Date) -> RideDeparture? {
        guard let ride = legs[aim.leg].ride else { return nil }
        if let listed = live.runs(for: ride, after: platform, now: now, limit: 8).first(where: { same($0, as: aim, run: run) }) { return listed }
        return run.departs >= platform + LiveTransit.margin && !ruledOut(run, aim: aim, now: now) ? run : nil
    }

    /// A current feed explicitly says this run's train passes the boarding station. Unlike a call gone missing, that
    /// holds right up to its time, so it isn't held back by `leavesEarly`.
    private func skipsBoarding(_ run: RideDeparture, aim: Aim, now: Date) -> Bool {
        guard let ride = legs[aim.leg].ride else { return false }
        return live.skipsBoarding(ride, run: run.run, trip: run.run == nil ? aim.trip : nil, now: now)
    }

    /// A current feed says the aimed run won't serve the rider: it cancels its timetable run, or no longer lists its live
    /// train or bus at the stop. A live run with no timetable key or trip can't be told apart, so it never is.
    private func ruledOut(_ run: RideDeparture, aim: Aim, now: Date) -> Bool {
        guard let ride = legs[aim.leg].ride else { return false }
        if let key = run.run { return live.rulesOut(key, for: ride, now: now) }
        guard run.source != .scheduled, let trip = aim.trip else { return false }
        if ride.bus { return live.visits(ride.from.id, at: now).map { !$0.contains { $0.trip == trip } } ?? false }
        guard let feed = LiveTransit.feed(ride.route), live.isCurrent(feed, at: now) else { return false }
        return !live.trains(for: ride, after: now - LiveTransit.margin - 1, now: now, limit: 8).contains { $0.trip == trip }
    }

    /// Before boarding, the aim follows service, so the step's sign, its times, the note and the Watch name one run. A scheduled aim moves on to the countdown's first run once it drops out of
    /// the countdown, and back to an earlier run only once that is in reach by `catchSlack`, so an estimate wobbling at a
    /// light never flips it. A live aim gives way only when a current feed rules it out more than `leavesEarly` before it
    /// is due: one gone nearer its time may have left with the rider, which is `noteMissed`'s, and one running late is
    /// `takeNotice`'s. Feeds change only on a refresh (`feeds`), so a fix checks timing alone. With no run, the leg ahead
    /// names the stop to get off, not the old sign.
    private func checkAim(now: Date, feeds: Bool) {
        guard state == .active, let aim, aim.leg > index, let run = aimedRun, let ride = legs[aim.leg].ride,
              let board = board(for: aim.leg, now: now) else { return }
        let next = board.departures.first
        let ready = reaching(aim.leg, now: now).addingTimeInterval(LiveTransit.margin)
        let excluded = feeds && (now < run.departs - Self.leavesEarly && ruledOut(run, aim: aim, now: now)
                                 || now < run.departs && skipsBoarding(run, aim: aim, now: now))
        var moved = false
        if run.source == .scheduled, !(next.map { same($0, as: aim, run: run) } ?? false) {
            moved = next.map { $0.departs > run.departs || $0.departs >= ready + Self.catchSlack } ?? true
        }
        guard excluded || moved else { return }
        let gone = run.source == .scheduled && run.departs < ready
        let told = heard[aim.leg]?.catchable == true
        setAim(next, leg: aim.leg, now: now)
        // With none, a run found later is measured from its own time, never the one let go of.
        heard[aim.leg] = next.map { Heard(leg: aim.leg, expected: $0.departs, said: $0.departs, catchable: true) }
        if next == nil, let position = step(of: aim.leg), case .ride(var ahead) = option.itinerary.steps[position], !ahead.toward.isEmpty {
            ahead.toward = ""
            write(ahead, at: position)
        }
        // Said once, after the next refresh, as `takeNotice` would have said it, and never twice for one run.
        let key = "\(aim.leg)@\(run.departs.timeIntervalSince1970)"
        guard excluded || (gone && told), droppedSaid.insert(key).inserted else { return }
        let time = run.departs.formatted(date: .omitted, time: .shortened)
        let what = !excluded ? "Can’t make the \(time) \(ride.line)"
            : run.run.map { live.cancels($0, now: now) } == true ? "The \(time) \(ride.line) is cancelled"
            : "The \(time) \(ride.line) is no longer due at \(ride.from.name)"
        dropped = Dropped(notice: LiveNotice(text: what + (next.map { " · next \(TripTiming.line($0, now: now))" } ?? ""), good: false),
                          gave: aim, gone: run, aim: self.aim, run: aimedRun, key: key)
    }

    /// Whether a queued notice still holds: its leg's aim is the run it named next or, when it named none, isn't the run
    /// it let go of.
    private func stillAimed(_ pending: Dropped) -> Bool {
        let current = aim?.leg == pending.gave.leg ? aimedRun : nil
        guard let then = pending.aim, let named = pending.run else {
            return !(current.map { same($0, as: pending.gave, run: pending.gone) } ?? false)
        }
        return current.map { same($0, as: then, run: named) } ?? false
    }

    /// Boards `run` on the current ride leg and writes it into the trip's option, so its calls, times and stop count
    /// are what the guide, the Watch and the Lock Screen show and what the resume file keeps. The wait counts from
    /// `ready`, when the rider reaches the platform.
    private func take(_ run: RideDeparture, ready: Date, now: Date) {
        follow(run)
        guard let position = step(of: index), case .ride(var ride) = option.itinerary.steps[position] else { return }
        let same = run.run.map { key in ride.run.map { $0.match == key.match && $0.day == key.day } ?? false }
            ?? (run.departs == (run.source == .scheduled ? ride.scheduledDeparts : ride.departs))
        ride.take(run, ready: ready)
        // Another run's calls have other times and can skip other stops: none, rather than a guess.
        if run.calls.isEmpty, !same { ride.calls = [] }
        // A live run keeps its timetable times where the timetable has it, for a resume and once its live data ages.
        if run.source != .scheduled, ride.scheduledDeparts == nil, let timetable = timetableRun(of: run, ride: ride) {
            ride.scheduledDeparts = timetable.departs
            ride.scheduledArrives = timetable.arrives
        }
        write(ride, at: position)
    }

    private func write(_ ride: TransitRide, at position: Int) {
        option = option.replacing(step: position, with: .ride(ride))
        legs = TripLeg.build(option, destination: destination)
    }

    /// The itinerary step of ride leg `number`: ride legs and ride steps run in the same order.
    private func step(of number: Int) -> Int? {
        let before = legs[..<number].filter { $0.kind == .ride }.count
        return option.itinerary.steps.indices.filter {
            if case .ride = option.itinerary.steps[$0] { true } else { false }
        }.dropFirst(before).first
    }
}

/// Rides grouped by trip, for Rides. Built from saved data only.
struct TripSummary: Equatable {
    let id: UUID
    let destination: String?
    /// Skate legs, oldest first.
    let rides: [Ride]
    /// Nil while the trip's record has no end, for example after the app closed mid-trip.
    let doorToDoor: TimeInterval?

    var miles: Double { rides.reduce(0) { $0 + $1.miles } }

    static func == (a: TripSummary, b: TripSummary) -> Bool { a.id == b.id && a.rides.map(\.id) == b.rides.map(\.id) && a.doorToDoor == b.doorToDoor }

    /// One summary per trip that has at least one ride.
    static func group(_ rides: [Ride], trips: [TripRecord]?) -> [UUID: TripSummary] {
        let records = Dictionary((trips ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [UUID: TripSummary] = [:]
        for (trip, legs) in Dictionary(grouping: rides.filter { $0.tripID != nil }, by: { $0.tripID! }) {
            let sorted = legs.sorted { $0.start < $1.start }
            let record = records[trip], last = sorted[sorted.count - 1].end
            let start = min(record?.start ?? sorted[0].start, sorted[0].start)
            let end: Date? = record == nil ? last : record?.end.map { max($0, last) }
            result[trip] = TripSummary(id: trip, destination: record?.destination, rides: sorted,
                                       doorToDoor: end.map { max(0, $0.timeIntervalSince(start)) })
        }
        return result
    }

    func text(_ prefs: Preferences) -> String {
        let legs = rides.count == 1 ? "1 skate leg" : "\(rides.count) skate legs"
        let name = destination.map { "Trip to \($0)" } ?? "Trip"
        let text = "\(name): \(legs), \(prefs.number(miles)) \(prefs.unit)"
        return doorToDoor.map { text + ", \(Int(($0 / 60).rounded())) min door to door" } ?? text
    }

    /// "Leg 1 of 2" for a ride in this trip.
    func position(of ride: Ride) -> String? {
        guard rides.count > 1, let index = rides.firstIndex(where: { $0.id == ride.id }) else { return nil }
        return "Leg \(index + 1) of \(rides.count)"
    }
}

#if DEBUG
/// No network: transit options keep straight-line skate legs, and there is no skate-only option.
struct OfflineRoutes: RouteSource {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] { throw PlanFailure.offline }
    func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.offline }
}

struct NoForecast: ForecastSource {
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) { throw PlanFailure.offline }
}

/// Made-up trains on each asked-for line, for screenshots. With the timetable they are its own runs, on time, so they
/// stand in for them as a live feed would (S21). Without it, one every six and a half minutes. Never in a release build.
struct SampleLiveTimes: LiveSource {
    func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        var result = live
        var trains: [String: [LiveTrain]] = [:]
        for ride in rides where !ride.bus {
            guard let feed = LiveTransit.feed(ride.route) else { continue }
            let runs = live.schedule == nil ? [] : live.runs(for: ride, after: now - LiveTransit.margin, now: now, limit: 8)
            for run in runs where run.calls.count >= 2 {
                trains[feed, default: []].append(LiveTrain(route: ride.route, calls: run.calls.map {
                    .init(stop: $0.stop, arrives: $0.arrives, departs: $0.departs)
                }))
            }
            guard runs.isEmpty else { continue }
            for minute in stride(from: 2.0, through: 50, by: 6.5) {
                let leave = now + minute * 60, arrive = leave + ride.scheduled * 60
                trains[feed, default: []].append(LiveTrain(route: ride.route, calls: [
                    .init(stop: ride.from.id, arrives: leave, departs: leave), .init(stop: ride.to.id, arrives: arrive, departs: arrive)
                ]))
            }
        }
        for (name, list) in trains { result.set(SubwayFeed(updated: now, trains: list), for: name) }
        return result
    }
}
#endif
