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

    func modeBlocker(baseline: ControllerRecord?, at time: Date) -> String? {
        guard let count = byte(.modeCount), let model = byte(.model) else {
            return "Waiting for the board…"
        }
        guard count >= 3 else { return "Only \(count) modes found. Controls are off." }
        guard [3, 4, 6].contains(model) else { return "Modes can’t be changed on this board." }
        guard knownBeamsFirmware else { return "Not supported on this board’s firmware." }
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
        guard board.modeBlocker(baseline: request.record, at: time) == nil else { return .stop }
        switch step {
        case .readCount, .readMode, .readCharger, .readSpeed:
            guard request.matches(board, at: time) else { return .stop }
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
        case .verifyMode:
            guard field == .mode else { return .ignore }
            guard board.selection == Int(request.target) else { return .stop }
            step = .verifyCount
            return .read(.modeCount)
        case .verifyCount:
            guard board.selection == Int(request.target) else { return .stop }
            guard field == .modeCount else { return .ignore }
            step = .finished
            return .confirmed
        case .finished: return .ignore
        }
    }
}
