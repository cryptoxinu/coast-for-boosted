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

    var title: String {
        switch kind {
        case .ride:
            guard let ride else { return "" }
            return ride.swapped ? "\(ride.line) to \(ride.to.name)" : "\(ride.line) toward \(ride.toward)"
        case .skate: return "Skate to \(endName)"
        case .walk: return "Walk to \(endName)"
        }
    }

    /// Minutes this leg takes once the rider starts it: a change, the wait and the ride, or street and stairs.
    var planned: Double { transfer + (ride?.wait ?? 0) + minutes + stairs }

    static func build(_ option: TripOption, destination: String) -> [TripLeg] {
        var legs: [TripLeg] = [], change: (name: String, minutes: Double)?
        let steps = option.itinerary.steps
        for (position, step) in steps.enumerated() {
            switch step {
            case .ride(let ride):
                legs.append(TripLeg(id: legs.count, kind: .ride, end: ride.to.spot, endName: ride.to.name, miles: 0,
                                    minutes: ride.minutes, ride: ride, change: change?.name, transfer: change?.minutes ?? 0))
                change = nil
            case .move(let move):
                if move.inStation { change = (move.toward, move.minutes + move.station); continue }
                let last = position == steps.count - 1
                legs.append(TripLeg(id: legs.count, kind: move.walking ? .walk : .skate, end: move.to,
                                    endName: last || move.toward.isEmpty ? destination : move.toward, miles: move.miles,
                                    minutes: move.minutes, stairs: move.station, ride: nil, change: nil,
                                    straight: move.from.miles(to: move.to)))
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
        /// Live departures the rider can catch, soonest first. Empty with schedule times.
        let departures: [Date]
        /// With nothing live, the timetable run's departure while the rider can still catch it. No frequency is
        /// made up from one wait (delta audit R1).
        var timetable: Date? = nil

        var live: Bool { !departures.isEmpty }
    }

    static func board(for ride: TransitRide, live: LiveTransit, reaching arrival: Date, now: Date) -> Board {
        let departures = live.departures(for: ride, after: arrival, now: now)
        let timetable = ride.scheduledDeparts.flatMap { $0 >= arrival + LiveTransit.margin ? $0 : nil }
        return Board(departures: departures, timetable: departures.isEmpty ? timetable : nil)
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

    /// The first catchable departure and when to leave for it, for the plan before the trip starts.
    static func plan(_ option: TripOption, live: LiveTransit, now: Date) -> (ride: TransitRide, board: Board, leaveBy: Date?)? {
        guard let (ride, before) = firstRide(option) else { return nil }
        let board = board(for: ride, live: live, reaching: now.addingTimeInterval(before * 60), now: now)
        // Every listed departure can be caught by leaving now. Leaving later still catches the first one.
        return (ride, board, board.departures.first.map { leaveBy($0, minutesToPlatform: before) })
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
    /// "Track trips as Watch workouts", for a trip with this board. Demo never opens a real Watch workout.
    var tracksTripWorkouts: Bool { !demo && prefs.watchLayout.tracksTrips }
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
    /// The live departure the rider set off for, kept until they reach that ride. `missed` compares the feed with it.
    struct Aim: Equatable, Sendable { let leg: Int; let departs: Date; var trip: String? }
    private(set) var aim: Aim?
    /// The live train aimed for when the rider reached its station, and its last known arrival at the stop to get
    /// off. Kept when the feed goes stale underground, so a delay seen once still extends the trip (S22).
    @ObservationIgnored private var boarded: Aim?
    @ObservationIgnored private var liveArrival: Date?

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
    /// Whether a train or bus is still ahead. Live times stop refreshing once the rider boards the last one.
    var ridesAhead: Bool { nextRide != nil }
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
    /// began, so a ride's times stay where they were; older files have none and the leg starts now.
    func resume(at index: Int, started: Date, legStarted: Date? = nil) {
        guard legs.indices.contains(index) else { return }
        self.index = index
        self.started = started
        if let legStarted { self.legStarted = legStarted }
        resuming = true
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
    /// last arrival: they belong to before the end, and an overdue ride would end again on its own stale arrival. A relaunch checks the saved leg start before this, so its first deadline is the original.
    func reopen() {
        guard state == .ended else { return }
        state = .active
        finishedAt = nil
        resuming = true
        legStarted = clock()
        boarded = nil
        liveArrival = nil
        aim = nil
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
        if let ride = leg.ride {
            let scheduled = legStarted.addingTimeInterval((ride.scheduledWait + ride.scheduled) * 60)
            if let trip = boarded?.trip, let call = live.call(trip: trip, at: ride.to.id, now: now) { liveArrival = call.arrives }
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
        aim = nil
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
        if state == .active { self.fix = fix }
    }

    func ingest(_ fix: TripFix) {
        guard state == .active else { return }
        self.fix = fix
        switch TripProgress.check(legs, at: index, fix: fix, now: clock()) {
        case .stay: break
        case .advance: advance(.radius)
        }
    }

    private func advance(_ cause: Cause) {
        guard state == .active else { return }
        guard !isLast else { arrive(finishing: cause == .tap); return }
        let finishing = cause != .radius || foreground
        let leaving = leg
        index += 1
        legStarted = clock()
        if leg.kind == .ride {
            boarded = aim?.leg == index ? aim : nil
            liveArrival = nil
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

    /// The rider's estimated time on the platform of ride leg `target`.
    func reaching(_ target: Int, now: Date) -> Date {
        var minutes = TripTiming.minutesLeft(on: leg, fix: fix, started: legStarted, now: now)
        if target > index + 1 { minutes += legs[(index + 1)..<target].reduce(0) { $0 + $1.planned } }
        // On the platform means after any change inside the station.
        if target > index, legs.indices.contains(target) { minutes += legs[target].transfer }
        return now.addingTimeInterval(minutes * 60)
    }

    func board(for target: Int, now: Date) -> TripTiming.Board? {
        guard target > index, legs.indices.contains(target), let ride = legs[target].ride else { return nil }
        return TripTiming.board(for: ride, live: live, reaching: reaching(target, now: now), now: now)
    }

    /// The next ride leg still ahead, if the rider is heading for one.
    var nextRide: Int? { legs.indices.first { $0 > index && legs[$0].kind == .ride } }

    /// Fetches live times for the rides still ahead. Returns whether any came back current.
    @discardableResult
    func refresh() async -> Bool {
        guard state == .active, hasLiveSource else { return false }
        let now = clock()
        let ahead = legs[(index + 1)...].compactMap(\.ride)
        guard !ahead.isEmpty else { return false }
        let next = await source.update(live, for: ahead, at: now)
        guard state == .active else { return false }
        // A failed fetch keeps the earlier feed, which may still look current, so only a newer one counts.
        // Bus visits are cleared on every update, so any that are there just arrived.
        let fresh = ahead.contains { ride in
            if ride.bus { return next.buses[ride.from.id] != nil }
            guard let name = LiveTransit.feed(ride.route), next.isCurrent(name, at: now) else { return false }
            guard let updated = next.feeds[name]?.updated else { return false }
            return live.feeds[name].map { updated > $0.updated } ?? true
        }
        live = next
        failures = fresh ? 0 : failures + 1
        aimForNextRide()
        return fresh
    }

    // MARK: Missed connection

    /// Remembers the first catchable live departure of the next ride. Schedule times give no aim.
    private func aimForNextRide() {
        guard let next = nextRide else { aim = nil; return }
        guard aim?.leg != next, let ride = legs[next].ride else { return }
        let now = clock()
        aim = live.trains(for: ride, after: reaching(next, now: now), now: now).first.map { Aim(leg: next, departs: $0.departs, trip: $0.trip) }
    }

    /// The ride whose departure the rider was heading for has left before they reached it. Nil while the feed
    /// still lists that train, or another near its time, and when the feed is too old to tell. Nil too unless a
    /// recent, accurate fix puts the rider short of the station: at the station or past it, they may be aboard.
    /// Guidance and any recording carry on: this only offers other routes.
    func missed(now: Date) -> TransitRide? {
        guard state == .active, let aim, index < aim.leg, now > aim.departs, let ride = legs[aim.leg].ride else { return nil }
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

    /// Where the rest of the trip goes from: the missed ride's stop, to the end of the last leg.
    var recovery: (from: TransitStop, to: Spot)? {
        guard let aim, let ride = legs[aim.leg].ride, let end = legs.last?.end else { return nil }
        return (ride.from, end)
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

/// Made-up trains every six minutes on each asked-for line, for screenshots. Never in a release build.
struct SampleLiveTimes: LiveSource {
    func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        var result = live
        var trains: [String: [LiveTrain]] = [:]
        for ride in rides where !ride.bus {
            guard let feed = LiveTransit.feed(ride.route) else { continue }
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
