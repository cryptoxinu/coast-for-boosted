import Foundation

/// A single intentional setting, checked against live reads before and after the command.
struct BeamsTransaction {
    enum Action: Equatable {
        /// `recheck` waits until its offset from the send has passed, then reads the field again.
        case read(Field), recheck(Field), write(Field, UInt8), confirmed, stop
    }

    /// After a write without response, the extra read-backs allowed while the field still shows its
    /// old value, as offsets from the send. They run on the 1 s clock, so the last proof can arrive
    /// 3–4 s after the send. The Beams module may apply a Write Command late. Nothing is ever resent.
    static let recheckOffsets: [TimeInterval] = [1, 2, 3]
    static var rechecks: Int { recheckOffsets.count }
    /// The command deadline after a write without response covers every recheck.
    static var readBackWindow: TimeInterval { (recheckOffsets.last ?? 0) + 2 }

    let field: Field
    let target: UInt8
    let original: Int
    private let power: Int
    private let record: ControllerRecord
    private(set) var action: Action = .read(.lights)
    private(set) var sent = false
    /// The write had no acknowledgement, so only a matching read-back proves it.
    private(set) var unacknowledged = false
    private(set) var rechecked = 0
    private(set) var sentAt: Date?

    init?(_ field: Field, target: UInt8, board: Snapshot, baseline: ControllerRecord?, at time: Date) {
        guard let baseline, baseline == ControllerRecord(board),
              board.canUseBeams(at: time), board.permits(field, [target]),
              let original = board.byte(field), original != Int(target),
              let power = board.byte(.lights) else { return nil }
        self.field = field
        self.target = target
        self.original = original
        self.power = power
        self.record = baseline
    }

    mutating func receive(_ received: Field, board: Snapshot, at time: Date) {
        guard case .read(received) = action else { return }
        guard ControllerRecord(board) == record else { action = .stop; return }
        if sent {
            // Once sent, only the read-back of the exact target is proof. Parked and fresh readings
            // guarded the send. Requiring them again would expire with the 3 s speed limit, because
            // no poll runs during a command, and turn a late-applied change into a false alarm.
            guard received == field else { action = .stop; return }
            if board.byte(field) == Int(target) {
                action = .confirmed
            } else if unacknowledged, board.byte(field) == original, rechecked < Self.rechecks {
                // A write without response may not have been applied when the first read arrives.
                action = .recheck(field)
            } else {
                action = .stop
            }
            return
        }
        guard board.canUseBeams(at: time), board.permits(field, [target]),
              board.byte(.lights) == power, board.byte(field) == original else { action = .stop; return }
        switch received {
        case .lights: action = .read(field == .lights ? .charging : field)
        case field: action = .read(.charging)
        case .charging: action = .read(.speed)
        case .speed: action = .write(field, target)
        default: action = .stop
        }
    }

    /// `acknowledged` is false for a write without response. Its read-back is then the only proof.
    mutating func markSent(acknowledged: Bool = true, at time: Date = .now) -> Bool {
        guard case .write = action, !sent else { return false }
        sent = true
        sentAt = time
        unacknowledged = !acknowledged
        return true
    }

    mutating func acknowledge() {
        guard case .write = action, sent else { action = .stop; return }
        action = .read(field)
    }

    /// Whether the next recheck's offset from the send has passed.
    func recheckDue(at time: Date) -> Bool {
        guard case .recheck = action, let sentAt, rechecked < Self.rechecks else { return false }
        return time.timeIntervalSince(sentAt) >= Self.recheckOffsets[rechecked]
    }

    mutating func recheck() {
        guard case .recheck(let field) = action else { return }
        rechecked += 1
        action = .read(field)
    }
}

/// The first reason the board's own readings rule out a Beams change, in the rider's words.
enum BeamsBlocker: Equatable {
    case unread(Field), stale(Field), unknownValue(Field), unsupportedValue(Field)
    case firmware(String), modes, charging, moving, notStopped
    /// The reported mode is at or above the reported mode count.
    case modeOutside(mode: Int, count: Int)

    var notice: String {
        switch self {
        case .unread(let field): "Couldn’t read \(field.label). Try again."
        case .stale(.lights): "Lights reading is old. Try again."
        case .stale(.charging): "Charging reading is old. Try again."
        case .stale(.speed): "Speed reading is old. Try again."
        case .stale: "Mode reading is old. Try again."
        case .unknownValue(let field): "\(field.label) shows a value Coast doesn’t change."
        case .unsupportedValue(let field): "\(field.label) can’t be set to that."
        case .firmware(let version): ControlLock.firmware(version).text
        case .modes: "Too few modes found. Controls are off."
        case .modeOutside(_, let count): ControlLock.modeOutside(count).text + "."
        case .charging: "Charging."
        case .moving: "Board moving."
        case .notStopped: "Checking the board is stopped. Try again."
        }
    }

    var detail: String {
        switch self {
        case .unread(let field): "no \(field.label.lowercased()) reading"
        case .stale(let field): "\(field.label.lowercased()) reading expired"
        case .unknownValue(let field): "unknown \(field.label.lowercased()) value"
        case .unsupportedValue: "target outside the allowed values"
        case .firmware(let version): "firmware \(version)"
        case .modes: "mode count below 3"
        case .modeOutside(let mode, let count): "mode \(mode) outside \(count) reported modes"
        case .charging: "charging"
        case .moving: "moving"
        case .notStopped: "not stopped long enough"
        }
    }
}

extension Snapshot {
    /// Mirrors `canUseBeams` and `permits`, in the order a rider can act on. Nil means they would pass.
    func beamsBlocker(_ field: Field, target: UInt8?, at time: Date) -> BeamsBlocker? {
        for check in [Field.model, .firmware, .lights, field] {
            guard values[check] == nil else { continue }
            return dates[check] == nil ? .unread(check) : .stale(check)
        }
        if !knownBeamsFirmware { return .firmware(display(.firmware)) }
        if (byte(.lights) ?? 0) > 2 { return .unknownValue(.lights) }
        if !permits(field, [0]) && !permits(field, [1]) { return .unknownValue(field) }
        if let target, !permits(field, [target]) { return .unsupportedValue(field) }
        guard let count = byte(.modeCount), fresh(.modeCount, at: time, seconds: 35) else { return .stale(.modeCount) }
        guard count >= 3 else { return .modes }
        if let mode = byte(.mode), modeOutsideCount != nil { return .modeOutside(mode: mode, count: count) }
        guard let mode = byte(.mode), mode < count, fresh(.mode, at: time, seconds: 35) else { return .stale(.mode) }
        if isCharging == true { return .charging }
        guard byte(.charging) == 0, fresh(.charging, at: time, seconds: 25) else { return .stale(.charging) }
        if let speed = stockMPH, speed != 0 { return .moving }
        guard fresh(.lights, at: time, seconds: 12) else { return .stale(.lights) }
        guard fresh(.speed, at: time) else { return .stale(.speed) }
        return stopped(at: time) ? nil : .notStopped
    }
}

/// A Beams change that didn't start: a short line for the rider and a technical one for Readings.
struct ControlRefusal: Equatable {
    let notice: String
    let detail: String

    init(_ field: Field, notice: String, detail: String) {
        self.notice = notice
        self.detail = "Beams · \(field.label) · \(detail)"
    }
}

/// A light change waiting for the one-time confirmation, tied to the link it was tapped on.
struct LightChange: Identifiable {
    let id = UUID()
    let field: Field
    let value: Int
    let link: UUID

    var title: String { field == .lights ? "Turn Beams \(value == 1 ? "on" : "off")?" : "Change lights?" }
    var action: String { field == .lights ? "Turn \(value == 1 ? "On" : "Off")" : "Change" }
}

extension BoardSession {
    /// Sends the tap, or returns it when this board still needs its first confirmation.
    /// A tap that can't go ahead says why at once, before asking for any confirmation.
    func lightTap(_ field: Field, to value: Int) -> LightChange? {
        if let refusal = beamsRefusal(field, to: value, on: linkID) {
            showRefusal(refusal)
            return nil
        }
        if lightsNeedConfirmation { return LightChange(field: field, value: value, link: linkID) }
        change(field, to: value, on: linkID)
        return nil
    }
}
