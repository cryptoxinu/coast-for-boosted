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
                                    minutes: move.minutes, stairs: move.station, ride: nil, change: nil))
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

    init(spot: Spot, accuracy: Double, time: Date) {
        self.spot = spot
        self.accuracy = accuracy
        self.time = time
    }

    init(_ point: CLLocation) {
        spot = Spot(lat: point.coordinate.latitude, lon: point.coordinate.longitude)
        accuracy = point.horizontalAccuracy
        time = point.timestamp
    }
}

/// When a fix moves the trip to its next step. Distances are project choices, listed in TripGuidance.md.
enum TripProgress {
    /// Close enough to a station entrance or the destination. Station coordinates are the platform's middle.
    static let arriveMeters = 80.0
    /// Out of the train near the stop to get off at. Wider, because exits can be a block away.
    static let exitMeters = 250.0
    /// Fixes worse than this say nothing about which corner the rider is on.
    static let worstAccuracy = 100.0
    /// Fixes older than this are ignored. A queued fix can arrive late after the app was suspended.
    static let oldest = 30.0

    enum Result: Equatable {
        case stay
        /// `certain` is false when the move is a guess, such as surfacing near the stop to get off at.
        case advance(certain: Bool)
        case arrived
    }

    static func check(_ legs: [TripLeg], at index: Int, fix: TripFix, now: Date) -> Result {
        guard legs.indices.contains(index), (0...worstAccuracy).contains(fix.accuracy),
              abs(now.timeIntervalSince(fix.time)) <= oldest else { return .stay }
        let leg = legs[index]
        let slack = min(fix.accuracy, 40)
        switch leg.kind {
        case .skate, .walk:
            guard fix.spot.meters(to: leg.end) <= arriveMeters + slack else { return .stay }
            return index == legs.count - 1 ? .arrived : .advance(certain: true)
        case .ride:
            guard let ride = leg.ride, fix.spot.meters(to: ride.to.spot) <= exitMeters + slack,
                  fix.spot.meters(to: ride.from.spot) > exitMeters + slack else { return .stay }
            return .advance(certain: false)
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
        /// The schedule's average gap, in minutes, shown when nothing is live.
        let every: Int

        var live: Bool { !departures.isEmpty }
    }

    /// "About every N min", the same everywhere a scheduled frequency is shown.
    static func every(_ ride: TransitRide) -> Int { ride.headway }

    static func board(for ride: TransitRide, live: LiveTransit, reaching arrival: Date, now: Date) -> Board {
        Board(departures: live.departures(for: ride, after: arrival, now: now), every: every(ride))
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
    func requestBoundary(_ purpose: MileageBoundary)
    func tagActiveRide(trip: UUID)
    func saveTrip(_ record: TripRecord)
}

extension BoardSession: TripRideControl {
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
    let started: Date
    private(set) var option: TripOption
    private(set) var legs: [TripLeg]
    private(set) var index = 0
    private(set) var legStarted: Date
    private(set) var state = State.active
    private(set) var live: LiveTransit
    private(set) var fix: TripFix?
    /// Shown under the current step, such as a board that isn't connected.
    private(set) var notice: String?
    /// The rider seems to be off the train. One tap starts the ride, because the guess can be wrong.
    private(set) var offersSkate = false
    /// The option the trip started with, then the other ways the planner found, in its order.
    private let choices: [TripOption]
    /// The rider reached the destination, frozen once so the door-to-door time stops growing.
    private(set) var finishedAt: Date?
    /// Rides recorded for this trip, oldest first.
    private(set) var rides: [UUID] = []
    /// Failed live refreshes in a row, for backoff.
    private(set) var failures = 0

    @ObservationIgnored private let control: any TripRideControl
    @ObservationIgnored private let source: any LiveSource
    @ObservationIgnored private let clock: () -> Date
    /// A start this guide asked for and hasn't seen yet. Observed, so End waits for it.
    private(set) var wantsRide = false
    /// A start for the next skate leg, held until this trip's previous ride has finished.
    @ObservationIgnored private var startAfterFinish = false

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
        started = clock()
        legStarted = started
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
        if let ride = control.recording {
            // Already riding: this ride is the first leg.
            if ride.trip == nil, leg.skates { claim(ride.id) }
            return
        }
        if leg.skates { startRide() } else if legs.contains(where: \.skates), !control.connected { notice = Self.notConnected }
    }

    /// Next step by hand, for when location is off or underground.
    func next() { advance(certain: true) }

    /// The one-tap start, offered when the rider seems to be off the train. Only a skate leg records.
    func startSkating() {
        guard leg.skates else { offersSkate = false; return }
        startRide()
    }

    /// The rider is there. Finishes the trip's ride.
    func arrive() {
        guard state == .active else { return }
        finishRide()
        state = .arrived
        finishedAt = clock()
        offersSkate = false
        close()
    }

    /// Stops guidance. A recording ride keeps going; the rider ends it like any ride.
    func end() {
        guard state == .active else { return }
        state = .ended
        finishedAt = clock()
        offersSkate = false
        startAfterFinish = false
        close()
    }

    /// Takes another option before boarding. A recording ride carries on on a skate leg. The old leg's offer,
    /// notice and held start go: they belonged to that leg. A start still in flight stays wanted, so `sync`
    /// tags it when it lands and ends it at once if the new first leg doesn't skate.
    func choose(_ other: TripOption) {
        guard canSwitch, other.id != option.id, choices.contains(where: { $0.id == other.id }) else { return }
        option = other
        legs = TripLeg.build(other, destination: destination)
        index = 0
        legStarted = clock()
        offersSkate = false
        notice = nil
        startAfterFinish = false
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

    func ingest(_ fix: TripFix) {
        guard state == .active else { return }
        self.fix = fix
        switch TripProgress.check(legs, at: index, fix: fix, now: clock()) {
        case .stay: break
        case .advance(let certain): advance(certain: certain)
        case .arrived: arrive()
        }
    }

    private func advance(certain: Bool) {
        guard state == .active else { return }
        guard !isLast else { arrive(); return }
        let leaving = leg
        index += 1
        legStarted = clock()
        offersSkate = false
        if leaving.skates, !leg.skates { finishRide() }
        if leg.skates, !leaving.skates {
            if certain { startRide() } else { offersSkate = true }
        }
    }

    // MARK: Rides

    private func startRide() {
        offersSkate = false
        guard state == .active else { return }
        if let ride = control.recording {
            if ride.trip == nil { claim(ride.id) }
            // The last leg's finish is still waiting for its reading. Start once it lands.
            if ride.trip == id, control.awaitingMileage { startAfterFinish = true }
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
        if control.recording?.trip == id { control.requestBoundary(.finish) }
    }

    private func claim(_ ride: UUID) {
        control.tagActiveRide(trip: id)
        if control.recording?.trip == id, !rides.contains(ride) {
            // A first ride that lands after arrival keeps the arrival time as the trip's end.
            if rides.isEmpty { control.saveTrip(record) }
            rides.append(ride)
        }
        notice = nil
    }

    /// Call when the session's ride or connection changes.
    func sync() {
        if startAfterFinish, control.recording == nil, !control.awaitingMileage {
            startAfterFinish = false
            if leg.skates, state == .active { startRide() }
            return
        }
        if wantsRide {
            if let ride = control.recording {
                wantsRide = false
                if ride.trip == nil { claim(ride.id) }
                // It began after the rider moved on, for example onto the train.
                if !leg.skates || state != .active { finishRide() }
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
        return fresh
    }
}

/// One fix stream for the trip view, only while it is open and in the foreground. Not used while a
/// recording ride's RideGPS is running: the view follows `RideGPS.latest` then instead.
@MainActor @Observable
final class TripLocator: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum State: Equatable { case off, finding, on, denied, approximate }
    private(set) var state = State.off
    @ObservationIgnored var onFix: ((TripFix) -> Void)?
    @ObservationIgnored private var manager: CLLocationManager?

    var running: Bool { manager != nil }

    func start() {
        guard manager == nil else { return }
        let manager = CLLocationManager()
        self.manager = manager
        state = .finding
        // Apple: pick the accuracy the task needs. A street corner is enough to know the rider reached a station.
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 15
        manager.activityType = .otherNavigation
        manager.pausesLocationUpdatesAutomatically = false
        // The delegate is told the authorization once it is set, which asks or starts updates.
        manager.delegate = self
    }

    func stop() {
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        if state == .finding || state == .on { state = .off }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            if manager.accuracyAuthorization == .fullAccuracy {
                if state != .on { state = .finding }
                manager.startUpdatingLocation()
            } else {
                manager.stopUpdatingLocation()
                state = .approximate
            }
        default:
            manager.stopUpdatingLocation()
            state = .denied
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let point = locations.last, point.horizontalAccuracy >= 0 else { return }
        state = .on
        onFix?(TripFix(point))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        guard manager === self.manager else { return }
        // Core Location keeps trying after `locationUnknown`.
        if (error as? CLError)?.code == .denied {
            manager.stopUpdatingLocation()
            state = .denied
        }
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
