import CoreBluetooth
import Foundation

/// Where the one board link is. Each deadline lives in the phase it limits, so a scan,
/// a connection and a command can never share or inherit a timer.
enum LinkPhase: Equatable {
    case idle
    case scanning(deadline: Date)
    /// The saved board is wanted, but the radio, a closing link or a retry delay comes first.
    case waiting(retryAt: Date?)
    /// A pending request to the saved board has no deadline. iOS completes it when the board appears.
    case connecting(deadline: Date?)
    case services(deadline: Date)
    case fields(deadline: Date)
    case live(since: Date)
    case demo

    var link: Link {
        switch self {
        case .idle: .offline
        case .scanning: .scanning
        case .waiting, .connecting, .services, .fields: .connecting
        case .live: .live
        case .demo: .demo
        }
    }

    var stage: ConnectionStage {
        switch self {
        case .services: .services
        case .fields, .live, .demo: .fields
        default: .connecting
        }
    }

    var deadline: Date? {
        switch self {
        case .scanning(let date), .services(let date), .fields(let date): date
        case .connecting(let date): date
        default: nil
        }
    }

    /// Interruptions such as the iOS pairing sheet don't count against the board.
    func postponed(by seconds: TimeInterval) -> Self {
        switch self {
        case .scanning(let date): .scanning(deadline: date + seconds)
        case .connecting(let date): .connecting(deadline: date.map { $0 + seconds })
        case .services(let date): .services(deadline: date + seconds)
        case .fields(let date): .fields(deadline: date + seconds)
        default: self
        }
    }
}

/// The only reasons Coast stops looking for the saved board. Losing or closing a link is not one.
enum ReconnectHold: Equatable {
    case none, disconnected, pairing, changed
}

/// A finished attempt that needs the rider. Quiet retries never set one.
enum LinkFailure: Equatable {
    case notFound, noReply, unsupported, pairing
}

/// Like the original app, try again about a second after a drop. Later retries wait longer,
/// so a board that keeps failing isn't hammered. Each retry is a request that iOS keeps pending.
struct RetryLadder {
    static let delays: [TimeInterval] = [1, 2, 5, 15]
    private var step = 0

    mutating func next() -> TimeInterval {
        defer { step = min(step + 1, Self.delays.count - 1) }
        return Self.delays[step]
    }

    mutating func reset() { step = 0 }
}

/// Decides when an error means the pairing is gone. Range, power and timeout errors never count.
struct PairingEvidence {
    private var refusals = 0
    private var encryptionTimeouts = 0
    private var missingServices = 0

    mutating func observe(_ error: Error?) -> Bool {
        switch error.flatMap(PairingIssue.init) {
        case .removed: return true
        case .protectedRead:
            refusals += 1
            return refusals >= 2
        case .encryption:
            encryptionTimeouts += 1
            return encryptionTimeouts >= 3
        case nil: return false
        }
    }

    /// An unpaired board can hide its own services.
    mutating func observeMissingService() -> Bool {
        missingServices += 1
        return missingServices >= 2
    }

    mutating func reset() { self = Self() }
}

/// Cancelling is asynchronous. A missing callback must not block the next connection for good.
struct ClosingLink {
    let device: CBPeripheral
    let deadline: Date

    @MainActor func finished(at now: Date) -> Bool { device.state == .disconnected || now >= deadline }
}

/// How far the current link can be trusted. Derived from live readings, never stored.
enum LinkTrust: CaseIterable {
    /// No saved record, or this link hasn't matched it yet.
    case inspection
    /// The record was copied from this link, so a match proves nothing. Read-only until the next link.
    case recorded
    /// A complete read on this link equals a record saved from an earlier one.
    case verified

    var subscriptionsAllowed: Bool { self == .verified }
    var settingsAllowed: Bool { self == .verified }
}

/// A command input must never notify while parked: Core Bluetooth delivers replies and
/// notifications through the same callback. Controls are off during a ride, so more fields may notify.
struct SubscriptionPlan {
    let trust: LinkTrust
    let recording: Bool
    var background = false
    var inspecting = false
    var lowPower = false

    func wants(_ field: Field, readable: Bool) -> Bool {
        guard trust.subscriptionsAllowed else { return false }
        switch field {
        case .battery, .odometer: return true
        case .speed, .charging, .mode: return recording || !readable
        case .modeCount: return !readable
        // Weights the ride's energy by section. Coast doesn't poll for it.
        case .power: return recording || (!readable && inspecting && !background && !lowPower)
        default: return false
        }
    }
}

/// Outstanding and deferred reads for one link. At most one request per field.
struct ReadSchedule {
    static let limit: TimeInterval = 12
    private var started: [Field: Date] = [:]
    private var retryAt: [Field: Date] = [:]
    private var failures: [Field: Int] = [:]

    var pending: Set<Field> { Set(started.keys) }
    func isPending(_ field: Field) -> Bool { started[field] != nil }

    func mayStart(_ field: Field, at now: Date) -> Bool {
        started[field] == nil && (retryAt[field].map { $0 <= now } ?? true)
    }

    mutating func begin(_ field: Field, at now: Date) { started[field] = now }

    @discardableResult
    mutating func finish(_ field: Field) -> Bool { started.removeValue(forKey: field) != nil }

    mutating func record(_ field: Field, succeeded: Bool, at now: Date) {
        guard !succeeded else {
            failures[field] = nil
            retryAt[field] = nil
            return
        }
        let count = (failures[field] ?? 0) + 1
        failures[field] = count
        let quick = field == .speed || field == .odometer ? 3 : 1
        retryAt[field] = now + (count <= quick ? 2 : 15)
    }

    mutating func retryNow(_ field: Field) { retryAt[field] = nil }

    func stalled(at now: Date) -> [Field] {
        Field.allCases.filter { started[$0].map { now.timeIntervalSince($0) > Self.limit } == true }
    }

    mutating func postpone(by seconds: TimeInterval, now: Date) {
        started = started.mapValues { min(now, $0 + seconds) }
    }
}

/// One rider tap on one link. It is discarded with the link and never replayed.
struct BoardCommand {
    enum Work { case beams(BeamsTransaction), mode(ModeTransaction) }

    var work: Work
    let link: UUID
    /// Can only move later, and only after a write without response, so its read-backs fit.
    var deadline: Date
    /// Reads already in flight when the rider tapped. Their replies are not evidence.
    var draining: Set<Field>
    var sent = false

    var field: Field {
        switch work {
        case .beams(let transaction): transaction.field
        case .mode: .mode
        }
    }

    /// The snapshot check the command started from, with no "already pending" gate.
    func stillReady(_ board: Snapshot, at time: Date) -> Bool {
        switch work {
        case .beams(let t): board.canUseBeams(at: time) && board.permits(t.field, [t.target])
        case .mode(let t): t.request.matches(board, at: time)
        }
    }
}

/// The last readings from the saved board, shown with their age while it isn't connected.
struct LastReading: Codable, Equatable {
    let board: UUID
    let battery: Int
    let miles: Double?
    let date: Date
    /// The mode and training source the board reported with that charge. Optional, so older saved data decodes.
    var mode: Int? = nil
    var source: String? = nil
}
