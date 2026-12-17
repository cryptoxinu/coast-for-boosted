import CoreBluetooth
import Foundation

enum PairingIssue {
    case removed, protectedRead, encryption

    init?(_ error: Error) {
        let ns = error as NSError
        if ns.domain == CBErrorDomain, ns.code == CBError.Code.peerRemovedPairingInformation.rawValue {
            self = .removed
        } else if ns.domain == CBErrorDomain, ns.code == CBError.Code.encryptionTimedOut.rawValue {
            self = .encryption
        } else if ns.domain == CBATTErrorDomain,
                  [CBATTError.Code.insufficientAuthentication, .insufficientAuthorization,
                   .insufficientEncryption, .insufficientEncryptionKeySize].contains(where: { $0.rawValue == ns.code }) {
            self = .protectedRead
        } else { return nil }
    }
}

enum ConnectionStage {
    case connecting, services, fields
}

enum ScanIssue: Equatable {
    case off, permission, unsupported

    init?(state: CBManagerState) {
        switch state {
        case .poweredOff: self = .off
        case .unauthorized: self = .permission
        case .unsupported: self = .unsupported
        case .unknown, .resetting, .poweredOn: return nil
        @unknown default: self = .unsupported
        }
    }
}

struct BoardScan {
    static let duration = 20
    let start: Date
    var deadline: Date { start.addingTimeInterval(Double(Self.duration)) }

    func secondsLeft(at time: Date) -> Int {
        Int(min(Double(Self.duration), max(0, deadline.timeIntervalSince(time))).rounded(.up))
    }

    func acceptsResults(at time: Date) -> Bool { time >= start && time < deadline }
}

enum ConnectionStart: Equatable {
    case connect, wait, discover, busy

    init(_ state: CBPeripheralState, fromSystemList: Bool = false) {
        switch state {
        case .disconnected: self = .connect
        case .connecting: self = .wait
        case .connected: self = fromSystemList ? .connect : .discover
        case .disconnecting: self = .busy
        @unknown default: self = .busy
        }
    }
}

/// The first read can bring up the system pairing sheet. Hold the rest until
/// the board returns a recognized model, regardless of service callback order.
struct InitialReads {
    private var started = Set<Field>()
    private var outstanding = Set<Field>()

    var awaitingResponse: Bool { !outstanding.isEmpty }

    mutating func received(_ field: Field) {
        outstanding.remove(field)
    }

    mutating func next(readable: Set<Field>, recognized: Bool) -> [Field] {
        let candidates = recognized ? Field.allCases : [.model]
        let batch = candidates.filter { readable.contains($0) && started.insert($0).inserted }
        outstanding.formUnion(batch)
        return batch
    }
}

/// Service discovery has no request ID. Drain an obsolete discovery callback
/// before issuing a replacement, and match later callbacks by object identity.
struct BoardServices {
    static let supported = Set(Field.allCases.map(\.service))
    private var invalidated: [CBService] = []
    private var selected: [CBService] = []
    private var expected: [String: CBService] = [:]
    private var draining: [Field: (handle: CBCharacteristic, deadline: Date)] = [:]
    private var inFlight = false
    private var queued = true
    private(set) var refreshes = 0

    mutating func start() -> Bool {
        guard queued, !inFlight else { return false }
        if !invalidated.isEmpty { refreshes += 1 }
        queued = false
        inFlight = true
        return true
    }

    enum Result { case ignore, rediscover, accept }

    mutating func finish() -> Result {
        guard inFlight else { return .ignore }
        inFlight = false
        return queued ? .rediscover : .accept
    }

    mutating func invalidate(_ services: [CBService]) -> Bool {
        let changed = services.filter { service in
            isCurrent(service) && Self.supported.contains(service.uuid.uuidString) &&
                (inFlight || selected.isEmpty || selected.contains { $0 === service })
        }
        guard !changed.isEmpty else { return false }
        invalidated.append(contentsOf: changed)
        for service in changed {
            expected[service.uuid.uuidString] = nil
        }
        // Multiple callbacks can describe different parts of the old database.
        if refreshes > 0 && inFlight { return false }
        queued = true
        return true
    }

    // Core Bluetooth may reuse a characteristic on an unaffected service.
    // Drain its old callback before issuing a new read on that exact handle.
    mutating func retire(_ field: Field, characteristic: CBCharacteristic, at now: Date = .now) {
        draining[field] = (characteristic, now.addingTimeInterval(12))
    }

    func isDraining(_ field: Field, _ characteristic: CBCharacteristic?) -> Bool {
        guard let characteristic else { return false }
        return draining[field]?.handle === characteristic
    }

    func stalledDrain(_ handles: [Field: CBCharacteristic], at time: Date) -> Field? {
        Field.allCases.first { field in
            guard let retired = draining[field], handles[field] === retired.handle else { return false }
            return retired.deadline <= time
        }
    }

    mutating func discardOldReply(_ characteristic: CBCharacteristic) -> Bool {
        guard let field = draining.first(where: { $0.value.handle === characteristic })?.key else { return false }
        draining[field] = nil
        return true
    }

    private func isCurrent(_ service: CBService) -> Bool {
        !invalidated.contains { $0 === service }
    }

    mutating func select(_ services: [CBService]) -> [CBService]? {
        let usable = services.filter { isCurrent($0) && Self.supported.contains($0.uuid.uuidString) }
        let ids = usable.map(\.uuid.uuidString)
        guard ids.contains(Field.vehicle), Set(ids).count == usable.count else { return nil }
        selected = usable
        expected = expected.filter { _, service in usable.contains { $0 === service } }
        return usable
    }

    mutating func requestCharacteristics(for service: CBService) -> Bool {
        guard selected.contains(where: { $0 === service }), isCurrent(service),
              expected[service.uuid.uuidString] == nil else { return false }
        expected[service.uuid.uuidString] = service
        return true
    }

    mutating func acceptCharacteristics(for service: CBService) -> Bool {
        guard isCurrent(service) else { return false }
        let key = service.uuid.uuidString
        guard expected[key] === service else { return false }
        expected[key] = nil
        return true
    }
}
