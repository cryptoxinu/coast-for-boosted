import CoreLocation
import XCTest
@testable import Coast

/// Shared builders for ride route tests.
enum RouteFixture {
    static let origin = CLLocationCoordinate2D(latitude: 37.7694, longitude: -122.4862)
    static let metersPerDegree = 111_320.0

    static func point(_ meters: Double, east: Double = 0, at seconds: Double, start: Date = .init(timeIntervalSince1970: 1_800_000_000),
                      battery: Int? = 80, altitude: Double? = nil, power: Int? = nil, gps: Double? = 5,
                      board: Double? = 11) -> RoutePoint {
        RoutePoint(time: start.addingTimeInterval(seconds),
                   latitude: origin.latitude + meters / metersPerDegree,
                   longitude: origin.longitude + east / (metersPerDegree * cos(origin.latitude * .pi / 180)),
                   altitude: altitude, verticalAccuracy: altitude == nil ? nil : 3, horizontalAccuracy: 5,
                   gpsSpeed: gps, battery: battery, boardMPH: board, power: power, mode: 2)
    }

    static func fix(_ meters: Double, at time: Date, accuracy: Double = 5, speed: Double = 5,
                    speedAccuracy: Double = 0.3, course: Double = 0) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: origin.latitude + meters / metersPerDegree, longitude: origin.longitude),
                   altitude: 30, horizontalAccuracy: accuracy, verticalAccuracy: 4, course: course, courseAccuracy: 5,
                   speed: speed, speedAccuracy: speedAccuracy, timestamp: time)
    }

    static func ride(start: Date = .init(timeIntervalSince1970: 1_800_000_000), seconds: Double = 600,
                     initial: Int = 80, remaining: Int = 70, miles: Double = 2, pack: Int? = 2) -> Ride {
        var ride = Ride(board: Snapshot.demo, source: "test", setup: Setup(parts: Parts(mm: 105, teeth: 68)), at: start)!
        ride.end = start.addingTimeInterval(seconds)
        ride.initial = initial
        ride.remaining = remaining
        ride.ticks = ride.startTicks + UInt32(ride.setup.ticks(miles: miles))
        ride.pack = pack
        return ride
    }

    static func temporaryStore() -> (RouteStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "coast-routes-\(UUID().uuidString)")
        return (RouteStore(directory: folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs")), folder)
    }
}

final class RouteTests: XCTestCase {
    private var folder: URL?
    override func tearDown() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        super.tearDown()
    }

    private func store() -> RouteStore {
        let (store, folder) = RouteFixture.temporaryStore()
        self.folder = folder
        return store
    }

    // MARK: Sampling

    func testSamplerKeepsDistanceTimeAndChargeChanges() {
        var sampler = RouteSampler()
        XCTAssertTrue(sampler.consider(RouteFixture.point(0, at: 0)))
        XCTAssertFalse(sampler.consider(RouteFixture.point(2, at: 1)), "Under 5 m and 5 s")
        XCTAssertTrue(sampler.consider(RouteFixture.point(6, at: 2)), "Moved 5 m")
        XCTAssertTrue(sampler.consider(RouteFixture.point(6.5, at: 7.5)), "5 s passed while stopped")
        XCTAssertTrue(sampler.consider(RouteFixture.point(7, at: 8, battery: 79)), "Charge changed")
        XCTAssertFalse(sampler.consider(RouteFixture.point(7.5, at: 8)), "Same time")
        XCTAssertEqual(sampler.kept.count, 4)
    }

    func testSamplerKeepsTurnsAndRejectsJumps() {
        var sampler = RouteSampler()
        sampler.consider(RouteFixture.point(0, at: 0))
        sampler.consider(RouteFixture.point(6, at: 1))
        XCTAssertFalse(sampler.consider(RouteFixture.point(9, at: 2)), "Straight, 3 m")
        XCTAssertTrue(sampler.consider(RouteFixture.point(6, east: 3, at: 2.5)), "Turned 90° after 3 m")
        XCTAssertFalse(sampler.consider(RouteFixture.point(200, at: 3.5)), "Faster than 23 m/s is a jump")
    }

    func testSamplerCapThinsAndKeepsEnds() {
        var sampler = RouteSampler()
        let count = RouteSampler.maximumPoints + 1
        for i in 0..<count { sampler.consider(RouteFixture.point(Double(i) * 6, at: Double(i))) }
        XCTAssertLessThanOrEqual(sampler.kept.count, RouteSampler.maximumPoints)
        XCTAssertGreaterThan(sampler.kept.count, RouteSampler.maximumPoints / 2 - 2)
        XCTAssertEqual(sampler.kept.first?.time, RouteFixture.point(0, at: 0).time)
        XCTAssertEqual(sampler.kept.last?.time, RouteFixture.point(0, at: Double(count - 1)).time)
    }

    func testPoorFixesAreRejected() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(60)
        XCTAssertTrue(RouteSampler.usable(RouteFixture.fix(0, at: now.addingTimeInterval(-1)), rideStart: start, now: now))
        XCTAssertFalse(RouteSampler.usable(RouteFixture.fix(0, at: now, accuracy: 30), rideStart: start, now: now))
        XCTAssertFalse(RouteSampler.usable(RouteFixture.fix(0, at: now, accuracy: -1), rideStart: start, now: now))
        XCTAssertFalse(RouteSampler.usable(RouteFixture.fix(0, at: now.addingTimeInterval(-20)), rideStart: start, now: now), "Stale")
        XCTAssertFalse(RouteSampler.usable(RouteFixture.fix(0, at: start.addingTimeInterval(-1)), rideStart: start.addingTimeInterval(0), now: now), "Before the ride")
        XCTAssertFalse(RouteSampler.usable(RouteFixture.fix(0, at: now.addingTimeInterval(5)), rideStart: start, now: now), "Future")
    }

    // MARK: Persistence

    func testRouteAndLogRoundTripInExcludedFolder() throws {
        let store = store()
        let id = UUID()
        let route = RideRoute(rideID: id, start: .init(timeIntervalSince1970: 1_800_000_000),
                              points: [RouteFixture.point(0, at: 0, altitude: 12), RouteFixture.point(10, at: 2, power: -40)],
                              finished: true)
        try store.save(route)
        var log = RideLog(rideID: id, start: route.start)
        log.board = [BoardSample(time: route.start, stockMPH: -1.5, battery: 80, mode: 2, charging: false, power: 7)]
        log.gps = [GPSSpeedSample(time: route.start, speed: 4, speedAccuracy: 0.3, horizontalAccuracy: 5, course: 90, courseAccuracy: 4)]
        try store.save(log)
        XCTAssertEqual(try store.load(id), route)
        XCTAssertEqual(try store.loadLog(id), log)
        XCTAssertEqual(store.savedIDs(), [id], "The log file isn't listed as a route")
        let values = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testMissingCorruptAndMismatchedFiles() throws {
        let store = store()
        XCTAssertNil(try store.load(UUID()))
        XCTAssertNil(try store.loadLog(UUID()))
        let id = UUID(), other = UUID()
        try store.save(RideRoute(rideID: id, start: .now))
        try FileManager.default.copyItem(at: store.url(for: id), to: store.url(for: other))
        XCTAssertThrowsError(try store.load(other)) { XCTAssertEqual($0 as? RouteStoreError, .mismatchedRide) }
        try Data("{not json".utf8).write(to: store.url(for: id))
        XCTAssertThrowsError(try store.load(id)) { XCTAssertEqual($0 as? RouteStoreError, .corrupt) }
        try Data("[]".utf8).write(to: store.logURL(for: id))
        XCTAssertThrowsError(try store.loadLog(id)) { XCTAssertEqual($0 as? RouteStoreError, .corrupt) }
        var future = RideRoute(rideID: id, start: .now)
        future.version = RideRoute.currentVersion + 1
        try store.save(future)
        XCTAssertThrowsError(try store.load(id), "Newer format")
    }

    func testDeletingRouteRideAndAllRoutes() throws {
        let store = store()
        let a = UUID(), b = UUID()
        for id in [a, b] {
            try store.save(RideRoute(rideID: id, start: .now, points: [RouteFixture.point(0, at: 0)]))
            try store.save(RideLog(rideID: id, start: .now))
            try store.saveThumbnail(Data([1, 2, 3]), for: id)
        }
        store.deleteRoute(a)
        XCTAssertNil(try store.load(a))
        XCTAssertNotNil(try store.loadLog(a), "Board telemetry stays")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.thumbnailURL(for: a).path))
        store.delete(a)
        XCTAssertNil(try store.loadLog(a))
        store.deleteAllRoutes()
        XCTAssertNil(try store.load(b))
        XCTAssertNotNil(try store.loadLog(b))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.thumbnailURL(for: b).path))
    }

    // MARK: Recording

    @MainActor
    func testRecorderCheckpointsPartialRouteThenFinishes() throws {
        let store = store()
        let recorder = RouteRecorder(store: store)
        var board = Snapshot.demo
        board.ingest(.speed, [0x28, 0x0a])
        let now = Date.now
        let ride = RouteFixture.ride(start: now.addingTimeInterval(-35))
        recorder.begin(ride.id, at: ride.start, mapping: true)
        let fixes = (0..<10).map { RouteFixture.fix(Double($0) * 6, at: ride.start.addingTimeInterval(Double($0) + 25)) }
        recorder.ingest(fixes, board: board, setup: ride.setup, at: now)
        // What a kill now would leave, rebuilt as the next launch does.
        XCTAssertEqual(store.recoverJournals(), [ride.id], "Checkpoint after 30 s")
        let partial = try XCTUnwrap(try store.load(ride.id))
        XCTAssertFalse(partial.finished)
        XCTAssertTrue(partial.partial)
        XCTAssertEqual(partial.points.count, 10)
        // The batch spans 10 s. Only fixes taken within 2 s of delivery get the current board values (S14).
        XCTAssertNil(partial.points.first?.battery)
        XCTAssertNil(partial.points.first?.boardMPH)
        XCTAssertEqual(partial.points.last?.battery, 82)
        XCTAssertEqual(partial.points.last?.boardMPH ?? 0, 2600.0 / 352 * ride.setup.factor, accuracy: 0.001)
        var interrupted = ride
        interrupted.interrupted = true
        recorder.finish(interrupted)
        let saved = try XCTUnwrap(try store.load(ride.id))
        XCTAssertTrue(saved.finished)
        XCTAssertTrue(saved.interrupted)
        XCTAssertTrue(saved.partial)
        XCTAssertEqual(try store.loadLog(ride.id)?.gps.count, 10)
        XCTAssertFalse(recorder.recording)
    }

    @MainActor
    func testRecorderWithoutRouteSavingKeepsNoCoordinates() throws {
        let store = store()
        let recorder = RouteRecorder(store: store)
        let ride = RouteFixture.ride(start: .now.addingTimeInterval(-10))
        recorder.begin(ride.id, at: ride.start, mapping: false)
        var board = Snapshot.demo
        board.ingest(.speed, [0x28, 0x0a])
        recorder.observe(board, at: .now)
        recorder.ingest([RouteFixture.fix(0, at: .now.addingTimeInterval(-1))], board: board, setup: ride.setup, at: .now)
        XCTAssertNil(recorder.route)
        recorder.finish(ride)
        XCTAssertNil(try store.load(ride.id))
        let log = try XCTUnwrap(try store.loadLog(ride.id))
        XCTAssertEqual(log.gps.count, 1)
        XCTAssertEqual(log.board.count, 1)
        XCTAssertTrue(log.finished)
    }

    @MainActor
    func testCheckpointBeforeFirstFixWritesNoEmptyRoute() throws {
        let store = store()
        let recorder = RouteRecorder(store: store)
        var board = Snapshot.demo
        board.ingest(.speed, [0x28, 0x0a])
        let now = Date.now
        let ride = RouteFixture.ride(start: now.addingTimeInterval(-40))
        recorder.begin(ride.id, at: ride.start, mapping: true)
        recorder.observe(board, at: now)
        store.recoverJournals()
        XCTAssertNotNil(try store.loadLog(ride.id), "Checkpointed after 30 s")
        XCTAssertNil(try store.load(ride.id), "No fix yet, so no route file")
        board.ingest(.speed, [0x30, 0x0a], at: now.addingTimeInterval(1))
        recorder.observe(board, at: now.addingTimeInterval(1))
        XCTAssertEqual(try store.loadLog(ride.id)?.board.count, 1, "Next checkpoint waits 30 s")
        recorder.finish(ride)
        XCTAssertNil(try store.load(ride.id))
        XCTAssertEqual(try store.loadLog(ride.id)?.board.count, 2)
    }

    // MARK: Release 20 lifecycle L9 · Checkpoints append

    /// The journal's lines, decoded.
    private func journal(_ store: RouteStore, _ id: UUID) throws -> [RideChunk] {
        // Checkpoints are written on the store's serial queue. Removing another ride's journal waits for them.
        store.removeJournal(UUID())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try Data(contentsOf: store.journalURL(for: id)).split(separator: 0x0A).map { try decoder.decode(RideChunk.self, from: $0) }
    }

    /// A ride of `minutes`, one fix and one board reading a second, checkpointed as it goes.
    @MainActor
    private func record(_ recorder: RouteRecorder, _ ride: Ride, minutes: Int) {
        var board = Snapshot.demo
        for second in 1...(minutes * 60) {
            let now = ride.start.addingTimeInterval(Double(second))
            board.ingest(.speed, [0x28, 0x0a], at: now)
            recorder.observe(board, at: now)
            recorder.ingest([RouteFixture.fix(Double(second) * 6, at: now)], board: board, setup: ride.setup, at: now)
        }
    }

    /// Each checkpoint writes only what it adds, so a long ride costs the same per checkpoint as a short one, instead of
    /// rewriting the whole ride every 30 s.
    @MainActor
    func testEachCheckpointAppendsOnlyWhatIsNew() throws {
        let store = store()
        let recorder = RouteRecorder(store: store)
        let ride = RouteFixture.ride()
        recorder.begin(ride.id, at: ride.start, mapping: true)
        record(recorder, ride, minutes: 10)
        recorder.checkpoint(at: ride.start.addingTimeInterval(10 * 60 + 30))
        let chunks = try journal(store, ride.id)
        XCTAssertEqual(chunks.count, 21, "One line per checkpoint: every 30 s, then the last one")
        XCTAssertLessThanOrEqual(chunks.map(\.board.count).max() ?? 0, 31, "No line repeats the ride so far")
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.board.count }, recorder.log?.board.count)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.gps.count }, recorder.log?.gps.count)
        XCTAssertEqual(chunks.flatMap(\.points), recorder.route?.points)
        XCTAssertNil(try store.load(ride.id), "No whole-ride rewrite while recording")
        recorder.finish(ride)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalURL(for: ride.id).path), "Gone once the final files are saved")
        XCTAssertEqual(try store.load(ride.id)?.finished, true)
        XCTAssertEqual(store.recoverJournals(), [])
    }

    /// Coast killed mid-ride: the next launch rebuilds the route and log from the journal, as a partial route, even
    /// with the last line cut short by the kill.
    @MainActor
    func testAKilledRideIsRebuiltFromItsJournal() throws {
        let store = store()
        var recorder: RouteRecorder? = RouteRecorder(store: store)
        let ride = RouteFixture.ride()
        recorder?.begin(ride.id, at: ride.start, mapping: true)
        record(recorder!, ride, minutes: 3)
        recorder?.checkpoint(at: ride.start.addingTimeInterval(4 * 60))
        let expected = (route: recorder?.route?.points, log: recorder?.log)
        recorder = nil
        XCTAssertEqual(try journal(store, ride.id).count, 7, "Every 30 s for 3 minutes, then the last one")
        let handle = try FileHandle(forWritingTo: store.journalURL(for: ride.id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"r":"\#(ride.id.uuidString)","s":1800000000,"p":[{"t":18"#.utf8))
        try handle.close()

        let reopened = RouteStore(directory: store.directory, thumbnails: store.thumbnails)
        XCTAssertEqual(reopened.recoverJournals(), [ride.id])
        let route = try XCTUnwrap(try reopened.load(ride.id))
        XCTAssertEqual(route.points, expected.route)
        XCTAssertTrue(route.partial)
        let log = try XCTUnwrap(try reopened.loadLog(ride.id))
        XCTAssertEqual(log.board, expected.log?.board)
        XCTAssertEqual(log.gps, expected.log?.gps)
        XCTAssertFalse(log.finished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalURL(for: ride.id).path))
    }

    /// Thinning and halving drop kept items. The journal then starts over with the whole ride, so a rebuild still
    /// matches what was recorded.
    @MainActor
    func testThinningStartsTheJournalOver() throws {
        let store = store()
        let recorder = RouteRecorder(store: store)
        let ride = RouteFixture.ride()
        recorder.begin(ride.id, at: ride.start, mapping: false)
        var board = Snapshot.demo
        var now = ride.start
        // Readings every 0.5 s, past the point where the log halves.
        for _ in 1...(RideLog.maximumSamples + 100) {
            now += 0.5
            board.ingest(.speed, [0x28, 0x0a], at: now)
            recorder.observe(board, at: now)
        }
        recorder.checkpoint(at: now.addingTimeInterval(30))
        XCTAssertLessThan(recorder.log?.board.count ?? .max, RideLog.maximumSamples, "Halved")
        let chunks = try journal(store, ride.id)
        XCTAssertLessThan(chunks.count, 10, "Started over after halving")
        XCTAssertGreaterThan(chunks.first?.board.count ?? 0, 1000, "The first line after halving holds the whole log")
        XCTAssertEqual(chunks.flatMap(\.board), recorder.log?.board)
        store.recoverJournals()
        XCTAssertEqual(try store.loadLog(ride.id)?.board, recorder.log?.board)
    }

    func testDeletingRoutesRemovesJournals() throws {
        let store = store()
        let ride = UUID(), other = UUID()
        for id in [ride, other] {
            store.journalLater(RideChunk(rideID: id, start: .now, points: [RouteFixture.point(0, at: 0)]), replacing: true) { _ in }
        }
        // The store's queue is serial: this waits for both writes.
        store.removeJournal(UUID())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.journalURL(for: ride).path))
        store.deleteRoute(ride)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalURL(for: ride).path))
        store.deleteAllRoutes()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.journalURL(for: other).path), "A journal holds coordinates")
    }

    func testLogRecordsOnlyNewFreshSpeedReadings() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var log = RideLog(rideID: UUID(), start: start)
        var board = Snapshot.demo
        board.ingest(.speed, [0x28, 0x0a], at: start.addingTimeInterval(1))
        XCTAssertTrue(log.record(board, at: start.addingTimeInterval(1.2)))
        XCTAssertFalse(log.record(board, at: start.addingTimeInterval(1.5)), "Same reading")
        board.ingest(.speed, [0x28, 0x0a], at: start.addingTimeInterval(2))
        XCTAssertFalse(log.record(board, at: start.addingTimeInterval(9)), "Stale reading")
        XCTAssertEqual(log.board.first?.stockMPH ?? 0, 2600.0 / 352, accuracy: 0.001)
        XCTAssertNil(log.board.first?.power, "No power reading")
    }

    func testRawPowerAndPackCode() {
        var board = Snapshot.demo
        let now = Date()
        board.ingest(.power, [0x9c, 0xff], at: now)
        XCTAssertEqual(board.rawPower(at: now), -100)
        XCTAssertNil(board.rawPower(at: now.addingTimeInterval(10)), "Stale")
        XCTAssertEqual(board.packCode, 2, "Demo reports B2XR with 2.x firmware")
        board.ingest(.packModel, [1])
        XCTAssertNil(board.packCode, "SR model with XR firmware disagrees")
        board.ingest(.packFirmware, [1, 6, 3])
        XCTAssertEqual(board.packCode, 1)
        board.ingest(.packModel, Array("B3SR".utf8))
        XCTAssertEqual(board.packCode, 1)
        var unknown = Snapshot()
        unknown.ingest(.packModel, [9])
        XCTAssertNil(unknown.packCode)
    }

    // MARK: GPX

    func testGPXIsValidEscapedXML() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let route = RideRoute(rideID: UUID(), start: start,
                              points: [RouteFixture.point(0, at: 0, altitude: 12.34), RouteFixture.point(20, at: 4)])
        let text = GPX.document(route, name: "Tom & Jerry's <ride>")
        XCTAssertTrue(text.contains("Tom &amp; Jerry&apos;s &lt;ride&gt;"))
        XCTAssertTrue(text.contains(#"<trkpt lat="37.7694000" lon="-122.4862000"><ele>12.3</ele><time>2027-01-15T08:00:00Z</time></trkpt>"#))
        XCTAssertEqual(text.components(separatedBy: "<trkpt").count - 1, 2)
        let parser = XMLParser(data: Data(text.utf8))
        XCTAssertTrue(parser.parse(), parser.parserError?.localizedDescription ?? "")
    }
}
