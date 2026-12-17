import CoreGraphics
import XCTest
@testable import Coast

final class HeartRateTests: XCTestCase {
    private typealias F = RouteFixture
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func trace(from start: Date, seconds: Int, bpm: (Int) -> Int = { 100 + $0 % 40 }) -> HeartRateTrace {
        var recorder = HeartRateRecorder(start: start)
        for second in 0..<seconds { recorder.add(Double(bpm(second)), at: start.addingTimeInterval(Double(second))) }
        return recorder.trace!
    }

    /// A straight route north at 5 m/s, one fix a second, with board speed `mph(second)`.
    private func route(seconds: Int, mph: (Int) -> Double = { _ in 11 }) -> [RoutePoint] {
        (0...seconds).map { F.point(Double($0) * 5, at: Double($0), start: start, board: mph($0)) }
    }

    // MARK: Encoding and size

    func testRecorderKeepsTheHighestReadingInEachFiveSecondSlotAndDropsBadOnes() throws {
        var recorder = HeartRateRecorder(start: start)
        recorder.add(120, at: start.addingTimeInterval(1))
        recorder.add(150, at: start.addingTimeInterval(3))
        recorder.add(130, at: start.addingTimeInterval(4.9))
        recorder.add(110, at: start.addingTimeInterval(5))
        recorder.add(300, at: start.addingTimeInterval(11))   // sensor error
        recorder.add(.nan, at: start.addingTimeInterval(12))
        recorder.add(140, at: start.addingTimeInterval(-3))   // before the workout
        recorder.add(125, at: start.addingTimeInterval(16))
        let trace = try XCTUnwrap(recorder.trace)
        XCTAssertEqual(Array(trace.bpm), [150, 110, 0, 125])
        XCTAssertEqual(trace.samples.map(\.bpm), [150, 110, 125])
        XCTAssertEqual(trace.samples.map { $0.time.timeIntervalSince(start) }, [0, 5, 15])
        XCTAssertEqual(trace.maximum, 150)
        XCTAssertEqual(trace.average, 128)
        XCTAssertEqual(trace.bpm(at: start.addingTimeInterval(7)), 110)
        XCTAssertNil(trace.bpm(at: start.addingTimeInterval(12)), "A gap stays a gap")
    }

    func testTooFewReadingsGiveNoTraceSoDeniedHealthAccessShowsNothing() {
        var recorder = HeartRateRecorder(start: start)
        XCTAssertNil(recorder.trace, "Denied heart rate access delivers no readings")
        recorder.add(120, at: start)
        recorder.add(121, at: start.addingTimeInterval(5))
        XCTAssertNil(recorder.trace)
        recorder.add(122, at: start.addingTimeInterval(10))
        XCTAssertNotNil(recorder.trace)
    }

    func testRecorderStopsAtSixHours() throws {
        var recorder = HeartRateRecorder(start: start)
        for slot in 0..<(HeartRateTrace.maximumSlots + 50) {
            recorder.add(120, at: start.addingTimeInterval(Double(slot) * 5))
        }
        XCTAssertEqual(try XCTUnwrap(recorder.trace).bpm.count, HeartRateTrace.maximumSlots)
    }

    func testOneHourOfReadingsIsAboutOneKilobyteAndTheRideKeepsOnlyASummary() throws {
        let hour = trace(from: start, seconds: 3600)
        XCTAssertEqual(hour.count, 720, "One reading per 5 s")
        let payload = try JSONEncoder().encode(hour)
        XCTAssertLessThan(payload.count, 1_100, "720 bytes as base64 plus the start date")
        var ride = F.ride(seconds: 3600)
        let without = try JSONEncoder().encode(ride).count
        ride.heartSummary = HeartRateSummary(hour)
        let with = try JSONEncoder().encode(ride).count
        XCTAssertLessThan(with - without, 30, "A reading count only; no bpm in the backed-up blob")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(ride), as: UTF8.self).contains("\"a\""))
        let six = trace(from: start, seconds: 6 * 3600)
        XCTAssertLessThan(try WatchHeartRate(rideStart: start, trace: six).encoded().count, WatchHeartRate.maximumBytes)
    }

    func testTraceRoundTripsAndDamagedBytesBecomeGaps() throws {
        let original = trace(from: start, seconds: 120)
        let decoded = try JSONDecoder().decode(HeartRateTrace.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(decoded, original)
        let damaged = Data("{\"s\":0,\"b\":\"\(Data([120, 5, 250, 130, 140]).base64EncodedString())\"}".utf8)
        let cleaned = try JSONDecoder().decode(HeartRateTrace.self, from: damaged)
        XCTAssertEqual(Array(cleaned.bpm), [120, 0, 0, 130, 140])
        // A slice of a larger buffer still indexes from its own start.
        let slice = Data([0, 0, 120, 121, 122]).dropFirst(2)
        XCTAssertEqual(HeartRateTrace(start: start, bpm: slice).bpm(at: start), 120)
    }

    func testRidesSavedBeforeHeartRateStillDecode() throws {
        let ride = F.ride()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ride)) as? [String: Any])
        object["heartRate"] = nil
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Ride.self, from: old)
        XCTAssertNil(decoded.heartRate)
        XCTAssertNil(decoded.heartSummary)
        XCTAssertEqual(decoded.id, ride.id)
        var prefs = Preferences()
        prefs.rides = [decoded]
        XCTAssertNoThrow(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs)))
    }

    func testTrimKeepsOnlyTheRideWindow() throws {
        let long = trace(from: start.addingTimeInterval(-300), seconds: 1200)
        let trimmed = try XCTUnwrap(long.trimmed(to: start...start.addingTimeInterval(600)))
        XCTAssertEqual(trimmed.start, start)
        XCTAssertEqual(trimmed.bpm.count, 121)
        XCTAssertNil(long.trimmed(to: start.addingTimeInterval(5000)...start.addingTimeInterval(6000)))
    }

    // MARK: Transfer

    func testWatchPayloadRejectsOversizedSparseOrForeignData() throws {
        let payload = WatchHeartRate(rideStart: start, trace: trace(from: start, seconds: 60))
        XCTAssertEqual(WatchHeartRate.decode(try payload.encoded()), payload)
        XCTAssertNil(WatchHeartRate.decode(Data(repeating: 32, count: WatchHeartRate.maximumBytes + 1)))
        XCTAssertNil(WatchHeartRate.decode(Data("coast.refresh".utf8)))
        let sparse = WatchHeartRate(rideStart: nil, trace: HeartRateTrace(start: start, bpm: Data([120, 0, 121])))
        XCTAssertNil(WatchHeartRate.decode(try sparse.encoded()))
    }

    // MARK: Matching on iPhone

    private func defaults() throws -> (UserDefaults, String) {
        let suite = "HeartRateTests.\(UUID())"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    /// A route store in its own temporary folder, removed after the test.
    private func temporaryStore() -> RouteStore {
        let (store, folder) = F.temporaryStore()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return store
    }

    /// A store whose folder can't be created, because a plain file sits at its path.
    private func unwritableStore() throws -> RouteStore {
        let (_, folder) = F.temporaryStore()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let blocked = folder.appending(path: "Routes")
        try Data().write(to: blocked)
        return RouteStore(directory: blocked, thumbnails: folder.appending(path: "Thumbs"))
    }

    private func files(in store: RouteStore) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: store.heartRateInboxURL.deletingLastPathComponent().path)) ?? []
    }

    func testMatchesTheRideTheWatchNamedThenTheLargestOverlap() throws {
        let first = F.ride(start: start, seconds: 1200)
        let second = F.ride(start: start.addingTimeInterval(3600), seconds: 1200)
        var rides = [first, second]
        let store = temporaryStore()
        let named = WatchHeartRate(rideStart: second.start, trace: trace(from: start.addingTimeInterval(3590), seconds: 1300))
        XCTAssertEqual(HeartRateInbox.match(named, in: rides), .ride(1))
        // Without a named ride the overlap decides.
        let unnamed = WatchHeartRate(rideStart: nil, trace: trace(from: start.addingTimeInterval(-30), seconds: 900))
        XCTAssertEqual(HeartRateInbox.match(unnamed, in: rides), .ride(0))
        XCTAssertEqual(HeartRateInbox.attach(unnamed, to: &rides, store: store), .attached)
        let attached = try XCTUnwrap(store.loadHeartRate(first.id), "The readings are in the ride's file")
        XCTAssertGreaterThanOrEqual(attached.start, start.addingTimeInterval(-HeartRateInbox.edge))
        XCTAssertEqual(rides[0].heartSummary, HeartRateSummary(attached))
        XCTAssertNil(rides[0].heartRate, "Nothing but the summary goes in the ride")
        XCTAssertNil(rides[1].heartSummary)
        XCTAssertNil(try store.loadHeartRate(second.id))
        // A ride with heart rate keeps it, and demo rides are never matched.
        XCTAssertEqual(HeartRateInbox.match(unnamed, in: rides), .wait)
        let again = WatchHeartRate(rideStart: first.start, trace: trace(from: start, seconds: 600))
        XCTAssertEqual(HeartRateInbox.attach(again, to: &rides, store: store), .drop, "A second workout for the same ride is dropped")
        var demo = F.ride(start: start, seconds: 1200)
        demo.source = "demo"
        XCTAssertEqual(HeartRateInbox.match(unnamed, in: [demo]), .wait)
        // A brief brush with a ride isn't a match.
        let brush = WatchHeartRate(rideStart: nil, trace: trace(from: start.addingTimeInterval(1170), seconds: 600))
        XCTAssertEqual(HeartRateInbox.match(brush, in: [first]), .wait)
    }

    func testANamedRideThatIsStillRecordingNeverLosesItsHeartRateToAnEarlierRide() throws {
        // Ride A is saved; ride B is still recording on iPhone when the Watch workout, which
        // began during A, ends.
        let earlier = F.ride(start: start, seconds: 900)
        let recordingStart = start.addingTimeInterval(960)
        let payload = WatchHeartRate(rideStart: recordingStart, trace: trace(from: start.addingTimeInterval(600), seconds: 1500))
        var rides = [earlier]
        let store = temporaryStore()
        XCTAssertEqual(HeartRateInbox.attach(payload, to: &rides, store: store), .wait)
        XCTAssertNil(rides[0].heartSummary)
        rides.append(F.ride(start: recordingStart, seconds: 1000))
        XCTAssertEqual(HeartRateInbox.attach(payload, to: &rides, store: store), .attached)
        XCTAssertNil(rides[0].heartSummary)
        XCTAssertNil(try store.loadHeartRate(earlier.id))
        XCTAssertNotNil(rides[1].heartSummary)
        XCTAssertNotNil(try store.loadHeartRate(rides[1].id))
    }

    @MainActor
    func testIPhoneDropsHeartRateWhenTheRiderTurnedItOff() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let ride = F.ride(start: .now.addingTimeInterval(-1200), seconds: 900)
        session.prefs.rides = [ride]
        var layout = WatchDashboard()
        layout.showsHeartRate = false
        session.prefs.watchLayout = layout
        // The Watch queued this before it heard about the change.
        session.receiveHeartRate(WatchHeartRate(rideStart: ride.start, trace: trace(from: ride.start, seconds: 900)),
                                 store: store)
        XCTAssertNil(session.prefs.rides[0].heartSummary)
        XCTAssertTrue(files(in: store).isEmpty, "No file, and nothing waits to attach later either")
    }

    @MainActor
    func testTurningHeartRateOffDeletesEveryFileAndSummaryButKeepsRoutesAndLogs() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let ride = F.ride(start: .now.addingTimeInterval(-1200), seconds: 900)
        session.prefs.rides = [ride]
        session.receiveHeartRate(WatchHeartRate(rideStart: ride.start, trace: trace(from: ride.start, seconds: 900)),
                                 store: store)
        XCTAssertNotNil(session.prefs.rides[0].heartSummary)
        XCTAssertNotNil(try store.loadHeartRate(ride.id))
        var route = RideRoute(rideID: ride.id, start: ride.start)
        route.points = (0..<20).map { F.point(Double($0) * 10, at: Double($0), start: ride.start) }
        try store.save(route)
        // One more payload waiting for a ride that isn't saved yet.
        let later = Date.now.addingTimeInterval(-100)
        var rides = session.prefs.rides
        var inbox = HeartRateInbox(store: store)
        inbox.receive(WatchHeartRate(rideStart: later, trace: trace(from: later, seconds: 60)), rides: &rides, at: .now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.heartRateInboxURL.path))

        session.forgetHeartRate(store: store)
        XCTAssertNil(session.prefs.rides[0].heartSummary)
        XCTAssertNil(try store.loadHeartRate(ride.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.heartRateInboxURL.path))
        XCTAssertNotNil(try store.load(ride.id), "The route stays")
        XCTAssertFalse(files(in: store).contains { $0.hasSuffix(RouteStore.heartRateSuffix) })
    }

    func testDeletingARideDeletesItsHeartRateButDeletingRoutesKeepsIt() throws {
        let store = temporaryStore()
        let ride = F.ride(start: start, seconds: 900)
        let other = F.ride(start: start.addingTimeInterval(3600), seconds: 900)
        try store.save(trace(from: ride.start, seconds: 900), for: ride.id)
        try store.save(trace(from: other.start, seconds: 900), for: other.id)
        var route = RideRoute(rideID: other.id, start: other.start)
        route.points = (0..<20).map { F.point(Double($0) * 10, at: Double($0), start: other.start) }
        try store.save(route)
        XCTAssertEqual(store.savedIDs(), [other.id], "Heart rate files aren't mistaken for routes")

        store.deleteAllRoutes()
        XCTAssertNotNil(try store.loadHeartRate(other.id), "Heart rate isn't location; \"Delete all routes\" keeps it")
        store.deleteRoute(ride.id)
        XCTAssertNotNil(try store.loadHeartRate(ride.id))
        store.delete(ride.id)
        XCTAssertNil(try store.loadHeartRate(ride.id), "Deleting the ride deletes its heart rate")
        XCTAssertNotNil(try store.loadHeartRate(other.id))
    }

    func testHeartRateFolderIsExcludedFromBackup() throws {
        let store = temporaryStore()
        let id = UUID()
        try store.save(trace(from: start, seconds: 60), for: id)
        try store.saveHeartRateInbox([WatchHeartRate(rideStart: nil, trace: trace(from: start, seconds: 60))])
        let folder = store.heartRateInboxURL.deletingLastPathComponent()
        for url in [folder, store.heartRateURL(for: id), store.heartRateInboxURL] {
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true,
                           url.lastPathComponent)
        }
    }

    func testAFailedFileWriteLeavesThePayloadWaitingAndTheRideUnchanged() throws {
        let store = try unwritableStore()
        let ride = F.ride(start: start, seconds: 900)
        var rides = [ride]
        let payload = WatchHeartRate(rideStart: ride.start, trace: trace(from: start, seconds: 900))
        XCTAssertEqual(HeartRateInbox.attach(payload, to: &rides, store: store), .wait)
        XCTAssertNil(rides[0].heartSummary, "No summary without its file")
    }

    func testHeartRateThatArrivesBeforeItsRideWaitsAndAttachesLater() throws {
        let store = temporaryStore()
        let ride = F.ride(start: start, seconds: 900)
        let payload = WatchHeartRate(rideStart: ride.start, trace: trace(from: start, seconds: 900))
        var inbox = HeartRateInbox(store: store)
        var rides: [Ride] = []
        XCTAssertFalse(inbox.receive(payload, rides: &rides, at: start.addingTimeInterval(1000)))
        XCTAssertEqual(HeartRateInbox(store: store).pending, [payload], "Kept across launches")
        rides = [ride]
        var relaunched = HeartRateInbox(store: store)
        XCTAssertTrue(relaunched.receive(nil, rides: &rides, at: start.addingTimeInterval(1100)))
        XCTAssertNotNil(rides[0].heartSummary)
        XCTAssertNotNil(try store.loadHeartRate(ride.id))
        XCTAssertTrue(relaunched.pending.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.heartRateInboxURL.path))
    }

    func testUnmatchedHeartRateExpiresAndTheInboxStaysSmall() throws {
        var inbox = HeartRateInbox(store: temporaryStore())
        var rides: [Ride] = []
        for hour in 0..<6 {
            let payload = WatchHeartRate(rideStart: nil, trace: trace(from: start.addingTimeInterval(Double(hour) * 3600), seconds: 60))
            inbox.receive(payload, rides: &rides, at: start.addingTimeInterval(6 * 3600))
        }
        XCTAssertEqual(inbox.pending.count, HeartRateInbox.capacity)
        inbox.receive(nil, rides: &rides, at: start.addingTimeInterval(3 * 86400))
        XCTAssertTrue(inbox.pending.isEmpty)
    }

    @MainActor
    func testSessionAttachesHeartRateToSavedRidesButNeverToTheDemo() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let ride = F.ride(start: .now.addingTimeInterval(-1200), seconds: 900)
        session.prefs.rides = [ride]
        let payload = WatchHeartRate(rideStart: ride.start, trace: trace(from: ride.start, seconds: 900))
        session.preview()
        session.receiveHeartRate(payload, store: store)
        XCTAssertTrue(session.prefs.rides.allSatisfy { $0.heartSummary == nil }, "Demo rides stay as they are")
        session.disconnect()
        XCTAssertNil(session.prefs.rides.first?.heartSummary)
        session.receiveHeartRate(nil, store: store)
        XCTAssertNotNil(session.prefs.rides.first?.heartSummary, "Waited through the demo, then attached")
        XCTAssertNotNil(try store.loadHeartRate(ride.id))
    }

    // MARK: Migration from readings saved in the ride

    /// A ride JSON as early test builds wrote it, with the readings inside.
    private func legacyRide(_ ride: Ride, trace: HeartRateTrace) throws -> Ride {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ride)) as? [String: Any])
        object["heartRate"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trace))
        return try JSONDecoder().decode(Ride.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @MainActor
    func testReadingsSavedInsideARideMoveToTheirFileAndLeaveTheRide() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let readings = trace(from: start, seconds: 900)
        let old = try legacyRide(F.ride(start: start, seconds: 900), trace: readings)
        XCTAssertEqual(old.heartRate, readings, "Old data still decodes")
        let plain = F.ride(start: start.addingTimeInterval(3600), seconds: 900)
        session.prefs.rides = [old, plain]
        defaults.set(Data("[]".utf8), forKey: HeartRateInbox.legacyKey)

        session.migrateHeartRate(store: store, defaults: defaults)
        XCTAssertNil(session.prefs.rides[0].heartRate, "Stripped from the ride blob")
        XCTAssertEqual(session.prefs.rides[0].heartSummary, HeartRateSummary(readings))
        XCTAssertEqual(try store.loadHeartRate(old.id), readings)
        XCTAssertNil(session.prefs.rides[1].heartSummary)
        XCTAssertNil(defaults.data(forKey: HeartRateInbox.legacyKey))
        let blob = try JSONEncoder().encode(session.prefs.rides[0])
        XCTAssertFalse(String(decoding: blob, as: UTF8.self).contains("\"heartRate\""))
        // Running again changes nothing.
        let before = session.prefs.rides
        session.migrateHeartRate(store: store, defaults: defaults)
        XCTAssertEqual(session.prefs.rides.map(\.heartSummary), before.map(\.heartSummary))
    }

    @MainActor
    func testMigrationKeepsTheReadingsInTheRideWhenTheFileCantBeWritten() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: defaults)
        let readings = trace(from: start, seconds: 900)
        session.prefs.rides = [try legacyRide(F.ride(start: start, seconds: 900), trace: readings)]
        session.migrateHeartRate(store: try unwritableStore(), defaults: defaults)
        XCTAssertEqual(session.prefs.rides[0].heartRate, readings, "Tried again next launch rather than lost")
        XCTAssertNil(session.prefs.rides[0].heartSummary)
    }

    @MainActor
    func testWaitingPayloadsFromTheOldDefaultsInboxMoveToTheFileInbox() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let waiting = WatchHeartRate(rideStart: start, trace: trace(from: start, seconds: 300))
        defaults.set(try JSONEncoder().encode([waiting]), forKey: HeartRateInbox.legacyKey)
        session.migrateHeartRate(store: store, defaults: defaults)
        XCTAssertEqual(HeartRateInbox(store: store).pending, [waiting])
        XCTAssertNil(defaults.data(forKey: HeartRateInbox.legacyKey))
        // With heart rate off, the old inbox is dropped and nothing is written.
        let other = temporaryStore()
        defaults.set(try JSONEncoder().encode([waiting]), forKey: HeartRateInbox.legacyKey)
        var layout = WatchDashboard()
        layout.showsHeartRate = false
        session.prefs.watchLayout = layout
        session.migrateHeartRate(store: other, defaults: defaults)
        XCTAssertTrue(files(in: other).isEmpty)
        XCTAssertNil(defaults.data(forKey: HeartRateInbox.legacyKey))
    }

    @MainActor
    func testMigrationWithHeartRateTurnedOffStripsTheReadingsWithoutWritingAFile() throws {
        let (defaults, suite) = try defaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = temporaryStore()
        let session = BoardSession(defaults: defaults)
        let old = try legacyRide(F.ride(start: start, seconds: 900), trace: trace(from: start, seconds: 900))
        session.prefs.rides = [old]
        var layout = WatchDashboard()
        layout.showsHeartRate = false
        session.prefs.watchLayout = layout
        session.migrateHeartRate(store: store, defaults: defaults)
        XCTAssertNil(session.prefs.rides[0].heartRate)
        XCTAssertNil(session.prefs.rides[0].heartSummary)
        XCTAssertTrue(files(in: store).isEmpty)
    }

    // MARK: Alignment and insight

    func testReadingsAlignToTheNearestGPSFixAndPeaksCarryTheSpeedBeforeThem() throws {
        let points = route(seconds: 600) { (300..<330).contains($0) ? 21 : 11 }
        let heart = try XCTUnwrap(RideHeartRate(
            trace: trace(from: start, seconds: 600) { (320..<325).contains($0) ? 152 : 118 },
            rideStart: start, route: points, along: points.indices.map { Double($0) * 5 }))
        XCTAssertEqual(heart.maximum, 152)
        XCTAssertTrue(heart.mapped)
        XCTAssertTrue(heart.points.allSatisfy { $0.coordinate != nil })
        let peak = try XCTUnwrap(heart.peaks.first)
        XCTAssertEqual(peak.bpm, 152)
        XCTAssertEqual(peak.mph ?? 0, 21, accuracy: 0.01, "Top speed in the half minute before the peak")
        XCTAssertEqual(heart.peaks.count, 1, "One spike, so one marker")
        XCTAssertEqual(heart.insight(Preferences()), "Heart rate peaked at 152 bpm right after 21 mph, 1.0 mi in.")
        var metric = Preferences()
        metric.metric = true
        XCTAssertEqual(heart.insight(metric), "Heart rate peaked at 152 bpm right after 34 km/h, 1.6 km in.")
        XCTAssertTrue(heart.summary(Preferences()).hasPrefix("Average"))
    }

    func testReadingsFarFromAnyFixStayOffTheMap() {
        // GPS for the first two minutes only.
        let points = route(seconds: 120)
        let heart = RideHeartRate(trace: trace(from: start, seconds: 600), rideStart: start, route: points,
                                  along: points.indices.map { Double($0) * 5 })
        let placed = heart?.points.filter { $0.coordinate != nil } ?? []
        XCTAssertTrue(placed.allSatisfy { $0.time <= start.addingTimeInterval(120 + RideHeartRate.alignment) })
        XCTAssertLessThan(placed.count, heart?.points.count ?? 0)
        XCTAssertEqual(RideHeartRate.nearest(start.addingTimeInterval(140), in: points.map(\.time)), nil)
        XCTAssertEqual(RideHeartRate.nearest(start.addingTimeInterval(130), in: points.map(\.time)), 120)
    }

    func testWithoutARouteTheInsightUsesTimeAndTheMapLayerIsHidden() throws {
        let ride = F.ride(start: start, seconds: 1200)
        let analysis = RideAnalysis(ride: ride, route: nil,
                                    heartRate: trace(from: start, seconds: 1200) { $0 == 840 ? 160 : 120 })
        let heart = try XCTUnwrap(analysis.heart)
        XCTAssertFalse(heart.mapped)
        XCTAssertEqual(heart.insight(Preferences()), "Heart rate peaked at 160 bpm, 14 min in.")
        XCTAssertFalse(RouteMetric.available(analysis).contains(.heartRate))
    }

    func testNoWatchMeansNoHeartRateAnywhere() {
        let ride = F.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        let analysis = RideAnalysis(ride: ride, route: DemoRoute.make(for: ride), log: DemoRoute.log(for: ride))
        XCTAssertNil(analysis.heart)
        XCTAssertEqual(RouteMetric.available(analysis), [.energy, .speed, .elevation])
        XCTAssertTrue(analysis.segments.allSatisfy { $0.heartRate == nil })
    }

    func testDemoRideColorsTheRouteByHeartRateWithAPeakAfterTheBurst() throws {
        let ride = F.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        let analysis = RideAnalysis(ride: ride, route: DemoRoute.make(for: ride), log: DemoRoute.log(for: ride),
                                    heartRate: DemoRoute.heartRate(for: ride))
        let heart = try XCTUnwrap(analysis.heart)
        XCTAssertTrue(RouteMetric.available(analysis).contains(.heartRate))
        XCTAssertGreaterThan(analysis.segments.compactMap(\.heartRate).count, analysis.segments.count / 2)
        let peak = try XCTUnwrap(heart.peaks.first)
        XCTAssertGreaterThan(peak.minutes, 1300 * 0.8 / 60, "The adrenaline peak follows the burst")
        XCTAssertNotNil(peak.coordinate)
        let scale = RouteScale(.heartRate, analysis: analysis)
        XCTAssertGreaterThan(scale.high, scale.low)
    }

    func testEveryPeakMarkerLiesInsideTheHeartRateLegend() throws {
        // An earlier map clipped the scale to the 5th–95th percentile of segment averages,
        // so the legend read "106 bpm — 115 bpm" beside a 136 bpm peak marker.
        let ride = F.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        let analysis = RideAnalysis(ride: ride, route: DemoRoute.make(for: ride), log: DemoRoute.log(for: ride),
                                    heartRate: DemoRoute.heartRate(for: ride))
        let heart = try XCTUnwrap(analysis.heart)
        XCTAssertFalse(heart.peaks.isEmpty)
        let clipped = RouteScale(.heartRate, segments: analysis.segments)
        XCTAssertLessThan(clipped.high, Double(heart.maximum), "The old scale really did leave the peak outside")
        let scale = RouteScale(.heartRate, analysis: analysis)
        XCTAssertEqual(scale.low, Double(heart.minimum))
        XCTAssertEqual(scale.high, Double(heart.maximum))
        for peak in heart.peaks {
            XCTAssertTrue((scale.low...scale.high).contains(Double(peak.bpm)), "\(peak.bpm) bpm outside the legend")
        }
        XCTAssertEqual(scale.fraction(Double(try XCTUnwrap(heart.peaks.first).bpm)), 1, "The top peak is the hot end")
        for segment in analysis.segments {
            if let bpm = segment.heartRate { XCTAssertTrue((scale.low...scale.high).contains(bpm)) }
        }
        // Other metrics keep their trimmed scale.
        let speed = RouteScale(.speed, analysis: analysis)
        let trimmed = RouteScale(.speed, segments: analysis.segments)
        XCTAssertEqual(speed.low, trimmed.low)
        XCTAssertEqual(speed.high, trimmed.high)
    }

    func testPartialHeartRateLeavesTheRestOfTheRouteGray() throws {
        let ride = F.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        // The Watch workout ended halfway, or Coast on the Watch relaunched.
        let analysis = RideAnalysis(ride: ride, route: DemoRoute.make(for: ride),
                                    heartRate: trace(from: ride.start, seconds: 600))
        XCTAssertNotNil(analysis.heart)
        let colored = analysis.segments.filter { $0.heartRate != nil }
        XCTAssertFalse(colored.isEmpty)
        XCTAssertLessThan(colored.count, analysis.segments.count)
        XCTAssertNil(RouteMetric.heartRate.value(try XCTUnwrap(analysis.segments.last)))
    }

    // MARK: Watch layout

    /// Full display sizes in points, smallest supported to largest.
    static let watches: [(String, CGSize)] = [
        ("40 mm", CGSize(width: 162, height: 197)), ("41 mm", CGSize(width: 176, height: 215)),
        ("42 mm", CGSize(width: 187, height: 223)), ("44 mm", CGSize(width: 184, height: 224)),
        ("45 mm", CGSize(width: 198, height: 242)), ("46 mm", CGSize(width: 208, height: 248)),
        ("49 mm Ultra 2", CGSize(width: 205, height: 251)), ("49 mm Ultra 3", CGSize(width: 211, height: 257)),
    ]

    func testSpeedFaceFillsTheWidthClearsTheClockAndKeepsTheFooterOnScreen() {
        for (name, display) in Self.watches {
            let layout = WatchFaceLayout(display: display)
            XCTAssertGreaterThanOrEqual(layout.diameter, display.width - 2 * WatchFaceLayout.margin - 1, name)
            XCTAssertTrue(layout.clears(WatchFaceLayout.clock(display: display)), name)
            XCTAssertGreaterThanOrEqual(layout.center.y - layout.diameter / 2, 0, name)
            XCTAssertLessThanOrEqual(layout.footerY + layout.diameter * WatchFaceLayout.footerHalfHeight,
                                     display.height - WatchFaceLayout.bottomMargin, name)
            XCTAssertEqual(layout.center.x, display.width / 2, name)
        }
    }

    func testSpeedFaceSitsHigherOnTheUltraThanCentringBelowTheClockDid() {
        // An earlier layout centred the gauge below the paged view's 56 pt top inset (measured on a 49 mm
        // Ultra 3 simulator), with the bottom inset ignored.
        let display = CGSize(width: 211, height: 257)
        let old = 56 + (display.height - 56) / 2
        let layout = WatchFaceLayout(display: display)
        XCTAssertLessThan(layout.center.y, old - 15)
        XCTAssertLessThan(layout.center.y, display.height * 0.55)
    }
}
