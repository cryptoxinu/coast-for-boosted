import CryptoKit
import UserNotifications
import XCTest
@testable import Coast

/// Serves the timetable server's paths from a table the test fills in.
final class TimetableRelayStub: URLProtocol {
    struct Reply: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Sends this many bytes, then fails as a dropped connection would.
        var dropAfter: Int?
        var error: URLError.Code?
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var headers: [String: [String: String]] = [:]

    static func reset() { lock.withLock { replies = [:]; counts = [:]; headers = [:] } }
    static func set(_ path: String, _ reply: Reply) { lock.withLock { replies[path] = reply } }
    static func count(_ path: String) -> Int { lock.withLock { counts[path] ?? 0 } }
    static func header(_ path: String, _ name: String) -> String? { lock.withLock { headers[path]?[name] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let reply = Self.lock.withLock { () -> Reply in
            Self.counts[path, default: 0] += 1
            Self.headers[path] = request.allHTTPHeaderFields ?? [:]
            return Self.replies[path] ?? Reply(status: 404)
        }
        if let error = reply.error { return client!.urlProtocol(self, didFailWithError: URLError(error)) }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let drop = reply.dropAfter {
            client?.urlProtocol(self, didLoad: reply.body.prefix(drop))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The store keeps a valid generation through every failure.
final class TimetableStoreTests: XCTestCase {
    typealias F = TransitFixtures
    typealias W = TimetableWriter

    private final class Record: @unchecked Sendable {
        private let lock = NSLock()
        private var configurations: [URLSessionConfiguration] = []
        private var writes: [(URL, Bool)] = []
        func add(_ configuration: URLSessionConfiguration) { lock.withLock { configurations.append(configuration) } }
        func wrote(_ url: URL, main: Bool) { lock.withLock { writes.append((url, main)) } }
        var constrained: [Bool] { lock.withLock { configurations.map(\.allowsConstrainedNetworkAccess) } }
        var mainWrites: Int { lock.withLock { writes.filter(\.1).count } }
        var writeCount: Int { lock.withLock { writes.count } }
    }

    private var root: URL!
    private var record: Record!
    private let server = URL(string: "https://timetable.example")!
    private let now = TransitFixtures.at(20261218, "12:00")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "timetable-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "bundle"), withIntermediateDirectories: true)
        try W.deflate(F.three().data()).write(to: root.appending(path: "bundle/subway.ctt.z"))
        try W.deflate(F.b46().data()).write(to: root.appending(path: "bundle/bus.ctt.z"))
        record = Record()
        TimetableRelayStub.reset()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        TimetableRelayStub.reset()
    }

    private func store(fail: (@Sendable (URL) -> Bool)? = nil) -> TimetableStore {
        let root = root!, record = record!
        return TimetableStore(environment: .init(
            directory: root.appending(path: "store"),
            bundled: { [.subway: root.appending(path: "bundle/subway.ctt.z"), .bus: root.appending(path: "bundle/bus.ctt.z")] },
            session: { configuration in
                record.add(configuration)
                configuration.protocolClasses = [TimetableRelayStub.self]
                return URLSession(configuration: configuration)
            },
            write: { data, url in
                record.wrote(url, main: Thread.isMainThread)
                if fail?(url) == true { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url)
            }))
    }

    private static func sha(_ data: Data) -> String { TimetableStore.hex(SHA256.hash(data: data)) }

    /// Publishes parts on the stub server with a manifest, as the timetable compiler does.
    @discardableResult
    /// `substitute` serves another valid part under this part's digest, with sizes that match what is served.
    private func publish(_ parts: [(TransitPart, W)], schema: Int = 1, substitute: W? = nil, tamper: ((inout Data) -> Void)? = nil,
                         reply: ((inout TimetableRelayStub.Reply) -> Void)? = nil) -> [String] {
        var entries: [String] = [], shas: [String] = []
        for (part, writer) in parts {
            let sha = Self.sha(W.deflate(writer.data()))
            let raw = (substitute ?? writer).data(), compressed = W.deflate(raw)
            var served = compressed
            tamper?(&served)
            var answer = TimetableRelayStub.Reply(body: served)
            reply?(&answer)
            TimetableRelayStub.set("/v1/timetable/parts/\(sha).ctt.z", answer)
            entries.append("""
            {"part":"\(part.rawValue)","format":1,"path":"parts/\(sha).ctt.z","sha256":"\(sha)","bytes":\(compressed.count),\
            "rawBytes":\(raw.count),"compression":"deflate-raw","validFrom":\(writer.validFrom),"validThrough":\(writer.validThrough),\
            "plannedThrough":\(writer.plannedThrough),"sources":[]}
            """)
            shas.append(sha)
        }
        let manifest = #"{"schema":\#(schema),"generation":"g1","created":"2026-12-18T17:00:00Z","parts":[\#(entries.joined(separator: ","))]}"#
        TimetableRelayStub.set("/v1/timetable/manifest.json", .init(headers: ["ETag": "\"g1\""], body: Data(manifest.utf8)))
        return shas
    }

    /// A subway part with the same dates as the bundled one and different trips.
    private func newSubway(_ extra: Int = 1) -> W {
        var writer = F.three()
        for index in 0..<extra {
            writer.patterns[0].trips.append(W.trip(W.seconds("23:00") + index * 60, gaps: [120, 150], headsign: "New Lots Av", service: 0))
        }
        return writer
    }

    private func generation(_ store: TimetableStore, _ part: TransitPart) async -> String? {
        await store.timetables(at: now).first { $0.part == part }?.generation
    }

    private var bundledSubway: String { String(Self.sha(W.deflate(F.three().data())).prefix(12)) }

    // MARK: Success

    func testNewPartIsVerifiedAndActivated() async throws {
        let store = store()
        let bundled = await generation(store, .subway)
        XCTAssertEqual(bundled, bundledSubway)
        let sha = publish([(.subway, newSubway())])[0]
        let activated = await store.refreshIfDue(base: server, at: now)
        XCTAssertTrue(activated)
        let subway = await generation(store, .subway)
        XCTAssertEqual(subway, String(sha.prefix(12)))
        let bus = await generation(store, .bus)
        XCTAssertEqual(bus, String(Self.sha(W.deflate(F.b46().data())).prefix(12)), "Bus stays bundled")
        let active = try JSONDecoder().decode(TimetableActive.self, from: Data(contentsOf: root.appending(path: "store/active.json")))
        XCTAssertEqual(active.subway, sha)
        XCTAssertEqual(active.etag, "\"g1\"")
        let directory = try root.appending(path: "store").resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(directory.isExcludedFromBackup, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "store/\(sha).ctt").path))
        let due = await store.isDue(at: now + 3600)
        XCTAssertFalse(due, "Checked")
        XCTAssertEqual(record.mainWrites, 0, "Activation never writes on the main thread")
        // The next check sends the ETag and a 304 is a complete check.
        TimetableRelayStub.set("/v1/timetable/manifest.json", .init(status: 304))
        let again = await store.refreshIfDue(base: server, at: now + 25 * 3600)
        XCTAssertFalse(again)
        XCTAssertEqual(TimetableRelayStub.header("/v1/timetable/manifest.json", "If-None-Match"), "\"g1\"")
        let dueAfter304 = await store.isDue(at: now + 26 * 3600)
        XCTAssertFalse(dueAfter304)
    }

    func testSameExpiryCorrectionIsActivated() async throws {
        let store = store()
        let first = publish([(.subway, newSubway(1))])[0]
        _ = await store.refreshIfDue(base: server, at: now)
        let second = publish([(.subway, newSubway(2))])[0]
        let activated = await store.refreshIfDue(base: server, at: now + 25 * 3600)
        XCTAssertTrue(activated, "Same dates, new digest: a correction")
        let current = await generation(store, .subway)
        XCTAssertEqual(current, String(second.prefix(12)))
        let active = try JSONDecoder().decode(TimetableActive.self, from: Data(contentsOf: root.appending(path: "store/active.json")))
        XCTAssertEqual(active.previous?["subway"], first)
    }

    // MARK: Failures keep a valid generation

    private func assertRefused(_ store: TimetableStore, file: StaticString = #filePath, line: UInt = #line) async {
        let activated = await store.refreshIfDue(base: server, at: now)
        XCTAssertFalse(activated, file: file, line: line)
        let subway = await generation(store, .subway)
        XCTAssertEqual(subway, bundledSubway, "The bundled generation stays", file: file, line: line)
        let waiting = await store.isDue(at: now + 60)
        XCTAssertFalse(waiting, "A failed check backs off", file: file, line: line)
        let due = await store.isDue(at: now + TimetableStore.retry)
        XCTAssertTrue(due, "A failed check isn't counted as a check, so it's retried after the backoff", file: file, line: line)
    }

    func testCorruptPartIsRefused() async {
        var corrupt = newSubway()
        corrupt.patterns[0].stops[1] = 40
        publish([(.subway, corrupt)])
        await assertRefused(store())
    }

    func testUnsupportedSchemaIsRefused() async {
        publish([(.subway, newSubway())], schema: 2)
        await assertRefused(store())
    }

    func testDigestMismatchIsRefused() async {
        publish([(.subway, newSubway())], tamper: { $0[$0.count / 2] ^= 0xFF })
        await assertRefused(store())
        // A well-formed part that isn't the one the manifest names is refused too.
        publish([(.subway, newSubway(1))], substitute: newSubway(2))
        await assertRefused(store())
    }

    func testInterruptedDownloadIsRefused() async {
        publish([(.subway, newSubway())], reply: { $0.dropAfter = 50 })
        await assertRefused(store())
        XCTAssertFalse((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "store").path))?.contains { $0.hasSuffix(".tmp") } ?? false)
    }

    func testOversizedDownloadIsAbandoned() async {
        publish([(.subway, newSubway())], tamper: { $0 += Data(count: 4096) })
        await assertRefused(store())
    }

    func testLowDiskLeavesTheActiveGeneration() async {
        publish([(.subway, newSubway())])
        await assertRefused(store { $0.lastPathComponent.hasSuffix(".ctt.tmp") })
        XCTAssertGreaterThan(record.writeCount, 0, "The write was attempted")
    }

    func testFutureOnlyPartIsRefused() async {
        var future = W(part: .subway, firstDay: 20261225, dayCount: 20)
        future.stop("239", "Franklin Av", F.franklin.lat, F.franklin.lon)
        future.stop("250", "Crown Hts-Utica Av", 40.668897, -73.932942)
        let route = future.route("3"), days = future.service([20261225])
        future.patterns.append(W.Pattern(route: route, stops: [0, 1], headsign: "New Lots Av", trips: [
            W.trip(W.seconds("08:00"), gaps: [300], headsign: "New Lots Av", service: days),
        ]))
        publish([(.subway, future)])
        await assertRefused(store())
    }

    func testEvictedFileFallsBackToPreviousThenBundled() async throws {
        let first = publish([(.subway, newSubway(1))])[0]
        _ = await store().refreshIfDue(base: server, at: now)
        let second = publish([(.subway, newSubway(2))])[0]
        _ = await store().refreshIfDue(base: server, at: now + 25 * 3600)
        let newest = await generation(store(), .subway)
        XCTAssertEqual(newest, String(second.prefix(12)))
        // The system or the user removed the newest file: the next launch uses the previous one, then the bundle.
        try FileManager.default.removeItem(at: root.appending(path: "store/\(second).ctt"))
        let previous = await generation(store(), .subway)
        XCTAssertEqual(previous, String(first.prefix(12)))
        try FileManager.default.removeItem(at: root.appending(path: "store/\(first).ctt"))
        let bundled = await generation(store(), .subway)
        XCTAssertEqual(bundled, bundledSubway)
    }

    func testOldGenerationsAreDeletedAtLaunch() async throws {
        var published: [String] = []
        for (index, extra) in [1, 2, 3].enumerated() {
            published.append(publish([(.subway, newSubway(extra))])[0])
            _ = await store().refreshIfDue(base: server, at: now + Double(index) * 25 * 3600)
        }
        _ = await store().timetables(at: now)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "store").path)
        XCTAssertFalse(names.contains("\(published[0]).ctt"), "Two generations back is gone")
        XCTAssertTrue(names.contains("\(published[1]).ctt"))
        XCTAssertTrue(names.contains("\(published[2]).ctt"))
    }

    func testConcurrentRefreshesCoalesce() async {
        publish([(.subway, newSubway())])
        let store = store(), server = server, now = now
        async let first = store.refreshIfDue(base: server, at: now)
        async let second = store.refreshIfDue(base: server, at: now)
        let results = await [first, second]
        XCTAssertEqual(results, [true, true], "Both callers get the one answer")
        XCTAssertEqual(TimetableRelayStub.count("/v1/timetable/manifest.json"), 1)
    }

    func testLowDataModeIsRespectedUntilAPartRunsOut() async throws {
        publish([(.subway, newSubway())], reply: { $0.error = .notConnectedToInternet })
        await assertRefused(store())
        XCTAssertEqual(record.constrained, [false], "Low Data Mode is respected while every part has time left")
        // A bus part ending in two days may use a constrained network.
        try W.deflate(F.b46(validThrough: 20261220).data()).write(to: root.appending(path: "bundle/bus.ctt.z"))
        _ = await store().refreshIfDue(base: server, at: now + TimetableStore.retry)
        XCTAssertEqual(record.constrained.last, true)
    }

    func testDueRules() async throws {
        let store = store()
        let initiallyDue = await store.isDue(at: now)
        XCTAssertTrue(initiallyDue)
        publish([(.subway, newSubway())])
        _ = await store.refreshIfDue(base: server, at: now)
        let after13Hours = await store.isDue(at: now + 13 * 3600)
        XCTAssertFalse(after13Hours, "Daily while planned changes and parts have time left")
        let after25Hours = await store.isDue(at: now + 25 * 3600)
        XCTAssertTrue(after25Hours)
        // Planned changes ending tomorrow make it due after 12 hours.
        var short = newSubway(3)
        short.plannedThrough = 20261219
        publish([(.subway, short)])
        _ = await store.refreshIfDue(base: server, at: now + 25 * 3600)
        let soon = await store.isDue(at: now + 38 * 3600)
        XCTAssertTrue(soon)
    }

    func testActivePartWhoseFileIsGoneIsFetchedAgain() async throws {
        let sha = publish([(.subway, newSubway())])[0]
        _ = await store().refreshIfDue(base: server, at: now)
        try FileManager.default.removeItem(at: root.appending(path: "store/\(sha).ctt"))
        // Same manifest, same digest, and the server would answer 304 to the stored ETag.
        let store = store()
        let fallback = await generation(store, .subway)
        XCTAssertEqual(fallback, bundledSubway)
        let activated = await store.refreshIfDue(base: server, at: now + 25 * 3600)
        XCTAssertTrue(activated, "The missing file is downloaded again (review finding 3)")
        XCTAssertNil(TimetableRelayStub.header("/v1/timetable/manifest.json", "If-None-Match"), "No ETag while a part is missing")
        let restored = await generation(store, .subway)
        XCTAssertEqual(restored, String(sha.prefix(12)))
    }

    func testUnreadableStateKeepsTheDownloadedParts() async throws {
        let sha = publish([(.subway, newSubway())])[0]
        _ = await store().refreshIfDue(base: server, at: now)
        let active = root.appending(path: "store/active.json")
        try FileManager.default.removeItem(at: active)
        // A file that can't be read, as before the first unlock: here a directory in its place.
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: false)
        let store = store()
        _ = await store.timetables(at: now)
        let refreshed = await store.refreshIfDue(base: server, at: now + 25 * 3600)
        XCTAssertFalse(refreshed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "store/\(sha).ctt").path), "Nothing is deleted")
    }

    func testAClockThatRanAheadDoesNotStopChecks() async throws {
        publish([(.subway, newSubway())])
        _ = await store().refreshIfDue(base: server, at: now + 30 * 24 * 3600)
        TimetableRelayStub.set("/v1/timetable/manifest.json", .init(error: .cannotConnectToHost))
        _ = await store().refreshIfDue(base: server, at: now + 40 * 24 * 3600)
        let due = await store().isDue(at: now)
        XCTAssertTrue(due, "A check stamped in the future counts as stale")
    }

    func testUnreachableServerKeepsTheTimetableAndPlansNormally() async throws {
        let store = store()
        TimetableRelayStub.set("/v1/timetable/manifest.json", .init(error: .cannotConnectToHost))
        let before = await generation(store, .subway)
        let activated = await store.refreshIfDue(base: server, at: now)
        XCTAssertFalse(activated)
        let after = await generation(store, .subway)
        XCTAssertEqual(after, before, "The last good timetable stays")
        let date = F.at(20261218, "07:55")
        let parts = await store.timetables(at: date)
        let map = try XCTUnwrap(TransitMap(parts: parts, at: date))
        var query = TransitQuery(from: F.franklin, to: F.kingsPlaza, date: date, skating: false, hops: false, mph: 3, reach: 0.2)
        query.maxRides = 3
        XCTAssertEqual(map.find(query)?.rides.map(\.line), ["3", "B46"], "Plans as before")
        let ends = await store.ends()
        XCTAssertNil(ScheduleWarning.check(ends, now: now), "Nothing to show while the parts have weeks left")
    }

    func testFailedChecksBackOffThenRetry() async {
        let store = store()
        TimetableRelayStub.set("/v1/timetable/manifest.json", .init(error: .cannotConnectToHost))
        var at = now
        for (failure, wait) in [(1, 30), (2, 60), (3, 120)] {
            _ = await store.refreshIfDue(base: server, at: at)
            XCTAssertEqual(TimetableRelayStub.count("/v1/timetable/manifest.json"), failure)
            let early = await store.isDue(at: at + Double(wait - 1) * 60)
            XCTAssertFalse(early, "Failure \(failure) waits \(wait) minutes")
            _ = await store.refreshIfDue(base: server, at: at + Double(wait - 1) * 60)
            XCTAssertEqual(TimetableRelayStub.count("/v1/timetable/manifest.json"), failure, "No request while backing off")
            at += Double(wait) * 60
        }
        for _ in 0..<10 { _ = await store.refreshIfDue(base: server, at: at); at += 13 * 3600 }
        let capped = await store.isDue(at: at - 13 * 3600 + 12 * 3600)
        XCTAssertTrue(capped, "Never more than 12 hours between tries")
        // The server comes back: the next check succeeds and the backoff is cleared.
        publish([(.subway, newSubway())])
        let activated = await store.refreshIfDue(base: server, at: at)
        XCTAssertTrue(activated)
        let soon = await store.isDue(at: at + 3600)
        XCTAssertFalse(soon, "Back to the daily check")
    }

    func testActivationIsQuick() async throws {
        publish([(.subway, F.random(seed: 3))])
        let store = store(), clock = ContinuousClock()
        let elapsed = await clock.measure { _ = await store.refreshIfDue(base: server, at: now) }
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(record.mainWrites, 0)
    }
}

/// The S7 warning, now fed by the timetable parts' last days.
final class ScheduleWarningTests: XCTestCase {
    private func at(_ text: String) -> Date { ScheduleWarning.day(text)!.addingTimeInterval(12 * 3600) }

    func testQuietUntilAWeekBeforeTheFirstScheduleEnds() {
        let ends: [TransitPart: ServiceDay] = [.subway: ServiceDay(value: 20270515), .bus: ServiceDay(value: 20270102)]
        XCTAssertNil(ScheduleWarning.check(ends, now: at("20261225")), "Eight days out")
        let soon = ScheduleWarning.check(ends, now: at("20261226"))
        XCTAssertEqual(soon?.modes.map(\.line), ["Bus"])
        XCTAssertEqual(soon?.modes.map(\.ended), [false])
        XCTAssertEqual(soon?.text, "Bus schedule ends Jan 2. Time for the schedule update.")
        XCTAssertEqual(ScheduleWarning.check(ends, now: at("20270102"))?.modes.map(\.ended), [false], "The last day is still covered")
        let late = ScheduleWarning.check(ends, now: at("20270103"))
        XCTAssertEqual(late?.modes.map(\.ended), [true])
        XCTAssertEqual(late?.text, "Bus schedule ended Jan 2. Plan's bus times are out of date until it's updated.")
    }

    func testAnUpdatedScheduleClearsTheWarning() {
        XCTAssertNil(ScheduleWarning.check([.subway: ServiceDay(value: 20270515), .bus: ServiceDay(value: 20270130)], now: at("20261230")))
        XCTAssertNil(ScheduleWarning.check([:], now: at("20261230")))
        XCTAssertNil(ScheduleWarning.day("2027-01-02"))
    }

    /// Rides L7: the schedule's days are New York's, so its 9 AM reminder is too, wherever the phone is.
    func testTheReminderIsNineInTheMorningInNewYork() throws {
        let ends: [TransitPart: ServiceDay] = [.subway: ServiceDay(value: 20990110), .bus: ServiceDay(value: 20990301)]
        let request = try XCTUnwrap(ScheduleWarning.reminders(ends, now: at("20990101")).first)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(trigger.dateComponents.timeZone, TimeZone(identifier: "America/New_York"))
        XCTAssertEqual([trigger.dateComponents.month, trigger.dateComponents.day, trigger.dateComponents.hour], [1, 7, 9])
        XCTAssertEqual(trigger.repeats, false)
        XCTAssertEqual(request.content.body, "Subway schedule ends Jan 10. Time for the schedule update.")
        XCTAssertEqual(ScheduleWarning.reminders(ends, now: at("20990107")).map(\.identifier), ["schedule-ends-20990301"],
                       "Past 9 AM on the subway's day. The bus reminder is still ahead")
    }

    // MARK: Both modes and their reminders

    /// Stands in for the notification center: pending requests by identifier, and what was removed.
    private final class Center: @unchecked Sendable {
        private let lock = NSLock()
        private var isAllowed: Bool
        private var requests: [String: UNNotificationRequest]
        private var removals: [String] = []
        init(allowed: Bool = true, pending: [String] = []) {
            isAllowed = allowed
            requests = Dictionary(uniqueKeysWithValues: pending.map { ($0, UNNotificationRequest(identifier: $0, content: .init(), trigger: nil)) })
        }
        var pending: [String: UNNotificationRequest] { lock.withLock { requests } }
        var removed: [String] { lock.withLock { removals } }
        var center: ReminderCenter {
            ReminderCenter(allowed: { self.lock.withLock { self.isAllowed } },
                           pending: { self.lock.withLock { Array(self.requests.keys) } },
                           remove: { ids in self.lock.withLock { self.removals += ids; ids.forEach { self.requests[$0] = nil } } },
                           add: { request in self.lock.withLock { self.requests[request.identifier] = request } })
        }
    }

    /// The timetable the status reads, and whether a newer one is out.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var current: [TransitPart: ServiceDay], newer: [TransitPart: ServiceDay]?, checks = 0
        init(_ ends: [TransitPart: ServiceDay]) { current = ends }
        func publish(_ ends: [TransitPart: ServiceDay]) { lock.withLock { newer = ends } }
        var refreshes: Int { lock.withLock { checks } }
        func ends() -> [TransitPart: ServiceDay] { lock.withLock { current } }
        /// Activates the newer timetable when there is one, as `TransitMap.refreshIfDue` does. Offline otherwise.
        func refresh() -> Bool {
            let activated: Bool = lock.withLock {
                checks += 1
                guard let newer else { return false }
                (current, self.newer) = (newer, nil)
                return true
            }
            if activated { TimetableStore.noteActivation() }
            return activated
        }
    }

    @MainActor private func status(_ server: Server, _ center: Center) -> ScheduleStatus {
        // A new activation count, so no earlier test's cached end dates are read.
        TimetableStore.noteActivation()
        return ScheduleStatus(ends: { server.ends() }, refresh: { server.refresh() }, center: center.center)
    }

    private func trigger(_ request: UNNotificationRequest?) -> [Int?] {
        let parts = (request?.trigger as? UNCalendarNotificationTrigger)?.dateComponents
        XCTAssertEqual(parts?.timeZone, TimeZone(identifier: "America/New_York"))
        return [parts?.month, parts?.day, parts?.hour]
    }

    private let busFirst: [TransitPart: ServiceDay] = [.bus: ServiceDay(value: 20270102), .subway: ServiceDay(value: 20270110)]

    func testAnEndedScheduleDoesNotHideTheNextOne() {
        // The audit's example: on January 4 the bus part has ended and the subway part ends in six days.
        let warning = ScheduleWarning.check(busFirst, now: at("20270104"))
        XCTAssertEqual(warning?.text, "Bus schedule ended Jan 2. Subway schedule ends Jan 10. Plan's bus times are out of date until it's updated.")
    }

    @MainActor
    func testStaggeredEndsEachGetTheirOwnReminder() async {
        let center = Center(), server = Server(busFirst), status = status(server, center)
        await status.check(now: at("20261220"))
        XCTAssertNil(status.warning, "Thirteen days out")
        XCTAssertEqual(Set(center.pending.keys), ["schedule-ends-20270102", "schedule-ends-20270110"])
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270102"]), [12, 30, 9])
        XCTAssertEqual(center.pending["schedule-ends-20270102"]?.content.body, "Bus schedule ends Jan 2. Time for the schedule update.")
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270110"]), [1, 7, 9])
        XCTAssertEqual(center.pending["schedule-ends-20270110"]?.content.body, "Subway schedule ends Jan 10. Time for the schedule update.")
        // January 4: the bus reminder has gone off. The subway one is still due on the 7th.
        await status.check(now: at("20270104"))
        XCTAssertEqual(Set(center.pending.keys), ["schedule-ends-20270110"])
        XCTAssertEqual(center.removed, ["schedule-ends-20270102"], "A wanted reminder is never removed: removal runs later, on another thread")
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270110"]), [1, 7, 9])
        XCTAssertEqual(status.warning?.text, "Bus schedule ended Jan 2. Subway schedule ends Jan 10. Plan's bus times are out of date until it's updated.")
    }

    func testEveryMixOfEndedAndPendingReads() {
        let ends: [TransitPart: ServiceDay] = [.bus: ServiceDay(value: 20270102), .subway: ServiceDay(value: 20270105)]
        XCTAssertEqual(ScheduleWarning.check(ends, now: at("20261230"))?.text,
                       "Bus schedule ends Jan 2. Subway schedule ends Jan 5. Time for the schedule update.")
        XCTAssertEqual(ScheduleWarning.check(ends, now: at("20270107"))?.text,
                       "Bus schedule ended Jan 2. Subway schedule ended Jan 5. Plan's bus and subway times are out of date until they're updated.")
    }

    /// The days are New York's, so a phone set to Pacific time still reads Jan 10, not Jan 9. The test process can't
    /// move the zone `Date.FormatStyle` reads, so this checks the format's own zone and that the texts use it.
    func testTheDayIsReadInNewYork() throws {
        XCTAssertEqual(ScheduleWarning.dayFormat.timeZone, TimeZone(identifier: "America/New_York"))
        let pacific = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let last = try XCTUnwrap(ScheduleWarning.day("20270110"))
        XCTAssertEqual(last.formatted(Date.FormatStyle(timeZone: pacific).month(.abbreviated).day()), "Jan 9", "What Pacific time would say")
        XCTAssertEqual(last.formatted(ScheduleWarning.dayFormat), "Jan 10")
        XCTAssertEqual(ScheduleWarning.reminders(busFirst, now: at("20261220")).map(\.content.body),
                       ["Bus schedule ends Jan 2. Time for the schedule update.", "Subway schedule ends Jan 10. Time for the schedule update."])
    }

    /// Clocks go forward on Sunday 14 March 2027, the reminder day for a part ending Wednesday the 17th.
    func testTheReminderIsNineOnTheDayTheClocksChange() throws {
        let ends: [TransitPart: ServiceDay] = [.subway: ServiceDay(value: 20270317), .bus: ServiceDay(value: 20271110)]
        let requests = ScheduleWarning.reminders(ends, now: at("20270301"))
        XCTAssertEqual(requests.map(\.identifier), ["schedule-ends-20270317", "schedule-ends-20271110"])
        XCTAssertEqual(trigger(requests.first), [3, 14, 9])
        XCTAssertEqual(trigger(requests.last), [11, 7, 9], "Clocks go back on Sunday 7 November")
    }

    @MainActor
    func testTiedEndsShareOneWarningAndOneReminder() async {
        let tied: [TransitPart: ServiceDay] = [.bus: ServiceDay(value: 20270110), .subway: ServiceDay(value: 20270110)]
        let center = Center(), status = status(Server(tied), center)
        await status.check(now: at("20270104"))
        XCTAssertEqual(status.warning?.text, "Bus and subway schedules end Jan 10. Time for the schedule update.")
        XCTAssertEqual(Array(center.pending.keys), ["schedule-ends-20270110"])
        XCTAssertEqual(center.pending["schedule-ends-20270110"]?.content.body, "Bus and subway schedules end Jan 10. Time for the schedule update.")
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270110"]), [1, 7, 9])
        XCTAssertEqual(ScheduleWarning.check(tied, now: at("20270111"))?.text,
                       "Bus and subway schedules ended Jan 10. Plan's bus and subway times are out of date until they're updated.")
    }

    @MainActor
    func testDeniedNotificationsAddNothingButClearOldReminders() async {
        // Earlier builds' single reminder, and one for a part that has since been replaced.
        let center = Center(allowed: false, pending: ["schedule-ends", "schedule-ends-20261231", "ride-reminder"])
        let status = status(Server(busFirst), center)
        await status.check(now: at("20261228"))
        XCTAssertEqual(status.warning?.text, "Bus schedule ends Jan 2. Time for the schedule update.", "The banner needs no permission")
        XCTAssertEqual(Array(center.pending.keys), ["ride-reminder"], "Other reminders are left alone")
        XCTAssertEqual(Set(center.removed), ["schedule-ends", "schedule-ends-20261231"])
    }

    @MainActor
    func testOfflineKeepsTheWarningAndTheReminders() async {
        let center = Center(), server = Server(busFirst), status = status(server, center)
        await status.check(now: at("20261228"))
        XCTAssertEqual(server.refreshes, 1, "A showing warning checks for a newer timetable")
        XCTAssertEqual(status.warning?.text, "Bus schedule ends Jan 2. Time for the schedule update.")
        XCTAssertEqual(status.updates, 0)
        XCTAssertEqual(Set(center.pending.keys), ["schedule-ends-20270102", "schedule-ends-20270110"])
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270102"]), [12, 30, 9])
    }

    @MainActor
    func testANewTimetableClearsTheWarningAndItsReminders() async {
        let center = Center(), server = Server(busFirst), status = status(server, center)
        await status.check(now: at("20261228"))
        XCTAssertNotNil(status.warning)
        server.publish([.bus: ServiceDay(value: 20270130), .subway: ServiceDay(value: 20270515)])
        await status.check(now: at("20261229"))
        XCTAssertNil(status.warning)
        XCTAssertEqual(status.updates, 1)
        XCTAssertEqual(Set(center.pending.keys), ["schedule-ends-20270130", "schedule-ends-20270515"])
        XCTAssertEqual(Set(center.removed), ["schedule-ends-20270102", "schedule-ends-20270110"], "Superseded once the new parts are active")
        XCTAssertEqual(trigger(center.pending["schedule-ends-20270130"]), [1, 27, 9])
    }

    func testTheBundledPartsHaveEndDates() async {
        let ends = await TimetableStore(environment: .init(
            directory: FileManager.default.temporaryDirectory.appending(path: "timetable-bundled-\(UUID().uuidString)"),
            bundled: TimetableStore.Environment.live.bundled, session: { URLSession(configuration: $0) },
            write: { _, _ in throw CocoaError(.featureUnsupported) })).ends()
        XCTAssertNotNil(ends[.subway].flatMap(ScheduleWarning.day))
        XCTAssertNotNil(ends[.bus].flatMap(ScheduleWarning.day))
    }

    func testTheStoreReportsEachPartsLastDay() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "timetable-ends-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try TimetableWriter.deflate(TransitFixtures.three(validThrough: 20270515).data()).write(to: root.appending(path: "subway.ctt.z"))
        try TimetableWriter.deflate(TransitFixtures.b46(validThrough: 20270102).data()).write(to: root.appending(path: "bus.ctt.z"))
        let store = TimetableStore(environment: .init(
            directory: root.appending(path: "store"),
            bundled: { [.subway: root.appending(path: "subway.ctt.z"), .bus: root.appending(path: "bus.ctt.z")] },
            session: { URLSession(configuration: $0) }, write: { try $0.write(to: $1) }))
        let ends = await store.ends()
        XCTAssertEqual(ends, [.subway: ServiceDay(value: 20270515), .bus: ServiceDay(value: 20270102)])
        XCTAssertEqual(ScheduleWarning.check(ends, now: at("20261226"))?.modes.map(\.line), ["Bus"])
    }
}
