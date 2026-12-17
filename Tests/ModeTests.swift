import XCTest
@testable import Coast

final class ModeTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 900000)
    private func stationary(_ count: UInt8 = 4) -> Snapshot {
        var board = Snapshot.demo
        board.ingest(.modeCount, [count], at: now)
        board.ingest(.mode, [2], at: now)
        board.ingest(.charging, [0], at: now)
        board.ingest(.speed, [0, 0], at: now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0], at: now)
        return board
    }

    func testModesComeFromCountRegardlessOfIdentity() {
        var board = stationary()
        XCTAssertEqual(board.modeNames, ["Beginner", "Eco", "Expert", "Pro"])
        board.ingest(.model, [4])
        board.ingest(.modeCount, [3])
        XCTAssertEqual(board.modeNames, ["Beginner", "Eco", "Expert"])
        board.ingest(.modeCount, [5])
        XCTAssertEqual(board.modeNames.last, "Hyper")
        board.ingest(.modeCount, [6])
        XCTAssertTrue(board.modeNames.isEmpty)
        XCTAssertNil(board.modeName)
    }

    func testModeRequestRejectsStaleMovingReducedOrChangedBoards() throws {
        let board = stationary()
        let baseline = try XCTUnwrap(ControllerRecord(board))
        XCTAssertNil(ModeRequest(board, target: 4, baseline: baseline, at: now))
        XCTAssertNil(ModeRequest(board, target: 2, baseline: baseline, at: now))
        XCTAssertNil(ModeRequest(board, target: 3, baseline: nil, at: now))
        XCTAssertNil(ModeRequest(board, target: 3, baseline: baseline, at: now.addingTimeInterval(5)))
        let request = try XCTUnwrap(ModeRequest(board, target: 3, baseline: baseline, at: now))
        XCTAssertEqual(request.target, 3)
        for (key, bytes): (Field, [UInt8]) in [(.charging, [1]), (.speed, [1, 0]), (.mode, [1]),
            (.modeCount, [5]), (.modeCount, [2]), (.modeCount, []), (.firmware, []), (.model, [4])] {
            var next = board
            next.ingest(key, bytes, at: now)
            XCTAssertFalse(request.matches(next, at: now))
        }
        let reduced = stationary(2)
        XCTAssertNil(ModeRequest(reduced, target: 1, baseline: ControllerRecord(reduced), at: now))
    }

    func testModeTransactionRequiresCountSpeedAckAndReadback() throws {
        var board = stationary()
        let request = try XCTUnwrap(ModeRequest(board, target: 3, baseline: ControllerRecord(board), at: now))
        var transaction = ModeTransaction(request)
        XCTAssertEqual(transaction.step, .readCount)
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .ignore)
        XCTAssertEqual(transaction.receive(.modeCount, board, at: now), .read(.mode))
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .read(.charging))
        var charging = board
        charging.ingest(.charging, [1], at: now)
        var blocked = transaction
        XCTAssertEqual(blocked.receive(.charging, charging, at: now), .stop)
        XCTAssertEqual(transaction.receive(.charging, board, at: now), .read(.speed))
        XCTAssertEqual(transaction.receive(.speed, board, at: now), .write(3))
        board.ingest(.mode, [3], at: now)
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .ignore)
        XCTAssertEqual(transaction.acknowledge(), .read(.mode))
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .read(.modeCount))
        var changed = board
        changed.ingest(.modeCount, [3], at: now)
        var failure = transaction
        XCTAssertEqual(failure.receive(.modeCount, changed, at: now), .stop)
        XCTAssertEqual(transaction.receive(.modeCount, board, at: now), .confirmed)
    }

    func testModeTransactionStopsOnMotionOrWrongReadback() throws {
        var board = stationary(5)
        let request = try XCTUnwrap(ModeRequest(board, target: 4, baseline: ControllerRecord(board), at: now))
        var transaction = ModeTransaction(request)
        XCTAssertEqual(transaction.receive(.modeCount, board, at: now), .read(.mode))
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .read(.charging))
        var charging = board
        charging.ingest(.charging, [1], at: now)
        var blocked = transaction
        XCTAssertEqual(blocked.receive(.charging, charging, at: now), .stop)
        XCTAssertEqual(transaction.receive(.charging, board, at: now), .read(.speed))
        var copy = transaction
        XCTAssertEqual(transaction.receive(.speed, board, at: now), .write(4))
        XCTAssertEqual(transaction.acknowledge(), .read(.mode))
        XCTAssertEqual(transaction.receive(.mode, board, at: now), .stop)
        board.ingest(.speed, [1,0], at: now)
        XCTAssertEqual(copy.receive(.speed, board, at: now), .stop)
    }
}

extension ModeTests {
    func testAllSlotNumbersAreBoundedByCount() {
        for count: UInt8 in 1...5 {
            var board = stationary(count)
            board.ingest(.mode, [0], at: now)
            for index in -1...255 {
                let request = ModeRequest(board, target: index, baseline: ControllerRecord(board), at: now)
                XCTAssertEqual(request != nil, count >= 3 && index > 0 && index < Int(count))
            }
            board.expireTelemetry(at: now.addingTimeInterval(36))
            XCTAssertTrue(board.modeNames.isEmpty)
        }
    }

    @MainActor
    func testDemoSelectionIsBoundToSessionAndBlockedWhileRecording() throws {
        let suite = "ModeTests.\(UUID())"
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: storage)
        session.preview()
        let old = session.linkID
        session.disconnect()
        session.preview()
        session.selectMode(3, on: old, from: 2, count: 5, confirmed: true)
        XCTAssertEqual(session.board.selection, 2)
        session.beginRide()
        XCTAssertNotNil(session.active)
        session.selectMode(3, on: session.linkID, from: 2, count: 5, confirmed: true)
        XCTAssertEqual(session.board.selection, 2)
        session.endRide()
        session.selectMode(3, on: session.linkID, from: 2, count: 5, confirmed: false)
        XCTAssertEqual(session.board.selection, 2, "A mode change without the rider's confirmation is refused")
        session.selectMode(3, on: session.linkID, from: 2, count: 5, confirmed: true)
        XCTAssertEqual(session.board.selection, 3)
        XCTAssertEqual(session.board.byte(.modeCount), 5)
        XCTAssertNil(session.pending)
        session.disconnect()
        XCTAssertNil(storage.data(forKey: "garage"))
    }
}
