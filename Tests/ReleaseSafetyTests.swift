import XCTest
@testable import Coast

final class ReleaseSafetyTests: XCTestCase {
    /// Release 20 L6 (Bluetooth) and L5 (rides): the archive must carry the release plan's version, not build 19's.
    func testAppIsVersion067Build20() {
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "0.6.7")
        XCTAssertEqual(info["CFBundleVersion"] as? String, "20")
    }

    func testFirmwareMustBeExactForBeamsAndModes() {
        var board = Snapshot.demo
        let now = Date.now
        board.ingest(.speed, [0, 0], at: now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0], at: now)
        for raw in ["2.7.+1", "2.7.01", "2.7.-0", "2.7.2\0custom", " 2.7.1", "v2.7.2\n", "2.7.3"] {
            board.ingest(.firmware, Array(raw.utf8))
            XCTAssertFalse(board.permits(.lights, [0]))
            XCTAssertNil(ModeRequest(board, target: 1, baseline: ControllerRecord(board), at: now))
        }
        for raw in ["2.7.0", "v2.7.1", "V2.7.2\0\0"] {
            board.ingest(.firmware, Array(raw.utf8))
            XCTAssertTrue(board.permits(.lights, [0]))
            XCTAssertNotNil(ModeRequest(board, target: 1, baseline: ControllerRecord(board), at: now))
        }
    }

    func testFourthMotorVersionByteIsPartOfComparison() throws {
        var board = Snapshot.demo
        board.ingest(.motorFirmware, [2, 7, 1, 4])
        let saved = try XCTUnwrap(ControllerRecord(board))
        board.ingest(.motorFirmware, [2, 7, 1, 5])
        XCTAssertTrue(saved.conflicts(with: board))
        XCTAssertNotEqual(saved, ControllerRecord(board))
        XCTAssertEqual(saved.differences(from: try XCTUnwrap(ControllerRecord(board))), ["motor firmware"])
    }
}

extension ReleaseSafetyTests {
    func testOnlyAVerifiedLinkGainsWriteOrSubscriptionAccess() {
        for trust in LinkTrust.allCases {
            XCTAssertEqual(trust.settingsAllowed, trust == .verified)
            XCTAssertEqual(trust.subscriptionsAllowed, trust == .verified)
            guard trust != .verified else { continue }
            for field in Field.allCases {
                for recording in [true, false] {
                    for readable in [true, false] {
                        XCTAssertFalse(SubscriptionPlan(trust: trust, recording: recording, inspecting: true)
                            .wants(field, readable: readable))
                    }
                }
            }
        }
    }

    /// A reply and a notification arrive through the same callback, so nothing a command reads may notify.
    func testParkedSubscriptionsNeverCoverCommandInputs() {
        let parked = SubscriptionPlan(trust: .verified, recording: false, inspecting: true)
        XCTAssertEqual(Set(Field.allCases.filter { parked.wants($0, readable: true) }), [.battery, .odometer])
        let recording = SubscriptionPlan(trust: .verified, recording: true)
        XCTAssertEqual(Set(Field.allCases.filter { recording.wants($0, readable: true) }),
                       [.battery, .odometer, .speed, .charging, .mode, .power])
    }

    func testExcludedFieldsAreNeverSettable() {
        XCTAssertEqual(Field.settable, [.mode, .lights, .startup, .brightness, .pattern])
        for prefix in ["7DC55DEC", "7DC5BB39", "7DC5C19D", "7DC56BFC"] {
            XCTAssertFalse(Field.settable.contains { $0.uuid.hasPrefix(prefix) })
        }
        XCTAssertFalse(Field.allCases.contains { $0.uuid.hasPrefix("5885652") || $0.service.hasPrefix("5885652") })
        XCTAssertFalse(BoardServices.supported.contains { $0.hasPrefix("5885652") })
    }

    func testLostReadingsAreNeverPendingForever() {
        let now = Date.now
        var reads = ReadSchedule()
        reads.begin(.speed, at: now)
        XCTAssertFalse(reads.mayStart(.speed, at: now))
        XCTAssertTrue(reads.stalled(at: now.addingTimeInterval(12)).isEmpty)
        XCTAssertEqual(reads.stalled(at: now.addingTimeInterval(13)), [.speed])
        XCTAssertTrue(reads.finish(.speed))
        XCTAssertFalse(reads.finish(.speed))
        reads.record(.speed, succeeded: false, at: now)
        XCTAssertFalse(reads.mayStart(.speed, at: now.addingTimeInterval(1)))
        XCTAssertTrue(reads.mayStart(.speed, at: now.addingTimeInterval(2)))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension ReleaseSafetyTests {
    @MainActor
    func testReplacementRecordRequiresANewReadOnlyConnection() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: defaults)
        let id = UUID()
        session.simulateConnection(board: .demo, id: id)
        XCTAssertTrue(session.recordMatches)
        session.disconnect()
        let miles = session.lastMileage
        XCTAssertNotNil(miles)
        var changed = Snapshot.demo
        changed.ingest(.motorFirmware, [2, 7, 1, 9])
        session.simulateConnection(board: changed, id: id)
        XCTAssertFalse(session.recordMatches)
        XCTAssertNil(session.currentMileage, "A changed board can't add mileage")
        session.beginRide()
        XCTAssertNil(session.active)
        XCTAssertEqual(session.lastMileage, miles)
        session.removeBaseline()
        session.saveBaseline()
        XCTAssertEqual(session.state, .offline)
        XCTAssertNil(session.baseline)
        XCTAssertFalse(session.recordMatches)
        XCTAssertTrue(session.writable.isEmpty)
        XCTAssertEqual(session.hold, .disconnected)
        guard session.state == .offline else { return }
        session.simulateConnection(board: changed, id: id)
        XCTAssertTrue(session.recordMatches)
        XCTAssertEqual(session.trust, .recorded)
        XCTAssertTrue(session.writable.isEmpty)
    }
}
#endif

extension ReleaseSafetyTests {
    func testRideRefreshHasOneDeadlineAndRecoversOnlyWithCurrentReadings() {
        let now = Date()
        var refresh = RideRefresh()
        XCTAssertEqual(refresh.evaluate(ready: false, at: now), .refresh)
        XCTAssertEqual(refresh.evaluate(ready: false, at: now.addingTimeInterval(8)), .waiting)
        XCTAssertEqual(refresh.evaluate(ready: true, at: now.addingTimeInterval(9)), .current)
        XCTAssertEqual(refresh.evaluate(ready: false, at: now.addingTimeInterval(20)), .refresh)
        XCTAssertEqual(refresh.evaluate(ready: false, at: now.addingTimeInterval(31)), .waiting)
        XCTAssertEqual(refresh.evaluate(ready: false, at: now.addingTimeInterval(32)), .interrupted)
        XCTAssertEqual(refresh.evaluate(ready: true, at: now.addingTimeInterval(33)), .interrupted)
    }
}

#if DEBUG && targetEnvironment(simulator)
extension ReleaseSafetyTests {
    @MainActor
    func testFailedRideEncodingPreservesRecoveryUntilSuccessfulSave() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: defaults)
        session.simulateConnection(board: .demo, id: UUID())
        session.beginRide()
        let saved = try XCTUnwrap(defaults.data(forKey: "inProgress"))
        session.prefs.baselines["invalid"] = .nan
        session.endRide()
        XCTAssertEqual(defaults.data(forKey: "inProgress"), saved)
        session.beginRide()
        XCTAssertNil(session.active)
        session.prefs.baselines["invalid"] = nil
        XCTAssertNil(defaults.data(forKey: "inProgress"))
        let restored = BoardSession(defaults: defaults)
        XCTAssertEqual(restored.prefs.rides.count, 1)
        session.beginRide()
        session.prefs.baselines["invalid"] = .nan
        session.endRide()
        session.prefs.rides.removeFirst()
        session.prefs.baselines["invalid"] = nil
        XCTAssertNil(defaults.data(forKey: "inProgress"))
        XCTAssertEqual(BoardSession(defaults: defaults).prefs.rides.count, 1)
        session.beginRide()
        XCTAssertNotNil(session.active)
    }
}
#endif
