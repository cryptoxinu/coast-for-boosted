import Foundation
import OSLog

/// Attaches Watch heart rate to the ride it belongs to. The Watch sends once, when its workout
/// ends, which can be before or after iPhone saves the ride, so unmatched payloads wait for up
/// to two days and are matched again whenever the ride list changes.
///
/// Heart rate is health data. Readings and waiting payloads are files in the route folder,
/// excluded from backup; the ride itself keeps only a `HeartRateSummary`.
struct HeartRateInbox {
    /// Where early test builds kept waiting payloads. Removed by `BoardSession.migrateHeartRate()`.
    static let legacyKey = "coast.heartRateInbox"
    static let maximumAge: TimeInterval = 2 * 86400
    static let capacity = 4
    /// A Watch that knew the phone ride's start names it to within this.
    static let startTolerance: TimeInterval = 2
    /// Without a named ride, the workout must overlap the ride by this much, or by half of it.
    static let minimumOverlap: TimeInterval = 60
    /// Readings this close outside the ride still belong to it.
    static let edge: TimeInterval = 10

    private let store: RouteStore
    private(set) var pending: [WatchHeartRate]

    init(store: RouteStore = .shared) {
        self.store = store
        pending = store.loadHeartRateInbox()
    }

    /// Attaches what it can to `rides`, writing each ride's file, and keeps what may still match.
    /// Returns whether any ride changed.
    @discardableResult
    mutating func receive(_ payload: WatchHeartRate?, rides: inout [Ride], at now: Date) -> Bool {
        var queue = pending
        if let payload, !queue.contains(payload) { queue.append(payload) }
        var changed = false
        var left: [WatchHeartRate] = []
        for item in queue where now.timeIntervalSince(item.trace.end) < Self.maximumAge {
            switch Self.attach(item, to: &rides, store: store) {
            case .attached: changed = true
            case .wait: left.append(item)
            case .drop: break
            }
        }
        update(Array(left.suffix(Self.capacity)))
        return changed
    }

    private mutating func update(_ kept: [WatchHeartRate]) {
        guard kept != pending else { return }
        do {
            try store.saveHeartRateInbox(kept)
            pending = kept
        } catch {
            Logger(subsystem: "Coast", category: "Watch").error("Heart rate inbox not saved, code \((error as NSError).code).")
        }
    }

    enum Match: Equatable {
        case ride(Int)
        /// Its ride may not be saved yet.
        case wait
        /// It can never attach: its ride already has heart rate, or no readings fall inside it.
        case drop
    }

    enum Outcome: Equatable { case attached, wait, drop }

    /// Writes the trimmed readings to the ride's file, then records the summary on the ride.
    /// A failed write leaves the payload waiting for another try.
    static func attach(_ payload: WatchHeartRate, to rides: inout [Ride], store: RouteStore) -> Outcome {
        let index: Int
        switch match(payload, in: rides) {
        case .wait: return .wait
        case .drop: return .drop
        case .ride(let found): index = found
        }
        let ride = rides[index]
        let window = ride.start.addingTimeInterval(-edge)...max(ride.start, ride.end).addingTimeInterval(edge)
        guard let trace = payload.trace.trimmed(to: window), let summary = HeartRateSummary(trace) else { return .drop }
        do { try store.save(trace, for: ride.id) }
        catch {
            Logger(subsystem: "Coast", category: "Watch").error("Heart rate file not saved, code \((error as NSError).code).")
            return .wait
        }
        rides[index].heartSummary = summary
        return .attached
    }

    /// A payload that names its iPhone ride goes to that ride only, so a still-recording ride
    /// never loses its heart rate to an earlier one that overlaps the workout. Without a name,
    /// the largest overlap wins. A ride that already has heart rate keeps it.
    static func match(_ payload: WatchHeartRate, in rides: [Ride]) -> Match {
        let own = rides.indices.filter { rides[$0].source != "demo" }
        if let named = payload.rideStart {
            guard let index = own.first(where: { abs(rides[$0].start.timeIntervalSince(named)) <= startTolerance })
            else { return .wait }
            return rides[index].heartSummary == nil ? .ride(index) : .drop
        }
        let trace = payload.trace
        let scored = own.filter { rides[$0].heartSummary == nil }.compactMap { index -> (Int, TimeInterval)? in
            let ride = rides[index]
            let overlap = min(ride.end, trace.end).timeIntervalSince(max(ride.start, trace.start))
            guard overlap >= min(minimumOverlap, ride.duration / 2), overlap > 0 else { return nil }
            return (index, overlap)
        }
        return scored.max { $0.1 < $1.1 }.map { .ride($0.0) } ?? .wait
    }
}

extension BoardSession {
    /// Watch heart rate arrived, or the ride list changed. Demo rides are never matched, and a
    /// payload that arrives during the demo waits until the rider's own rides are back. With
    /// "Show heart rate" off, nothing is added, whatever the Watch sent before it heard.
    func receiveHeartRate(_ payload: WatchHeartRate?, store: RouteStore = .shared) {
        guard demo || prefs.watchLayout.showsHeartRate else {
            forgetHeartRate(store: store)
            return
        }
        var inbox = HeartRateInbox(store: store)
        guard payload != nil || !inbox.pending.isEmpty else { return }
        var rides = demo ? [] : prefs.rides
        if inbox.receive(payload, rides: &rides, at: .now), !demo { prefs.rides = rides }
    }

    /// Moves heart rate that early test builds kept in defaults into files: readings saved inside
    /// rides, and payloads still waiting for their ride. Runs at launch; does nothing once done.
    func migrateHeartRate(store: RouteStore = .shared, defaults: UserDefaults = .standard) {
        guard !demo else { return }
        if let data = defaults.data(forKey: HeartRateInbox.legacyKey) {
            let waiting = (try? JSONDecoder().decode([WatchHeartRate].self, from: data)) ?? []
            do {
                if prefs.watchLayout.showsHeartRate, !waiting.isEmpty {
                    var merged = store.loadHeartRateInbox()
                    for payload in waiting where !merged.contains(payload) { merged.append(payload) }
                    try store.saveHeartRateInbox(Array(merged.suffix(HeartRateInbox.capacity)))
                }
                defaults.removeObject(forKey: HeartRateInbox.legacyKey)
            } catch {
                Logger(subsystem: "Coast", category: "Watch").error("Heart rate inbox not moved, code \((error as NSError).code).")
            }
        }
        guard prefs.rides.contains(where: { $0.heartRate != nil }) else { return }
        var rides = prefs.rides
        for index in rides.indices {
            guard let trace = rides[index].heartRate else { continue }
            if prefs.watchLayout.showsHeartRate, let summary = HeartRateSummary(trace) {
                do { try store.save(trace, for: rides[index].id) }
                catch {
                    // Keep it in the ride and try again next launch rather than lose it.
                    Logger(subsystem: "Coast", category: "Watch").error("Heart rate not moved, code \((error as NSError).code).")
                    continue
                }
                rides[index].heartSummary = summary
            }
            rides[index].heartRate = nil
        }
        prefs.rides = rides
    }

    /// "Show heart rate" was turned off: delete every heart rate file, anything waiting, and the
    /// summaries in the rides. Routes and ride stats stay.
    func forgetHeartRate(store: RouteStore = .shared) {
        guard !demo else { return }
        store.deleteAllHeartRates()
        guard prefs.rides.contains(where: { $0.heartSummary != nil || $0.heartRate != nil }) else { return }
        var rides = prefs.rides
        for index in rides.indices {
            rides[index].heartSummary = nil
            rides[index].heartRate = nil
        }
        prefs.rides = rides
        RideAnalysisCache.removeAll()
    }
}
