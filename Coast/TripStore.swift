import Foundation
import OSLog

/// What a followed trip needs to pick up after Coast is closed mid-trip: the accepted legs and street
/// routes, each ride's timetable run and calls (S21), the leg it was on and who was navigating, and the trip monitor,
/// so a resume checks the deadline first (S22). One file, written on each leg change, after a reroute and every 30 s, kept out of backups and removed at
/// End or arrival. The monitor keeps at most 20 min of positions, one per 10 s; no ride data: the recorded ride keeps
/// its own files.
struct TripSnapshot: Codable, Equatable, Sendable {
    /// Older than this, the trip is over. Coast says nothing and removes it.
    static let keptFor: TimeInterval = 6 * 3600

    struct Stop: Codable, Equatable, Sendable {
        let index: Int, id: String, name: String, spot: Spot, accessible: Bool, bus: Bool
    }
    struct Ride: Codable, Equatable, Sendable {
        let route: String, toward: String, from: Stop, to: Stop, path: [Spot]
        let scheduledWait: Double, scheduled: Double, wait: Double, minutes: Double, liveStops: Int?
        /// S21. Nil in older files, which then resume on the plan's averages.
        var run: RunKey? = nil
        var source: TimeSource? = nil
        var calls: [StopCall]? = nil
        var scheduledDeparts: Date? = nil
        var scheduledArrives: Date? = nil
        /// The run was ruled out and none replaced it. Nil in older files.
        var unserved: Bool? = nil
    }
    struct Move: Codable, Equatable, Sendable {
        let from: Spot, to: Spot, toward: String, miles: Double, minutes: Double, station: Double
        let inStation: Bool, walking: Bool
        /// S21: the station exit a street leg starts from. Nil in older files.
        var entrance: Entrance? = nil
    }
    enum Step: Codable, Equatable, Sendable { case move(Move), ride(Ride) }

    let id: UUID
    /// The plan's id for the option, so the promise keeps binding its legs after a resume. Nil in older files.
    let optionID: String?
    let destination: String
    let started: Date
    let saved: Date
    let leg: Int
    /// When leg `leg` began, so a resumed ride keeps its times and deadline. Nil in older files.
    let legStarted: Date?
    /// When the rider was counted on that ride leg's platform, so a resumed trip never boards a run that left before
    /// it. Nil in older files and off a ride.
    let platform: Date?
    /// Runs ahead a feed ruled out, with that feed's time, so a relaunch with no signal never offers them back. Nil when none, and in older files.
    let exclusions: [LiveTransit.Exclusion]?
    let navigator: Navigator
    let skate: Bool
    let steps: [Step]
    /// By leg number, as `TripLeg.build` numbers them.
    let routes: [Int: FrozenRoute]
    /// Nil in files from before S22.
    let monitor: TripMonitor?
    let gate: RerouteGate?
    /// A trip that ended on its own and can still be resumed, so Resume survives Coast being killed in the 10 min it is
    /// offered. Nil for a trip still running, and in older files.
    struct Ended: Codable, Equatable, Sendable {
        let reason: TripMonitor.Reason
        let at: Date
    }
    let ended: Ended?
    /// The trip is a Watch workout (S18), so a later launch that drops it tells the Watch to end it. Nil in older files.
    let workout: Bool?
    /// "Track trips as Watch workouts" as fixed at the trip's first Start, kept through Resume. Nil in older files.
    let tracks: Bool?

    @MainActor
    init(_ guide: TripGuide, routes: [Int: FrozenRoute], navigator: Navigator, at now: Date, monitor: TripMonitor? = nil,
         gate: RerouteGate? = nil, ended: Ended? = nil, workout: Bool = false, tracks: Bool? = nil) {
        self.monitor = monitor
        self.gate = gate
        self.ended = ended
        self.workout = workout ? true : nil
        self.tracks = tracks
        id = guide.id
        optionID = guide.option.id
        destination = guide.destination
        started = guide.started
        saved = now
        leg = guide.index
        legStarted = guide.legStarted
        platform = guide.reachedPlatform
        let exclusions = guide.exclusions(at: now)
        self.exclusions = exclusions.isEmpty ? nil : exclusions
        self.navigator = navigator
        skate = guide.option.kind == .skate
        self.routes = routes
        steps = guide.option.itinerary.steps.map { step in
            switch step {
            case .move(let m):
                .move(Move(from: m.from, to: m.to, toward: m.toward, miles: m.miles, minutes: m.minutes, station: m.station,
                           inStation: m.inStation, walking: m.walking, entrance: m.entrance))
            case .ride(let r):
                .ride(Ride(route: r.route, toward: r.toward, from: Stop(r.from), to: Stop(r.to), path: r.path,
                           scheduledWait: r.scheduledWait, scheduled: r.scheduled, wait: r.wait, minutes: r.minutes,
                           liveStops: r.liveStops, run: r.run, source: r.source, calls: r.calls.isEmpty ? nil : r.calls,
                           scheduledDeparts: r.scheduledDeparts, scheduledArrives: r.scheduledArrives, unserved: r.unserved ? true : nil))
            }
        }
    }

    /// The accepted option again, with its saved times. Live departures are fetched afresh.
    var option: TripOption {
        let steps: [TransitStep] = steps.map { step in
            switch step {
            case .move(let m):
                var move = TransitMove(from: m.from, to: m.to, toward: m.toward, miles: m.miles, minutes: m.minutes, station: m.station,
                                       inStation: m.inStation, walking: m.walking)
                move.entrance = m.entrance
                return .move(move)
            case .ride(let r):
                // A live departure isn't kept: it is fetched afresh. The scheduled run is, so the timetable can find it again.
                return .ride(TransitRide(route: r.route, toward: r.toward, from: r.from.stop, to: r.to.stop, path: r.path,
                                  scheduledWait: r.scheduledWait, scheduled: r.scheduled, wait: r.wait, minutes: r.minutes,
                                  liveStops: r.liveStops, run: r.run, source: .scheduled, calls: r.calls ?? [],
                                  scheduledDeparts: r.scheduledDeparts, scheduledArrives: r.scheduledArrives, unserved: r.unserved ?? false))
            }
        }
        return TripOption(id: optionID ?? "resumed", kind: skate ? .skate : .transit, draft: Itinerary(steps: steps, extraFares: 0))
    }
}

extension TripSnapshot.Stop {
    init(_ stop: TransitStop) {
        self.init(index: stop.index, id: stop.id, name: stop.name, spot: stop.spot, accessible: stop.accessible, bus: stop.bus)
    }
    var stop: TransitStop { TransitStop(index: index, id: id, name: name, spot: spot, accessible: accessible, bus: bus) }
}

/// The one resume file, in Application Support, readable after first unlock so a locked phone can save it. Any
/// trip rebuilds it, so it stays out of backups. The trip, with every frozen polyline, is encoded and written on one
/// serial queue, in the order asked, so a leg change mid-ride never blocks the main actor. A load waits for those writes.
struct TripStore: Sendable {
    let url: URL?
    private let queue: DispatchQueue

    static let writes = DispatchQueue(label: "coast.trip-store", qos: .utility)
    static let shared = TripStore(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appending(path: "trip.json"))

    init(url: URL?, queue: DispatchQueue = TripStore.writes) {
        self.url = url
        self.queue = queue
    }

    func load(at now: Date) -> TripSnapshot? {
        flush()
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = try? JSONDecoder().decode(TripSnapshot.self, from: data),
              now.timeIntervalSince(snapshot.saved) < TripSnapshot.keptFor else {
            clear()
            return nil
        }
        return snapshot
    }

    func save(_ snapshot: TripSnapshot) {
        guard let url else { return }
        queue.async {
            do { try Self.write(snapshot, to: url) } catch {
                // Never the path or the trip: only what failed.
                Logger(subsystem: "Coast", category: "Trip").error("Trip resume file not saved, code \((error as NSError).code).")
            }
        }
    }

    /// Throws when the file can't be written or kept out of backups.
    static func write(_ snapshot: TripSnapshot, to url: URL) throws {
        let data = try JSONEncoder().encode(snapshot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // An atomic write replaces the file, which resets the flag, so it is set after every save.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try file.setResourceValues(values)
    }

    func clear() {
        guard let url else { return }
        queue.async {
            do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {} catch {
                Logger(subsystem: "Coast", category: "Trip").error("Trip resume file not removed, code \((error as NSError).code).")
            }
        }
    }

    /// Waits for the writes already asked for.
    func flush() { queue.sync {} }
}
