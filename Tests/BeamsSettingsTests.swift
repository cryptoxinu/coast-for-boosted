import XCTest
@testable import Coast

/// Reported on a real board: brightness, startup and blink did nothing and every failure said
/// "Try again when the board is stopped". These pin the real reasons and the read-back proof.
final class BeamsSettingsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func parked() -> Snapshot {
        var board = Snapshot.demo
        for field in Snapshot.demo.values.keys { board.ingest(field, Snapshot.demo.values[field]!, at: now.addingTimeInterval(-2)) }
        board.ingest(.speed, [0, 0], at: now)
        return board
    }

    func testDiagnosticsNameEveryWriteProperty() {
        let only = FieldAccess(readable: true, updates: false, acknowledgedWrite: false, unacknowledgedWrite: true)
        XCTAssertEqual(only.channels, "Read · Write without response offered")
        XCTAssertEqual(only.properties, "Read, Write without response")
        let lights = FieldAccess(readable: true, updates: true, acknowledgedWrite: true)
        XCTAssertEqual(lights.properties, "Read, Notify, Write")
        XCTAssertEqual(FieldAccess(readable: false, updates: false, acknowledgedWrite: false).properties, "None")
        var board = Snapshot.demo
        board.ingest(.brightness, [80])
        let report = board.report(access: [.brightness: only], simulated: false)
        XCTAssertTrue(report.contains("Brightness · 80% (Read · Write without response offered)"), report)
    }

    func testParkedBoardHasNoBlocker() {
        let board = parked()
        XCTAssertTrue(board.canUseBeams(at: now))
        for (field, target): (Field, UInt8) in [(.brightness, 50), (.startup, 1), (.pattern, 0), (.lights, 0)] {
            XCTAssertNil(board.beamsBlocker(field, target: target, at: now), field.label)
        }
    }

    func testEachBlockerIsNamed() {
        func blocker(_ change: (inout Snapshot) -> Void, _ field: Field = .brightness, target: UInt8 = 50) -> BeamsBlocker? {
            var board = parked()
            change(&board)
            return board.beamsBlocker(field, target: target, at: now)
        }
        XCTAssertEqual(blocker({ $0.ingest(.charging, [1], at: self.now) }), .charging)
        XCTAssertEqual(blocker({ $0.ingest(.speed, [0x28, 0x0a], at: self.now) }), .moving)
        XCTAssertEqual(blocker({ $0.ingest(.startup, [0, 0], at: self.now) }, .startup, target: 1), .unread(.startup))
        XCTAssertEqual(blocker({ $0.ingest(.pattern, [2], at: self.now) }, .pattern, target: 0), .unknownValue(.pattern))
        XCTAssertEqual(blocker({ $0.ingest(.lights, [6], at: self.now) }), .unknownValue(.lights))
        XCTAssertEqual(blocker({ _ in }, target: 42), .unsupportedValue(.brightness))
        XCTAssertEqual(blocker({ $0.ingest(.firmware, Array("v2.3.3".utf8)) }), .firmware("v2.3.3"))
        XCTAssertEqual(blocker({ $0.ingest(.modeCount, [2], at: self.now) }), .modes)
        // Expired readings are stale, not missing, and the rider is told which one.
        var board = parked()
        board.expireTelemetry(at: now.addingTimeInterval(13), parked: true)
        XCTAssertEqual(board.beamsBlocker(.brightness, target: 50, at: now.addingTimeInterval(13)), .stale(.lights))
        board = parked()
        XCTAssertEqual(board.beamsBlocker(.brightness, target: 50, at: now.addingTimeInterval(4)), .stale(.speed))
        board = parked()
        board.ingest(.speed, [1, 0], at: now.addingTimeInterval(-1))
        board.ingest(.speed, [0, 0], at: now)
        XCTAssertEqual(board.beamsBlocker(.brightness, target: 50, at: now), .notStopped, "Just stopped")
    }

    func testNoticesAreShortAndSpecific() {
        XCTAssertEqual(BeamsBlocker.moving.notice, "Board moving.")
        XCTAssertEqual(BeamsBlocker.charging.notice, "Charging.")
        XCTAssertEqual(BeamsBlocker.stale(.lights).notice, "Lights reading is old. Try again.")
        XCTAssertEqual(BeamsBlocker.unread(.brightness).notice, "Couldn’t read Brightness. Try again.")
        let refusal = ControlRefusal(.brightness, notice: "Brightness can’t be changed on this board.", detail: "properties: Read")
        XCTAssertEqual(refusal.detail, "Beams · Brightness · properties: Read")
        for blocker: BeamsBlocker in [.moving, .charging, .stale(.charging), .stale(.mode), .notStopped, .modes] {
            XCTAssertFalse(blocker.notice.contains("when the board is stopped"))
        }
    }

    func testWriteWithoutResponseNeedsAMatchingReadBack() throws {
        var board = parked()
        var change = try XCTUnwrap(BeamsTransaction(.brightness, target: 50, board: board, baseline: ControllerRecord(board), at: now))
        for check: Field in [.lights, .brightness, .charging, .speed] { change.receive(check, board: board, at: now) }
        XCTAssertTrue(change.markSent(acknowledged: false))
        XCTAssertTrue(change.unacknowledged)
        change.acknowledge()
        XCTAssertEqual(change.action, .read(.brightness))
        // The old value may still be there. Read again on the next tick, at most twice.
        for attempt in 1...BeamsTransaction.rechecks {
            change.receive(.brightness, board: board, at: now)
            XCTAssertEqual(change.action, .recheck(.brightness))
            change.recheck()
            XCTAssertEqual(change.action, .read(.brightness))
            XCTAssertEqual(change.rechecked, attempt)
        }
        var exhausted = change
        exhausted.receive(.brightness, board: board, at: now)
        XCTAssertEqual(exhausted.action, .stop)
        var wrong = change
        board.ingest(.brightness, [35], at: now)
        wrong.receive(.brightness, board: board, at: now)
        XCTAssertEqual(wrong.action, .stop, "A third value is never taken as proof")
        board.ingest(.brightness, [50], at: now)
        change.receive(.brightness, board: board, at: now)
        XCTAssertEqual(change.action, .confirmed)
    }

    /// Review S3: rechecks run at fixed offsets from the send, over about 3 s, and once sent only the
    /// read-back of the exact target is proof, even after the 3 s speed reading has expired.
    func testWriteWithoutResponseRechecksAreSpacedFromTheSend() throws {
        var board = parked()
        var change = try XCTUnwrap(BeamsTransaction(.brightness, target: 50, board: board, baseline: ControllerRecord(board), at: now))
        for check: Field in [.lights, .brightness, .charging, .speed] { change.receive(check, board: board, at: now) }
        XCTAssertTrue(change.markSent(acknowledged: false, at: now))
        change.acknowledge()
        XCTAssertEqual(BeamsTransaction.recheckOffsets, [1, 2, 3])
        for (index, offset) in BeamsTransaction.recheckOffsets.enumerated() {
            change.receive(.brightness, board: board, at: now.addingTimeInterval(offset - 1))
            XCTAssertEqual(change.action, .recheck(.brightness))
            XCTAssertFalse(change.recheckDue(at: now.addingTimeInterval(offset - 0.1)), "Recheck \(index + 1) waits for its offset")
            XCTAssertTrue(change.recheckDue(at: now.addingTimeInterval(offset)))
            change.recheck()
        }
        let late = now.addingTimeInterval(3.6)
        board.expireTelemetry(at: late, parked: true)
        XCTAssertFalse(board.canUseBeams(at: late), "Speed has expired")
        var unapplied = change
        unapplied.receive(.brightness, board: board, at: late)
        XCTAssertEqual(unapplied.action, .stop, "Every recheck used: unconfirmed, never resent")
        XCTAssertFalse(unapplied.markSent(acknowledged: false, at: late))
        board.ingest(.brightness, [50], at: late)
        change.receive(.brightness, board: board, at: late)
        XCTAssertEqual(change.action, .confirmed, "Applied 3.6 s after the send")
    }

    func testTheChecksBeforeTheSendStillNeedAParkedFreshBoard() throws {
        var board = parked()
        var change = try XCTUnwrap(BeamsTransaction(.brightness, target: 50, board: board, baseline: ControllerRecord(board), at: now))
        change.receive(.lights, board: board, at: now)
        board.expireTelemetry(at: now.addingTimeInterval(4), parked: true)
        change.receive(.brightness, board: board, at: now.addingTimeInterval(4))
        XCTAssertEqual(change.action, .stop)
    }

    func testAcknowledgedWriteNeverRechecks() throws {
        let board = parked()
        var change = try XCTUnwrap(BeamsTransaction(.startup, target: 1, board: board, baseline: ControllerRecord(board), at: now))
        for check: Field in [.lights, .startup, .charging, .speed] { change.receive(check, board: board, at: now) }
        XCTAssertTrue(change.markSent())
        XCTAssertFalse(change.unacknowledged)
        change.acknowledge()
        change.receive(.startup, board: board, at: now)
        XCTAssertEqual(change.action, .stop)
        change.recheck()
        XCTAssertEqual(change.action, .stop)
    }

    func testBrightnessStillAcceptsAFullByteStartingPoint() {
        var board = parked()
        board.ingest(.brightness, [255], at: now)
        XCTAssertNil(board.beamsBlocker(.brightness, target: 50, at: now))
        XCTAssertEqual(board.display(.brightness), "Unknown (255)")
    }
}
