import CoreBluetooth
import XCTest
@testable import Coast

final class LinkTests: XCTestCase {
    func testPhasesMapToOneLinkState() {
        let now = Date.now
        let states: [(LinkPhase, Link)] = [
            (.idle, .offline), (.scanning(deadline: now), .scanning), (.waiting(retryAt: nil), .connecting),
            (.connecting(deadline: nil), .connecting), (.services(deadline: now), .connecting),
            (.fields(deadline: now), .connecting), (.live(since: now), .live), (.demo, .demo)
        ]
        for (phase, link) in states { XCTAssertEqual(phase.link, link) }
    }

    func testEveryStatusThatNeedsTheRiderOffersOneAction() {
        let actions: [(BoardStatus, String?)] = [
            (.bluetoothOff, nil), (.noPermission, "Open Settings"), (.noBluetooth, nil), (.newRider, "Connect"),
            (.searching, "Cancel"), (.choosing, nil), (.pairingPrompt, "Cancel"), (.connecting, "Cancel"),
            (.looking("Board"), nil), (.disconnected("Board"), "Connect"), (.notFound, "Try Again"), (.noReply, "Try Again"),
            (.unsupported, "Try Again"), (.pairAgain, "Pair Again"), (.changed, "Review"), (.missing, "Refresh"),
            (.live, nil), (.demo, nil)
        ]
        for (status, action) in actions {
            XCTAssertEqual(status.actionTitle, action)
            XCTAssertEqual(status.title == nil, status == .live || status == .demo)
            XCTAssertLessThanOrEqual(status.line?.count ?? 0, 40)
        }
        XCTAssertEqual(BoardStatus.looking("Midnight").title, "Looking for Midnight…")
    }

    func testTwoModesAreBeginnerAndExpertAndStayLocked() {
        var board = Snapshot.demo
        let now = Date.now
        board.ingest(.speed, [0, 0], at: now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0], at: now)
        board.ingest(.modeCount, [2])
        board.ingest(.mode, [2])
        XCTAssertEqual(board.modeNames, ["Beginner", "Expert"])
        XCTAssertEqual(board.modeName, "Expert")
        XCTAssertFalse(board.canUseBeams(at: now))
        XCTAssertNil(ModeRequest(board, target: 0, baseline: ControllerRecord(board), at: now))
        board.ingest(.mode, [1])
        XCTAssertNil(board.selection)
    }

    func testAnyNonzeroChargingOrUnitsValueCounts() {
        var board = Snapshot.demo
        for value: UInt8 in [1, 2, 255] {
            board.ingest(.charging, [value])
            board.ingest(.boardUnits, [value])
            XCTAssertEqual(board.isCharging, true)
            XCTAssertEqual(board.display(.charging), "Yes")
            XCTAssertEqual(board.display(.boardUnits), "Kilometers")
            XCTAssertFalse(board.canUseBeams(at: .now))
            XCTAssertNil(ModeRequest(board, target: 1, baseline: ControllerRecord(board), at: .now))
        }
        board.ingest(.charging, [])
        XCTAssertNil(board.isCharging)
    }

    func testAutomaticLightsAreReadButNeverWritten() {
        var board = Snapshot.demo
        board.ingest(.lights, [2])
        XCTAssertEqual(board.display(.lights), "Automatic")
        XCTAssertTrue(board.permits(.lights, [0]))
        XCTAssertTrue(board.permits(.lights, [1]))
        XCTAssertFalse(board.permits(.lights, [2]))
        board.ingest(.lights, [3])
        XCTAssertFalse(board.permits(.lights, [0]))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension LinkTests {
    @MainActor
    private func session() throws -> (BoardSession, UserDefaults) {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return (BoardSession(defaults: store), store)
    }

    /// The replay tool checks the same rules against a fake radio. Here nothing may even create one.
    @MainActor
    func testEveryReasonToStopLookingHolds() throws {
        let (none, _) = try session()
        none.ensureConnection()
        none.connect()
        XCTAssertEqual(none.state, .offline)
        XCTAssertFalse(none.startRideWhenConnected())

        let (disconnected, _) = try session()
        disconnected.simulateConnection(board: .demo, id: UUID())
        disconnected.disconnect()
        disconnected.ensureConnection()
        XCTAssertEqual(disconnected.state, .offline)
        XCTAssertEqual(disconnected.hold, .disconnected)
        XCTAssertTrue(disconnected.autoConnect, "Disconnect isn't a permanent choice")
        XCTAssertEqual(disconnected.status.action, .connect)

        let (off, _) = try session()
        off.simulateSavedBoard(UUID())
        off.autoConnect = false
        off.becameActive()
        XCTAssertEqual(off.state, .offline)

        let (lost, store) = try session()
        let id = UUID()
        lost.simulateSavedBoard(id, lostPairing: true)
        lost.ensureConnection()
        lost.connect()
        lost.becameActive()
        XCTAssertEqual(lost.state, .offline)
        XCTAssertTrue(lost.hold == .pairing && lost.savedID == id)
        XCTAssertEqual(lost.status, .pairAgain)
        XCTAssertFalse(lost.canConnectForRide)
        XCTAssertEqual(store.string(forKey: "pairingLost"), id.uuidString)
        lost.disconnect(forget: true)
        XCTAssertEqual(lost.status, .newRider)
        XCTAssertNil(store.string(forKey: "pairingLost"))
    }

    @MainActor
    func testFirstLightChangeAsksOnceAndADemoNeverAsks() throws {
        let (live, _) = try session()
        let id = UUID()
        live.prefs.controllerRecords[id.uuidString] = ControllerRecord(.demo)
        live.simulateConnection(board: .demo, id: id)
        XCTAssertTrue(live.lightsNeedConfirmation)
        // This simulated link has no radio, so the tap can't go ahead. It says why instead of asking first.
        // RadioReplay covers the confirmation on a link that can change lights.
        XCTAssertNil(live.lightTap(.lights, to: 0))
        XCTAssertNotNil(live.notice)
        XCTAssertNotEqual(live.notice, "No change sent. Try again when the board is stopped.")
        XCTAssertNil(live.pending)
        XCTAssertTrue(live.lightsNeedConfirmation, "Refusing isn't an answer")
        let change = LightChange(field: .lights, value: 0, link: live.linkID)
        XCTAssertEqual(change.title, "Turn Beams off?")
        live.disconnect()

        let (demo, _) = try session()
        demo.preview()
        XCTAssertNil(demo.lightTap(.lights, to: 0))
        XCTAssertEqual(demo.board.byte(.lights), 0)
        XCTAssertEqual(demo.confirmations, 1)
        demo.change(.lights, to: 1, on: UUID())
        XCTAssertEqual(demo.board.byte(.lights), 0, "A tap from another link does nothing")
        demo.disconnect()
    }

    @MainActor
    func testChoosingABoardThatIsGoneSaysSo() throws {
        let (session, _) = try session()
        session.simulateFoundBoard()
        XCTAssertEqual(session.status, .choosing)
        session.pair(try XCTUnwrap(session.nearby.first).id)
        XCTAssertTrue(session.nearby.isEmpty)
        XCTAssertEqual(session.status, .notFound)
        XCTAssertNil(session.savedID)
    }

    @MainActor
    func testReducedModesAndOtherFirmwareNameTheReason() throws {
        let (reduced, _) = try session()
        var board = Snapshot.demo
        board.ingest(.modeCount, [2])
        reduced.simulateConnection(board: board, id: UUID())
        XCTAssertNil(reduced.baseline)
        XCTAssertFalse(reduced.canUnlock)
        XCTAssertEqual(reduced.controlLock(for: .mode, at: .now), .modes(2))

        let (older, _) = try session()
        board = .demo
        board.ingest(.firmware, Array("2.6.1".utf8))
        older.simulateConnection(board: board, id: UUID())
        XCTAssertEqual(older.controlLock(for: .lights, at: .now)?.text,
                       "Needs firmware 2.7.0–2.7.2. This board has 2.6.1.")
    }
}
#endif
