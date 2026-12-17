// Simulator executable only. These local types replace the radio boundary at compile
// time. The real session, decoder, scheduler and transaction code are compiled unchanged.
import CoreBluetooth
import Foundation
import UIKit

protocol CBCentralManagerDelegate {}
protocol CBPeripheralDelegate {}

@MainActor final class UIApplication {
    enum Phase { case active, inactive }
    static let shared = UIApplication()
    var applicationState = Phase.active
    var expirations: [UIBackgroundTaskIdentifier: () -> Void] = [:]
    private var next = 1
    func beginBackgroundTask(withName: String?, expirationHandler: (() -> Void)?) -> UIBackgroundTaskIdentifier {
        next += 1
        let id = UIBackgroundTaskIdentifier(rawValue: next)
        expirations[id] = expirationHandler ?? {}
        return id
    }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {
        precondition(expirations.removeValue(forKey: id) != nil, "Unbalanced background task")
    }
}

@MainActor final class CBCentralManager {
    static let authorization = CBManagerAuthorization.allowedAlways
    static weak var current: CBCentralManager?
    var state = CBManagerState.poweredOn
    var isScanning = false
    var peers: [CBPeripheral] = []
    var attempts: [UUID] = []
    var cancellations: [UUID] = []

    init(delegate: BoardSession, queue: DispatchQueue) { Self.current = self }
    func stopScan() { isScanning = false }
    func scanForPeripherals(withServices: [CBUUID]?) { isScanning = true }
    func retrievePeripherals(withIdentifiers ids: [UUID]) -> [CBPeripheral] {
        peers.filter { ids.contains($0.identifier) }
    }
    func retrieveConnectedPeripherals(withServices: [CBUUID]) -> [CBPeripheral] {
        peers.filter { $0.state == .connected }
    }
    func connect(_ peer: CBPeripheral) {
        attempts.append(peer.identifier)
        peer.state = .connecting
    }
    func cancelPeripheralConnection(_ peer: CBPeripheral) {
        cancellations.append(peer.identifier)
        if peer.state != .disconnected { peer.state = .disconnecting }
    }
}

final class CBService {
    let uuid: CBUUID
    weak var peripheral: CBPeripheral?
    var characteristics: [CBCharacteristic]? = []
    init(_ id: String) { uuid = CBUUID(string: id) }
}

final class CBCharacteristic {
    let uuid: CBUUID
    let field: Field
    var properties: CBCharacteristicProperties = [.read, .notify, .write]
    weak var service: CBService?
    var value: Data?
    var isNotifying = false
    init(_ field: Field, _ bytes: [UInt8]) {
        self.field = field
        uuid = CBUUID(string: field.uuid)
        value = Data(bytes)
    }
}

@MainActor final class CBPeripheral {
    let identifier = UUID()
    let name: String? = "Replay"
    var state = CBPeripheralState.disconnected
    weak var delegate: BoardSession?
    var services: [CBService]? = []
    var discoveries = 0
    var queries: [CBService] = []
    var reads: [CBCharacteristic] = []
    /// Every read ever requested, in order.
    var readLog: [Field] = []
    /// Every read request ever issued, for read-budget checks.
    var readTotal = 0
    var subscriptions: [Field] = []
    /// Core Bluetooth confirms each change later through the delegate.
    var switching: [(CBCharacteristic, Bool)] = []
    var writes: [(Field, Data)] = []
    var writeTypes: [CBCharacteristicWriteType] = []
    /// False models a full write-without-response queue.
    var canSendWriteWithoutResponse = true

    init() { replaceServices() }
    func replaceServices() {
        let snapshot = Snapshot.demo
        services = Set(snapshot.values.keys.map(\.service)).sorted().map { id in
            let service = CBService(id)
            service.peripheral = self
            service.characteristics = Field.allCases.compactMap { field in
                guard field.service == id, let bytes = snapshot.values[field] else { return nil }
                let c = CBCharacteristic(field, bytes)
                c.service = service
                return c
            }
            return service
        }
    }
    func discoverServices(_ ids: [CBUUID]) {
        precondition(state == .connected && ids.allSatisfy { BoardServices.supported.contains($0.uuidString) })
        discoveries += 1
    }
    func discoverCharacteristics(_ ids: [CBUUID], for service: CBService) { queries.append(service) }
    func readValue(for c: CBCharacteristic) {
        precondition(state == .connected, "Read without a link")
        precondition(!reads.contains { $0 === c }, "Overlapping read")
        reads.append(c)
        readLog.append(c.field)
        readTotal += 1
    }
    func setNotifyValue(_ enabled: Bool, for c: CBCharacteristic) {
        precondition(state == .connected && c.properties.contains(.notify))
        if enabled { subscriptions.append(c.field) }
        switching.append((c, enabled))
    }
    func writeValue(_ data: Data, for c: CBCharacteristic, type: CBCharacteristicWriteType) {
        precondition(state == .connected)
        precondition([.mode, .lights, .startup, .brightness, .pattern].contains(c.field) && data.count == 1, "Forbidden write")
        // A write without response only for a Beams setting that offers no acknowledged write.
        precondition(type == .withResponse ? c.properties.contains(.write)
                     : c.field.beams && c.properties.contains(.writeWithoutResponse) && !c.properties.contains(.write))
        precondition(type == .withResponse || canSendWriteWithoutResponse, "Write without response into a full queue")
        writes.append((c.field, data))
        writeTypes.append(type)
    }
}
