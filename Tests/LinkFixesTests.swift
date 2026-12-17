import CoreLocation
import XCTest
@testable import Coast

/// Regression tests for link, lifecycle and ride-integrity fixes.
/// Radio behavior is covered by Tools/RadioReplay.
final class LinkFixesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Watch commands (S15) and the workout join (S16)

    func testQueuedEndNeverFinishesANewerRide() throws {
        let first = now
        let second = now.addingTimeInterval(120)
        let context = WatchRideContext(live: true, recording: true, rideStart: second)
        XCTAssertEqual(WatchCommandPolicy.decide(.endRide, context: context, ride: first), .reply(.otherRide))
        XCTAssertEqual(WatchCommandPolicy.decide(.endRide, context: context, ride: second), .requestFinish)
        XCTAssertEqual(WatchCommandPolicy.decide(.endRide, context: context), .requestFinish,
                       "An older Watch app sends no ride and keeps today's behavior")

        // The new field is optional, so both directions decode.
        let command = WatchCommand(kind: .endRide, issuedAt: now, ride: first)
        let decoded = try XCTUnwrap(WatchCommand.decode(command.encoded(), now: now))
        XCTAssertEqual(decoded.ride, first)
        let legacy = WatchCommand.prefix + Data(#"{"kind":"endRide","issuedAt":\#(now.timeIntervalSinceReferenceDate)}"#.utf8)
        XCTAssertNil(try XCTUnwrap(WatchCommand.decode(legacy, now: now)).ride)
    }

    func testWorkoutStartedForAnEndedPhoneRideEnds() {
        let ride = now.addingTimeInterval(-10)
        func packet(_ rideStart: Date?, sent: Date) -> WatchPacket {
            WatchPacket(sentAt: sent, connected: true, recording: rideStart != nil, dashboard: WatchDashboard(),
                        setup: "", readings: [:], rideStart: rideStart)
        }
        XCTAssertTrue(WatchRideLink.stillWanted(ride: ride, latest: packet(ride, sent: now), at: now))
        XCTAssertFalse(WatchRideLink.stillWanted(ride: ride, latest: packet(nil, sent: now), at: now),
                       "The phone ended the ride while the workout started")
        XCTAssertFalse(WatchRideLink.stillWanted(ride: ride, latest: packet(now, sent: now), at: now),
                       "Another ride is recording")
        XCTAssertTrue(WatchRideLink.stillWanted(ride: ride, latest: packet(nil, sent: now.addingTimeInterval(-60)), at: now),
                      "An old packet proves nothing")
        XCTAssertTrue(WatchRideLink.stillWanted(ride: ride, latest: nil, at: now))
    }

    // MARK: Complications (S20) and widgets (lifecycle 6, N3)

    func testUnchangedComplicationReloadsBeforeItLooksOld() {
        var policy = ComplicationReloadPolicy()
        let first = WatchComplication(battery: 80, range: "6.0", odometer: "300.0", unit: "mi", asOf: now,
                                      riding: false, accent: .orange, focus: .battery)
        XCTAssertTrue(policy.shouldReload(first, at: now, foreground: false))
        var same = first
        same.asOf = now.addingTimeInterval(10 * 60)
        XCTAssertFalse(policy.shouldReload(same, at: same.asOf, foreground: false))
        same.asOf = now.addingTimeInterval(ComplicationReloadPolicy.refreshBeforeStale)
        XCTAssertTrue(policy.shouldReload(same, at: same.asOf, foreground: false))
        XCTAssertLessThan(ComplicationReloadPolicy.refreshBeforeStale, WatchComplication.staleAfter)
    }

    private func widget(connected: Bool = true, recording: Bool = false) -> WidgetSnapshot {
        var result = WidgetSnapshot(setup: "105 mm · 68T", connected: connected)
        result.recording = recording
        result.battery = .init(value: 82, date: now)
        return result
    }

    func testBackgroundUrgentReloadsAreSpacedExceptRideEdges() {
        var policy = WidgetReloadPolicy()
        let up = widget()
        XCTAssertEqual(policy.next(up, since: nil, at: now, foreground: false), .reload)
        // A flapping link in the background: the edge is saved, the reload waits.
        let down = widget(connected: false)
        XCTAssertEqual(policy.next(down, since: up, at: now.addingTimeInterval(5), foreground: false), .write)
        XCTAssertEqual(policy.next(up, since: down, at: now.addingTimeInterval(10), foreground: false), .write)
        XCTAssertEqual(policy.next(up, since: up, at: now.addingTimeInterval(30), foreground: false), .skip)
        XCTAssertEqual(policy.next(up, since: up, at: now.addingTimeInterval(61), foreground: false), .reload,
                       "The held change is shown once the spacing passes")
        // Ride start and end always reload at once.
        let riding = widget(recording: true)
        XCTAssertEqual(policy.next(riding, since: up, at: now.addingTimeInterval(62), foreground: false), .reload)
        XCTAssertEqual(policy.next(up, since: riding, at: now.addingTimeInterval(63), foreground: false), .reload)
        // In the foreground reloads are free, so they stay immediate.
        XCTAssertEqual(policy.next(down, since: up, at: now.addingTimeInterval(64), foreground: true), .reload)
    }

    @MainActor
    func testAutomaticBeamsShowAsUnknownOnTheWidget() throws {
        let suite = "link-widget-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cases: [(UInt8, Bool?)] = [(0, false), (1, true), (2, nil)]
        for (byte, expected) in cases {
            var board = Snapshot.demo
            board.ingest(.modeCount, [5])
            board.ingest(.lights, [byte])
            let session = BoardSession(defaults: defaults)
            session.simulateConnection(board: board, id: UUID())
            var previous = WidgetSnapshot(setup: "", connected: true)
            previous.lights = .init(value: true, date: now)
            let snapshot = WidgetSnapshot(session, packet: session.watchPacket(at: .now), previous: previous)
            XCTAssertEqual(snapshot.lights?.value, expected, "lights byte \(byte)")
            session.disconnect()
        }
    }

    // MARK: Live Activity background task (lifecycle 5)

    @MainActor
    func testActivityBackgroundTaskEndsOnceOnExpiryOrWork() {
        var ended: [UIBackgroundTaskIdentifier] = []
        var expire: (@MainActor () -> Void)?
        let task = OneShotBackgroundTask(name: "test", begin: { _, handler in
            expire = handler
            return UIBackgroundTaskIdentifier(rawValue: 7)
        }, finish: { ended.append($0) })
        XCTAssertFalse(task.ended)
        expire?()
        XCTAssertEqual(ended, [UIBackgroundTaskIdentifier(rawValue: 7)], "Expiry ends the task, so iOS doesn't kill Coast")
        task.end()
        XCTAssertEqual(ended.count, 1, "The work finishing later doesn't end it twice")

        let normal = OneShotBackgroundTask(name: "test", begin: { _, handler in
            expire = handler
            return UIBackgroundTaskIdentifier(rawValue: 8)
        }, finish: { ended.append($0) })
        normal.end()
        expire?()
        XCTAssertEqual(ended.last, UIBackgroundTaskIdentifier(rawValue: 8))
        XCTAssertEqual(ended.count, 2)
    }

    // MARK: The ride clock (lifecycle 3)

    @MainActor
    func testClockRunsInTheSessionWithoutAViewAndStopsWhenNotNeeded() async throws {
        let suite = "link-clock-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // No SwiftUI host: nothing but the session itself can call tick().
        let session = BoardSession(defaults: defaults)
        XCTAssertFalse(session.needsClock)
        XCTAssertFalse(session.clockRunning, "No timer for an idle session")
        session.preview()
        session.beginRide()
        XCTAssertNotNil(session.active)
        XCTAssertTrue(session.clockRunning)
        let start = try XCTUnwrap(session.board.ticks)
        try await Task.sleep(for: .milliseconds(2300))
        XCTAssertGreaterThan(try XCTUnwrap(session.board.ticks), start, "The demo ride advanced with no view")
        session.enteredBackground()
        XCTAssertFalse(session.clockRunning, "A demo has nothing to do in the background")
        session.becameActive()
        XCTAssertTrue(session.clockRunning)
        session.endRide()
        XCTAssertFalse(session.clockRunning, "The clock stops with the ride, for battery")
        let stopped = session.board.ticks
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertEqual(session.board.ticks, stopped)
        session.disconnect()
    }

    // MARK: Routes (S13, S14) and analysis (N1, N2)

    @MainActor
    func testBatchedFixGetsNoBoardValuesFromALaterMoment() {
        var board = Snapshot.demo
        board.ingest(.speed, [0x28, 0x0a], at: now)
        board.ingest(.battery, [82], at: now)
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        let live = RouteRecorder.point(RouteFixture.fix(0, at: now.addingTimeInterval(-1)), board: board, setup: setup, at: now)
        XCTAssertEqual(live.battery, 82)
        XCTAssertNotNil(live.boardMPH)
        let batched = RouteRecorder.point(RouteFixture.fix(0, at: now.addingTimeInterval(-8)), board: board, setup: setup, at: now)
        XCTAssertNil(batched.battery)
        XCTAssertNil(batched.boardMPH)
        XCTAssertNil(batched.mode)
        XCTAssertNotNil(batched.gpsSpeed, "The fix itself is kept")
    }

    func testRemovingAMissingFileIsFineAndOtherFailuresReport() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "link-remove-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "ride.json")
        try Data("{}".utf8).write(to: file)
        XCTAssertTrue(RouteStore.remove(folder.appending(path: "missing.json")))
        // A locked folder keeps the file: the failure is reported, not swallowed.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertFalse(RouteStore.remove(file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(RouteStore.remove(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// Blocks the calling thread without suspending, so nothing else runs on the main actor.
    private static func holdMainActor(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    /// S12: a route deleted while its analysis is being read must not come back from the cache.
    @MainActor
    func testAnalysisReadDuringADeleteIsNotCached() async throws {
        let (store, folder) = RouteFixture.temporaryStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ride = RouteFixture.ride()
        var route = RideRoute(rideID: ride.id, start: ride.start)
        route.points = (0..<20).map { RouteFixture.point(Double($0) * 10, at: Double($0)) }
        try store.save(route)
        guard #available(iOS 26, *) else { throw XCTSkip("Needs Task.immediate") }
        // The load runs synchronously up to its file read. It can't store a result while this test
        // holds the main actor, so the delete always lands between the read and the store.
        let first = Task.immediate { await RideAnalysisCache.load(ride, demo: false, metric: false, store: store) }
        // Give the read time to finish first. The assertion holds either way, but this is the
        // ordering that brought deleted routes back before the fix.
        Self.holdMainActor(0.2)
        store.deleteRoute(ride.id)
        RideAnalysisCache.invalidate(ride.id)
        _ = await first.value
        let again = await RideAnalysisCache.load(ride, demo: false, metric: false, store: store)
        XCTAssertTrue(again.route == nil, "The deleted route was served from the cache")
        RideAnalysisCache.invalidate(ride.id)
    }

    func testHeadlineReportsWhatGPSMeasuredNotTheClampedValue() throws {
        var ride = RouteFixture.ride()
        ride.gpsCheck = GPSCheck(ratio: 1.6, samples: 200, miles: 3, spread: 0.01, distanceRatio: nil, calibration: 1)
        let suggestion = try XCTUnwrap(CalibrationAdvisor.suggestion(rides: [ride], setup: ride.setup))
        XCTAssertEqual(suggestion.calibration, 1.5)
        XCTAssertEqual(suggestion.measured, 1.6, accuracy: 0.0001)
        XCTAssertTrue(suggestion.headline.contains("60%"), suggestion.headline)
        XCTAssertEqual(suggestion.change, 0.5, accuracy: 0.0001, "Apply still uses the value it can set")
    }

    func testReturnLegEventLandsOnTheReturnMile() throws {
        typealias F = RouteFixture
        // Out 400 m north over 80 s, then back over the same street.
        let out = (0...8).map { F.point(Double($0) * 50, at: Double($0) * 10) }
        let back = (1...8).map { F.point(400 - Double($0) * 50, at: 80 + Double($0) * 10) }
        let ride = F.ride(seconds: 160)
        let analysis = RideAnalysis(ride: ride, route: RideRoute(rideID: ride.id, start: ride.start,
                                                                 points: out + back, finished: true))
        let start = ride.start
        let outbound = try XCTUnwrap(analysis.miles(at: start.addingTimeInterval(20)))
        let returning = try XCTUnwrap(analysis.miles(at: start.addingTimeInterval(140)))
        XCTAssertEqual(outbound, 100 / RideAnalysis.metersPerMile, accuracy: 0.005)
        XCTAssertEqual(returning, 700 / RideAnalysis.metersPerMile, accuracy: 0.005,
                       "Same place as 20 s in, but 600 m further along the ride")
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Core Location stand-in that records what Coast asked for.
private final class GPSProbe: CLLocationManager {
    var starts = 0
    var requests = 0
    var access: CLAuthorizationStatus = .authorizedWhenInUse
    private var background = false
    override var authorizationStatus: CLAuthorizationStatus { access }
    override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    override var allowsBackgroundLocationUpdates: Bool {
        get { background }
        set { background = newValue }
    }
    override func startUpdatingLocation() { starts += 1 }
    override func stopUpdatingLocation() {}
    override func requestWhenInUseAuthorization() { requests += 1 }
}

extension LinkFixesTests {
    /// Apple: "Attempts to start location updates while your app runs in the background will fail."
    @MainActor
    func testGPSForABackgroundRideWaitsForTheForeground() {
        let probe = GPSProbe()
        var made = 0
        let gps = RideGPS { made += 1; return probe }
        var foreground = false
        gps.isForeground = { foreground }
        gps.start(at: now, foreground: false)
        XCTAssertEqual(made, 0, "No location manager, prompt or start from the background")
        XCTAssertTrue(gps.tracking && gps.waitingForForeground)
        XCTAssertEqual(gps.status, RideGPS.openPhone)

        foreground = true
        gps.resume(rideStart: now)
        XCTAssertEqual(made, 1)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertFalse(gps.waitingForForeground)
        XCTAssertEqual(gps.status, "Finding GPS…")
        gps.resume(rideStart: now)
        XCTAssertEqual(probe.starts, 1, "Opening Coast again doesn't restart running updates")

        // Permission is withdrawn and restored while Coast is in the background.
        foreground = false
        probe.access = .denied
        gps.locationManagerDidChangeAuthorization(probe)
        XCTAssertEqual(gps.status, "Allow location")
        probe.access = .authorizedWhenInUse
        gps.locationManagerDidChangeAuthorization(probe)
        XCTAssertEqual(probe.starts, 1, "Not restarted from the background")
        XCTAssertEqual(gps.status, RideGPS.openPhone)
        foreground = true
        gps.resume(rideStart: now)
        XCTAssertEqual(probe.starts, 2, "Restarted when Coast opens")
        XCTAssertEqual(made, 1)
        gps.stop()
        XCTAssertFalse(gps.waitingForForeground)
    }

    @MainActor
    func testRideStartedInTheBackgroundTellsTheWatchToOpenThePhone() throws {
        let suite = "link-gps-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = GPSProbe()
        var made = 0
        let session = BoardSession(defaults: defaults, gps: RideGPS { made += 1; return probe })
        session.prefs.useGPS = true
        session.simulateConnection(board: .demo, id: UUID())
        session.enteredBackground()
        session.beginRide()
        XCTAssertNotNil(session.active)
        XCTAssertEqual(made, 0)
        XCTAssertEqual(session.gpsHint, RideGPS.openPhone)
        XCTAssertEqual(session.watchPacket(at: .now).gpsHint, RideGPS.openPhone, "The Watch says why GPS is missing")
        session.becameActive()
        XCTAssertEqual(made, 1)
        XCTAssertEqual(probe.starts, 1)
        session.disconnect()
    }
}
#endif
