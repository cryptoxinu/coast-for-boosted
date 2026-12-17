import ActivityKit
import XCTest
@testable import Coast

final class WidgetSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(age: TimeInterval = 0, connected: Bool = false, charging: Bool = false) -> WidgetSnapshot {
        let read = now.addingTimeInterval(-age)
        var result = WidgetSnapshot(setup: "105 mm · 68T", connected: connected)
        result.battery = .init(value: 82, date: read)
        result.charging = .init(value: charging, date: read)
        result.range = .init(value: 9.4, date: read)
        result.odometer = .init(value: 427.6, date: read)
        result.mode = .init(value: "Pro", date: read)
        result.lights = .init(value: true, date: read)
        return result
    }

    func testStoreRoundTripAndUnreadableFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = WidgetStore(url: folder.appending(path: "widget.json"))
        XCTAssertNil(store.read())
        var saved = snapshot()
        saved.rides = [.init(start: now, end: now.addingTimeInterval(600), miles: 2.5, spent: 30, interrupted: false)]
        try store.write(saved)
        XCTAssertEqual(store.read(), saved)
        try Data("{".utf8).write(to: XCTUnwrap(store.url))
        XCTAssertNil(store.read())
        XCTAssertThrowsError(try WidgetStore(url: nil).write(saved))
    }

    func testAgeNeverReadsNewerThanItIs() {
        let expected: [(TimeInterval, String, String)] = [
            (0, "Just now", "now"), (299, "Just now", "now"), (300, "5 min ago", "5m"), (899, "10 min ago", "10m"),
            (3599, "55 min ago", "55m"), (3600, "1 hr ago", "1h"), (86399, "23 hr ago", "23h"),
            (86400, "1 day ago", "1d"), (3 * 86400, "3 days ago", "3d")
        ]
        for (age, text, short) in expected {
            XCTAssertEqual(snapshot(age: age).ageText(at: now), text)
            XCTAssertEqual(snapshot(age: age).shortAge(at: now), short)
        }
        let old = snapshot(age: 8 * 86400)
        XCTAssertFalse(old.ageText(at: now).contains("ago"))
        XCTAssertEqual(WidgetSnapshot().statusText(at: now), "Connect in Coast")
    }

    func testLiveClaimsExpireWithoutTheApp() {
        // A link alone is never shown as live.
        XCTAssertEqual(snapshot(connected: true).status(at: now), .recent)
        var live = snapshot(connected: true)
        live.recording = true
        XCTAssertEqual(live.status(at: now.addingTimeInterval(299)), .riding)
        XCTAssertEqual(live.status(at: now.addingTimeInterval(300)), .recent)
        XCTAssertEqual(live.status(at: now.addingTimeInterval(WidgetSnapshot.oldAfter)), .old)
        let charging = snapshot(charging: true)
        XCTAssertEqual(charging.status(at: now.addingTimeInterval(1799)), .charging)
        XCTAssertEqual(charging.status(at: now.addingTimeInterval(1800)), .recent)
    }

    func testEveryTextChangeHasAnEntry() throws {
        var saved = snapshot(connected: true, charging: true)
        saved.recording = true
        let changes = saved.changes(after: now)
        var entry = now
        for offset in stride(from: 0.0, through: 8 * 86400, by: 150) {
            let time = now.addingTimeInterval(offset)
            entry = changes.last { $0 <= time } ?? entry
            XCTAssertEqual(saved.statusText(at: entry), saved.statusText(at: time), "offset \(offset)")
            XCTAssertEqual(saved.status(at: entry), saved.status(at: time), "offset \(offset)")
        }
        XCTAssertTrue(saved.changes(after: now.addingTimeInterval(8 * 86400)).isEmpty)
        XCTAssertTrue(WidgetSnapshot().changes(after: now).isEmpty)
    }

    func testOlderReadingIsNotShownBesideANewerCharge() {
        var saved = snapshot()
        saved.lights?.date = now.addingTimeInterval(-601)
        XCTAssertEqual(WidgetMetric.lights.text(saved), "—")
        saved.lights?.date = now.addingTimeInterval(-600)
        XCTAssertEqual(WidgetMetric.lights.text(saved), "On")
    }

    func testDistancesMatchTheApp() {
        var saved = snapshot()
        var prefs = Preferences()
        for metric in [false, true] {
            saved.metric = metric
            prefs.metric = metric
            for miles in [0, 0.04, 9.4, 1427.66] {
                XCTAssertEqual(saved.distance(miles), prefs.number(miles))
            }
            XCTAssertEqual(WidgetMetric.range.text(saved), prefs.number(9.4) + " " + prefs.unit)
        }
        XCTAssertEqual(WidgetMetric.lastRide.text(saved), "—")
    }

    func testLinksAcceptOnlyKnownScreens() throws {
        for route in CoastRoute.allCases { XCTAssertEqual(CoastRoute(route.url), route) }
        XCTAssertEqual(CoastRoute(try XCTUnwrap(URL(string: "COAST://Rides/"))), .rides)
        for text in ["coast://", "coast://garage", "https://board", "coast://beams?on=1", "coast://beams/on",
                     "coast://board#x", "coast://user@board", "coast:board", "coast://board:80"] {
            XCTAssertNil(CoastRoute(try XCTUnwrap(URL(string: text))), text)
        }
    }

    // MARK: Reload budget

    func testReloadsAreThrottledExceptForStateChanges() {
        var policy = WidgetReloadPolicy()
        var old = snapshot(connected: true)
        XCTAssertEqual(policy.next(old, since: nil, at: now, foreground: true), .reload)
        XCTAssertEqual(policy.next(old, since: old, at: now, foreground: true), .skip)

        var new = old
        new.battery = .init(value: 81, date: now.addingTimeInterval(30))
        XCTAssertEqual(policy.next(new, since: old, at: now.addingTimeInterval(30), foreground: true), .write)
        old = new
        // The saved change still reaches the widget once the interval passes.
        XCTAssertEqual(policy.next(new, since: old, at: now.addingTimeInterval(299), foreground: true), .write)
        XCTAssertEqual(policy.next(new, since: old, at: now.addingTimeInterval(300), foreground: true), .reload)
        XCTAssertEqual(policy.next(new, since: old, at: now.addingTimeInterval(900), foreground: true), .skip)

        let changes: [(inout WidgetSnapshot) -> Void] = [
            { $0.connected = false }, { $0.recording = true }, { $0.charging?.value = true }, { $0.battery?.value = 15 },
            { $0.rides = [.init(start: self.now, end: self.now, miles: 1, spent: 5, interrupted: false)] },
            { $0.metric = true }, { $0.name = "Zed" }, { $0.lights?.value = false }, { $0.mode?.value = "Eco" }
        ]
        for change in changes {
            var changed = new
            change(&changed)
            var copy = policy
            // Background urgent reloads are spaced a minute apart (Release16-LifecyclePrivacy 6).
            XCTAssertEqual(copy.next(changed, since: new, at: now.addingTimeInterval(361), foreground: false), .reload)
        }
    }

    func testBackgroundRideReloadsFourTimesAnHour() {
        var policy = WidgetReloadPolicy()
        var old = snapshot(connected: true)
        _ = policy.next(old, since: nil, at: now, foreground: true)
        var reloads = 0
        for second in stride(from: 5.0, through: 3600, by: 5) {
            var new = old
            let time = now.addingTimeInterval(second)
            new.battery = .init(value: 82 - Int(second / 120), date: time)
            new.odometer = .init(value: 427.6 + second / 300, date: time)
            let action = policy.next(new, since: old, at: time, foreground: false)
            if action == .reload { reloads += 1 }
            if action != .skip { old = new }
        }
        XCTAssertEqual(reloads, 4)
    }
}

@MainActor
final class WidgetBridgeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var folder: URL!

    override func setUp() async throws {
        suite = "widget-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private var store: WidgetStore { WidgetStore(url: folder.appending(path: "widget.json")) }

    private func liveSession(_ board: Snapshot = .demo, id: UUID = UUID()) -> BoardSession {
        let session = BoardSession(defaults: defaults)
        session.simulateConnection(board: board, id: id)
        return session
    }

    func testBridgeSavesFreshReadingsAndKeepsThemAfterDisconnect() throws {
        var reloads = 0
        let bridge = WidgetBridge(store: store, defaults: defaults, ride: nil) { reloads += 1 }
        let session = liveSession()
        bridge.update(session, session.watchPacket(at: .now), foreground: true)
        let live = try XCTUnwrap(store.read())
        XCTAssertEqual(live.battery?.value, 82)
        XCTAssertEqual(live.mode?.value, session.board.modeName)
        XCTAssertEqual(live.lights?.value, true)
        XCTAssertEqual(live.charging?.value, false)
        XCTAssertEqual(try XCTUnwrap(live.range?.value), try XCTUnwrap(session.rangeEstimate?.miles), accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(live.odometer?.value), try XCTUnwrap(session.board.stockMiles), accuracy: 0.001)
        XCTAssertTrue(live.connected)

        session.disconnect()
        bridge.update(session, session.watchPacket(at: .now), foreground: true)
        let after = try XCTUnwrap(store.read())
        XCTAssertFalse(after.connected)
        XCTAssertEqual(after.battery, live.battery)
        XCTAssertEqual(after.range, live.range)
        XCTAssertEqual(reloads, 2)
    }

    func testBackgroundReleaseKeepsTheLastReadings() throws {
        let bridge = WidgetBridge(store: store, defaults: defaults, ride: nil) {}
        let session = liveSession()
        var connected: [Bool] = []
        session.onWatchPacket = { packet in
            connected.append(packet.connected)
            bridge.update(session, packet, foreground: false)
        }
        // SwiftUI observers don't run in the background, so the session has to publish by itself.
        session.enteredBackground()
        session.releaseLink()
        XCTAssertFalse(session.connected)
        XCTAssertEqual(connected.first, true)
        XCTAssertEqual(connected.last, false)
        let saved = try XCTUnwrap(store.read())
        XCTAssertFalse(saved.connected)
        XCTAssertEqual(saved.battery?.value, 82)
        XCTAssertNotNil(saved.range)
        XCTAssertNotNil(saved.odometer)
    }

    func testAnyChargingStateShowsAsCharging() throws {
        var board = Snapshot.demo
        board.ingest(.charging, [2])
        let session = liveSession(board)
        WidgetBridge(store: store, defaults: defaults, ride: nil) {}
            .update(session, session.watchPacket(at: .now), foreground: true)
        XCTAssertEqual(try XCTUnwrap(store.read()).charging?.value, true)
    }

    func testStaleChargeIsNotSavedAsNew() throws {
        var board = Snapshot.demo
        board.ingest(.battery, [40], at: .now.addingTimeInterval(-60))
        let session = liveSession(board)
        WidgetBridge(store: store, defaults: defaults, ride: nil) {}
            .update(session, session.watchPacket(at: .now), foreground: true)
        let saved = try XCTUnwrap(store.read())
        XCTAssertNil(saved.battery)
        XCTAssertNil(saved.range)
    }

    func testAnotherOrForgottenBoardDropsReadings() throws {
        let bridge = WidgetBridge(store: store, defaults: defaults, ride: nil) {}
        let first = liveSession()
        bridge.update(first, first.watchPacket(at: .now), foreground: true)
        var limited = Snapshot.demo
        limited.ingest(.battery, [])
        let second = liveSession(limited)
        bridge.update(second, second.watchPacket(at: .now), foreground: true)
        XCTAssertNil(store.read()?.battery)

        let third = liveSession()
        bridge.update(third, third.watchPacket(at: .now), foreground: true)
        XCTAssertNotNil(store.read()?.battery)
        third.disconnect(forget: true)
        bridge.update(third, third.watchPacket(at: .now), foreground: true)
        XCTAssertNil(store.read()?.battery)
    }

    func testRangeIsClearedWhenWheelsOrReserveChange() throws {
        let bridge = WidgetBridge(store: store, defaults: defaults, ride: nil) {}
        let session = liveSession()
        bridge.update(session, session.watchPacket(at: .now), foreground: true)
        session.disconnect()
        session.prefs.reserve = 25
        bridge.update(session, session.watchPacket(at: .now), foreground: true)
        XCTAssertNil(store.read()?.range)
        XCTAssertNotNil(store.read()?.battery)
    }

    func testDemoIsNeverSaved() {
        let bridge = WidgetBridge(store: store, defaults: defaults, ride: nil) {}
        let session = BoardSession(defaults: defaults)
        session.preview()
        bridge.update(session, session.watchPacket(at: .now), foreground: true)
        XCTAssertNil(store.read())
    }

    // MARK: Live Activity

    private final class FakeHost: RideActivityHost {
        var allowed = true
        var refuse = false
        var starts = 0
        var updates: [ActivityContent<RideAttributes.ContentState>] = []
        var ends: [ActivityContent<RideAttributes.ContentState>?] = []
        func start(_ attributes: RideAttributes, _ content: ActivityContent<RideAttributes.ContentState>) throws {
            starts += 1
            if refuse { throw ActivityAuthorizationError.denied }
        }
        func update(_ content: ActivityContent<RideAttributes.ContentState>) { updates.append(content) }
        func end(_ content: ActivityContent<RideAttributes.ContentState>?, dismissAt: Date?) { ends.append(content) }
    }

    private func ridingSession() -> BoardSession {
        let session = liveSession()
        session.beginRide()
        XCTAssertNotNil(session.active)
        return session
    }

    func testRideActivityFollowsTheRide() throws {
        let host = FakeHost()
        let activity = RideActivity(host: host)
        let session = ridingSession()
        activity.sync(session, foreground: true)
        activity.sync(session, foreground: true)
        XCTAssertEqual(host.starts, 1)

        // A stopped speed sample becomes a dash after Coast's three-second limit.
        activity.sync(session, at: .now.addingTimeInterval(5), foreground: false)
        XCTAssertEqual(host.updates.count, 1)
        XCTAssertNil(try XCTUnwrap(host.updates.last).state.speed)

        host.ends = []
        session.endRide()
        activity.sync(session, foreground: false)
        activity.sync(session, foreground: false)
        XCTAssertEqual(host.ends.count, 1)
        let final = try XCTUnwrap(host.ends.first ?? nil)
        XCTAssertEqual(final.state.phase, .saved)
        XCTAssertNotNil(final.state.end)
    }

    func testInterruptedRideEndsTheActivity() throws {
        let host = FakeHost()
        let activity = RideActivity(host: host)
        let session = ridingSession()
        activity.sync(session, foreground: true)
        session.disconnect()
        activity.sync(session, foreground: false)
        XCTAssertEqual(host.ends.last??.state.phase, .interrupted)
    }

    func testRefusedOrBackgroundStart() {
        let host = FakeHost()
        host.refuse = true
        let activity = RideActivity(host: host)
        let session = ridingSession()
        activity.sync(session, foreground: false)
        XCTAssertEqual(host.starts, 0)
        activity.sync(session, foreground: true)
        activity.sync(session, at: .now.addingTimeInterval(5), foreground: true)
        XCTAssertEqual(host.starts, 1)
        XCTAssertTrue(host.updates.isEmpty)

        let off = FakeHost()
        off.allowed = false
        RideActivity(host: off).sync(session, foreground: true)
        XCTAssertEqual(off.starts, 0)
    }

    func testLeftoverActivityIsRemovedOnce() {
        let host = FakeHost()
        let activity = RideActivity(host: host)
        let session = BoardSession(defaults: defaults)
        activity.sync(session, foreground: true)
        activity.sync(session, foreground: true)
        XCTAssertEqual(host.ends.count, 1)
        XCTAssertNil(host.ends[0])
    }

    func testUpdateGateRenewsAnUnchangedSpeedBeforeItExpires() {
        var gate = RideUpdateGate()
        let now = Date.now
        let state = RideAttributes.ContentState(speed: 0, distance: "1.00", battery: 80)
        XCTAssertTrue(gate.send(state, expires: now.addingTimeInterval(3), at: now, lowPower: false))
        XCTAssertFalse(gate.send(state, expires: now.addingTimeInterval(4), at: now.addingTimeInterval(1), lowPower: false))
        XCTAssertTrue(gate.send(state, expires: now.addingTimeInterval(5), at: now.addingTimeInterval(2), lowPower: false))
        var moving = state
        moving.speed = 9
        XCTAssertFalse(gate.send(moving, expires: now.addingTimeInterval(5.5), at: now.addingTimeInterval(2.5), lowPower: false))
        XCTAssertFalse(gate.send(moving, expires: now.addingTimeInterval(6), at: now.addingTimeInterval(3), lowPower: true))
        XCTAssertTrue(gate.send(moving, expires: now.addingTimeInterval(6), at: now.addingTimeInterval(3), lowPower: false))
    }
}
