import Foundation

extension Field {
    var requiresModeRead: Bool { self == .mode || self == .modeCount || self == .speed || self == .charging }
}

extension Snapshot {
    /// The mode bytes this board offers. Two modes are Beginner and Expert, with Expert still sent as 2.
    var modeValues: [Int] {
        guard let count = byte(.modeCount) else { return [] }
        return count == 2 ? [0, 2] : Array(0..<min(count, Self.modes.count))
    }
    var modeNames: [String] { modeValues.map { Self.modes[$0] } }

    var selection: Int? {
        guard let index = byte(.mode), modeValues.contains(index) else { return nil }
        return index
    }

    /// The reported mode count when the reported mode isn't one of the board's modes, such as Hyper (4) on a
    /// controller that reports 4 modes. A retry can't help, so this is its own reason, not an old reading.
    var modeOutsideCount: Int? {
        guard let mode = byte(.mode), let count = byte(.modeCount), count >= 3, !modeValues.contains(mode) else { return nil }
        return count
    }

    func modeBlocker(baseline: ControllerRecord?, at time: Date) -> String? {
        guard let count = byte(.modeCount), let model = byte(.model) else {
            return "Waiting for the board…"
        }
        guard count >= 3 else { return "Only \(count) modes found. Controls are off." }
        guard [3, 4, 6].contains(model) else { return "Modes can’t be changed on this board." }
        guard knownBeamsFirmware else { return "Not supported on this board’s firmware." }
        if let count = modeOutsideCount { return ControlLock.modeOutside(count).text + "." }
        guard selection != nil, fresh(.mode, at: time, seconds: 12),
              fresh(.modeCount, at: time, seconds: 35) else {
            return "Waiting for the board…"
        }
        guard let baseline else { return "Reconnect to unlock modes." }
        guard ControllerRecord(self) == baseline else { return "Board changed. Controls are locked." }
        guard byte(.charging) != nil, fresh(.charging, at: time, seconds: 25) else { return "Waiting for the board…" }
        guard byte(.charging) == 0 else { return "Unplug the charger first." }
        guard stopped(at: time) else { return "Stop to change modes." }
        return nil
    }
}

// One user-confirmed choice. The generic accessory writer still rejects every vehicle field.
struct ModeRequest {
    let target: UInt8
    let original: Int
    let record: ControllerRecord

    init?(_ board: Snapshot, target: Int, baseline: ControllerRecord?, at time: Date) {
        guard let baseline, board.modeBlocker(baseline: baseline, at: time) == nil,
              let original = board.selection, original != target,
              board.modeValues.contains(target), let byte = UInt8(exactly: target) else { return nil }
        self.target = byte
        self.original = original
        record = baseline
    }

    func matches(_ board: Snapshot, at time: Date) -> Bool {
        board.modeBlocker(baseline: record, at: time) == nil && board.selection == original
    }
}

struct ModeTransaction {
    enum Step { case readCount, readMode, readCharger, readSpeed, writing, verifyMode, verifyCount, finished }
    enum Action: Equatable { case ignore, read(Field), write(UInt8), stop, confirmed }

    let request: ModeRequest
    private(set) var step = Step.readCount

    init(_ request: ModeRequest) { self.request = request }

    mutating func acknowledge() -> Action {
        guard step == .writing else { return .stop }
        step = .verifyMode
        return .read(.mode)
    }

    mutating func receive(_ field: Field, _ board: Snapshot, at time: Date) -> Action {
        switch step {
        case .readCount, .readMode, .readCharger, .readSpeed:
            guard board.modeBlocker(baseline: request.record, at: time) == nil, request.matches(board, at: time) else { return .stop }
            switch (step, field) {
            case (.readCount, .modeCount):
                step = .readMode
                return .read(.mode)
            case (.readMode, .mode):
                step = .readCharger
                return .read(.charging)
            case (.readCharger, .charging):
                step = .readSpeed
                return .read(.speed)
            case (.readSpeed, .speed):
                step = .writing
                return .write(request.target)
            default: return .ignore
            }
        case .writing:
            // An unsolicited mode notification never acknowledges a write.
            return .ignore
        case .verifyMode, .verifyCount:
            // Once sent, only the read-back of the target on the same controller is proof, as for Beams since
            // build 17. Parked and fresh readings guarded the write. Requiring them again would expire with the
            // 3 s speed limit, because no poll runs during a command, and turn a slow acknowledgement into a
            // false alarm. Link, trust, foreground and no ride are still checked before every read.
            guard ControllerRecord(board) == request.record, board.selection == Int(request.target) else { return .stop }
            guard step == .verifyMode else {
                guard field == .modeCount else { return .ignore }
                step = .finished
                return .confirmed
            }
            guard field == .mode else { return .ignore }
            step = .verifyCount
            return .read(.modeCount)
        case .finished: return .ignore
        }
    }
}
