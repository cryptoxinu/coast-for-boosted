import CoreLocation
import Observation
import OSLog

/// Records the active ride's board telemetry and, when allowed, its route on this iPhone.
/// It never starts location itself: BoardSession feeds it fixes from RideGPS, which runs
/// only during an opted-in ride. Read-only: nothing here talks to the board.
@MainActor @Observable
final class RouteRecorder {
    static let checkpointInterval: TimeInterval = 30

    var recording: Bool { log != nil }
    @ObservationIgnored private(set) var log: RideLog?
    /// Set while route saving is on. Points live only in `sampler`, so appends never copy them.
    @ObservationIgnored private var mapping = false
    @ObservationIgnored private var sampler = RouteSampler()

    /// The route so far, or nil when route saving is off or no fix has been kept.
    var route: RideRoute? {
        guard mapping, let log, !sampler.kept.isEmpty else { return nil }
        return RideRoute(rideID: log.rideID, start: log.start, points: sampler.kept)
    }
    @ObservationIgnored private var lastWrite = Date.distantPast
    @ObservationIgnored private var dirty = false
    /// How much of the route and log the journal already holds.
    @ObservationIgnored private var journaled = (points: 0, board: 0, gps: 0)
    /// The next checkpoint writes the whole ride: at the start, after thinning and after a failed write.
    @ObservationIgnored private var journalReset = true
    @ObservationIgnored private let store: RouteStore
    @ObservationIgnored private let logger = Logger(subsystem: "Coast", category: "Route")
    /// Set when a write fails, so the ride screen can say the route may be incomplete.
    private(set) var writeFailed = false

    init(store: RouteStore = .shared) { self.store = store }

    /// `mapping` is false when GPS or route saving is off: telemetry is still logged, without coordinates.
    func begin(_ rideID: UUID, at start: Date, mapping: Bool) {
        log = RideLog(rideID: rideID, start: start)
        self.mapping = mapping
        sampler = RouteSampler()
        lastWrite = start
        dirty = false
        journaled = (0, 0, 0)
        journalReset = true
        writeFailed = false
    }

    /// At launch, before any ride starts: rebuilds the files of a ride that was killed mid-recording.
    func recoverInterrupted() { store.recoverJournals() }

    /// Called with each live board reading during the ride.
    func observe(_ board: Snapshot, at now: Date) {
        guard log?.record(board, at: now) == true else { return }
        dirty = true
        checkpoint(at: now)
    }

    func ingest(_ fixes: [CLLocation], board: Snapshot, setup: Setup, at now: Date) {
        guard let start = log?.start, !fixes.isEmpty else { return }
        var changed = false
        for fix in fixes { changed = log?.record(fix, now: now) == true || changed }
        if mapping {
            for fix in fixes where RouteSampler.usable(fix, rideStart: start, now: now) {
                if let last = sampler.kept.last, fix.timestamp <= last.time { continue }
                changed = sampler.consider(Self.point(fix, board: board, setup: setup, at: now)) || changed
            }
        }
        guard changed else { return }
        dirty = true
        checkpoint(at: now)
    }

    /// Saves new data in the background, at most every 30 s, so a crash or kill keeps the ride so far. Each checkpoint
    /// appends only what was kept since the last one (Release 20 lifecycle L9), instead of rewriting the whole ride.
    func checkpoint(at now: Date = .now) {
        guard dirty, let log, now.timeIntervalSince(lastWrite) >= Self.checkpointInterval else { return }
        dirty = false
        lastWrite = now
        let points = mapping ? sampler.kept : []
        // Thinning and halving drop kept items, so the journal no longer matches: start it over.
        let reset = journalReset || points.count < journaled.points || log.board.count < journaled.board
            || log.gps.count < journaled.gps
        let from = reset ? (points: 0, board: 0, gps: 0) : journaled
        let chunk = RideChunk(rideID: log.rideID, start: log.start, points: Array(points[from.points...]),
                              board: Array(log.board[from.board...]), gps: Array(log.gps[from.gps...]))
        journaled = (points.count, log.board.count, log.gps.count)
        journalReset = false
        store.journalLater(chunk, replacing: reset) { [weak self, logger] error in
            logger.error("Route checkpoint failed: \(error.localizedDescription)")
            Task { @MainActor in
                self?.writeFailed = true
                self?.journalReset = true
            }
        }
    }

    /// Writes the final files and returns the ride's GPS speed check, if there was enough data.
    @discardableResult
    func finish(_ ride: Ride) -> GPSCheck? {
        guard var finalLog = log else { return nil }
        let finalRoute = route
        log = nil
        mapping = false
        sampler = RouteSampler()
        finalLog.finished = true
        finalLog.interrupted = ride.interrupted
        var saved = true
        if var finalRoute {
            finalRoute.finished = true
            finalRoute.interrupted = ride.interrupted
            saved = save { try store.save(finalRoute) } && saved
        }
        if !finalLog.board.isEmpty || !finalLog.gps.isEmpty { saved = save { try store.save(finalLog) } && saved }
        // A failed final save keeps the journal, so the next launch rebuilds what it can.
        if saved { store.removeJournal(finalLog.rideID) }
        return GPSCalibration.check(finalLog, ride: ride)
    }

    private func save(_ write: () throws -> Void) -> Bool {
        do {
            try write()
            return true
        } catch {
            logger.error("Ride file save failed: \(error.localizedDescription)")
            writeFailed = true
            return false
        }
    }

    /// Board values belong to a fix only when it was delivered about when it was taken. A batched
    /// fix gets none rather than readings from a later moment.
    static let boardMatchWindow: TimeInterval = 2

    static func point(_ fix: CLLocation, board: Snapshot, setup: Setup, at now: Date) -> RoutePoint {
        let vertical = fix.verticalAccuracy
        let speed: Double? = (0...RouteSampler.maximumMetersPerSecond).contains(fix.speed) && fix.speedAccuracy >= 0
            ? fix.speed : nil
        guard abs(now.timeIntervalSince(fix.timestamp)) <= boardMatchWindow else {
            return RoutePoint(
                time: fix.timestamp, latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                altitude: (0...20).contains(vertical) ? fix.altitude : nil,
                verticalAccuracy: vertical >= 0 ? vertical : nil,
                horizontalAccuracy: fix.horizontalAccuracy, gpsSpeed: speed,
                battery: nil, boardMPH: nil, power: nil, mode: nil)
        }
        let boardMPH: Double? = board.fresh(.speed, at: now) ? board.stockMPH.map { abs($0) * setup.factor } : nil
        return RoutePoint(
            time: fix.timestamp, latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
            altitude: (0...20).contains(vertical) ? fix.altitude : nil,
            verticalAccuracy: vertical >= 0 ? vertical : nil,
            horizontalAccuracy: fix.horizontalAccuracy, gpsSpeed: speed,
            battery: board.fresh(.battery, at: now, seconds: 35) ? board.byte(.battery) : nil,
            boardMPH: boardMPH.flatMap { $0 < 50 ? $0 : nil },
            power: board.rawPower(at: now), mode: board.selection)
    }
}
