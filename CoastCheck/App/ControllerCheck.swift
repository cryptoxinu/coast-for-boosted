import CoreBluetooth
import Observation
import UIKit

// Keep only the next unsent operation. An in-flight read must never be repeated.
struct CheckWindow {
    enum Step: CaseIterable { case scan, services, fields, reading }
    enum Decision: Equatable { case run(Step), wait, stop, expired }

    private(set) var deadline: ContinuousClock.Instant
    private var pausedAt: ContinuousClock.Instant?
    private var allowance: Duration = .seconds(45)
    private var pending: Step?
    private var stopped = false

    init(deadline: ContinuousClock.Instant) { self.deadline = deadline }

    mutating func advance(_ state: UIApplication.State, next: Step? = nil,
                          at now: ContinuousClock.Instant = .now) -> Decision {
        guard !stopped, state != .background else {
            stopped = true
            pending = nil
            return .stop
        }
        guard now < deadline else { pending = nil; return .expired }
        if let next { pending = next }
        if state != .active {
            if pausedAt == nil {
                pausedAt = now
                deadline += allowance
            }
            return .wait
        }
        if let pausedAt {
            allowance = max(.zero, allowance - pausedAt.duration(to: now))
            deadline -= allowance
            self.pausedAt = nil
        }
        guard let pending else { return .wait }
        self.pending = nil
        return .run(pending)
    }
}

// Discovery callbacks identify the peripheral, not the request. Drain an
// outstanding result before issuing a replacement on the same connection.
struct ControllerDiscovery<Service: AnyObject> {
    enum Action { case ignore, wait, rediscover, inspect, stop }

    private(set) var service: Service?
    var partial = Sample()
    private var inFlight = false
    private var discardResult = false
    private var refreshed = false
    private var invalidated: [Service] = []

    mutating func begin() -> Bool {
        guard !inFlight, service == nil else { return false }
        inFlight = true
        return true
    }

    mutating func invalidate(_ controllers: [Service]) -> Action {
        guard inFlight || service != nil else { return .ignore }
        let changed = controllers.filter { candidate in
            !invalidated.contains { $0 === candidate }
        }
        guard !changed.isEmpty else { return .ignore }
        if let service, !changed.contains(where: { $0 === service }) { return .ignore }
        guard !refreshed else { return .stop }
        refreshed = true
        invalidated = changed
        service = nil
        partial = Sample()
        discardResult = inFlight
        return inFlight ? .wait : .rediscover
    }

    mutating func complete(_ matches: [Service]) -> Action {
        guard inFlight else { return .ignore }
        inFlight = false
        if discardResult {
            discardResult = false
            return .rediscover
        }
        guard matches.count == 1, let current = matches.first,
              !invalidated.contains(where: { $0 === current }) else { return .stop }
        service = current
        return .inspect
    }
}

@MainActor @Observable
final class ControllerCheck: NSObject {
    enum Phase { case offline, scanning, connecting, services, fields, reading }
    struct Candidate: Identifiable {
        let id: UUID
        let name: String
        let detail: String
    }
    private(set) var phase = Phase.offline
    private(set) var candidates: [Candidate] = []
    private(set) var sample: Sample?
    private(set) var previousCount: Int?
    @ObservationIgnored private var highestCounts: [UUID: Int] = [:]
    private(set) var notice: String?
    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var devices: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var board: CBPeripheral?
    @ObservationIgnored private var characteristics: [Reading: CBCharacteristic] = [:]
    @ObservationIgnored private var discovery = ControllerDiscovery<CBService>()
    @ObservationIgnored private var timeout: Task<Void, Never>?

    @ObservationIgnored private var window: CheckWindow?
    @ObservationIgnored private var paused = false
    private(set) var permissionDenied = false

    func scan() {
        guard phase == .offline, UIApplication.shared.applicationState == .active else { return }
        notice = nil
        permissionDenied = false
        sample = nil
        phase = .scanning
        central = CBCentralManager(delegate: self, queue: .main)
        limit(seconds: 20)
    }

    func check(_ id: UUID) {
        guard phase == .scanning, let central, central.state == .poweredOn,
              let selected = devices[id], selected.state == .disconnected,
              UIApplication.shared.applicationState == .active else {
            stop("Board unavailable. No further requests.")
            return
        }
        central.stopScan()
        candidates = []
        devices = [:]
        phase = .connecting
        board = selected
        selected.delegate = self
        limit(seconds: 12)
        central.connect(selected, options: nil)
    }

    func stop(_ message: String? = nil) {
        timeout?.cancel()
        timeout = nil
        window = nil
        paused = false
        if central?.state == .poweredOn, central?.isScanning == true { central?.stopScan() }
        board?.delegate = nil
        if central?.state == .poweredOn, let board { central?.cancelPeripheralConnection(board) }
        central?.delegate = nil
        central = nil
        board = nil
        discovery = ControllerDiscovery()
        devices = [:]
        candidates = []
        characteristics = [:]
        phase = .offline
        notice = message
    }

    private func limit(seconds: Int) {
        let deadline = ContinuousClock.now + .seconds(seconds)
        window = CheckWindow(deadline: deadline)
        scheduleTimeout(at: deadline)
    }

    private func scheduleTimeout(at deadline: ContinuousClock.Instant) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.timedOut()
        }
    }

    private func timedOut() {
        stop(phase == .scanning ? "Scan ended. Check for a flashing blue light and scan again." :
             "Check timed out. No automatic retry.")
    }

    func sceneChanged(_ state: UIApplication.State) {
        guard phase != .offline else { return }
        paused = state == .inactive
        if paused, central?.isScanning == true { central?.stopScan() }
        let resumeScan = phase == .scanning && central?.state == .poweredOn
        advance(resumeScan ? .scan : nil, state: state)
    }

    private func advance(_ next: CheckWindow.Step? = nil, state: UIApplication.State? = nil) {
        guard var current = window else { return }
        let activity = state ?? UIApplication.shared.applicationState
        let previous = current.deadline
        let decision = current.advance(paused && activity == .active ? .inactive : activity, next: next)
        window = current
        if previous != current.deadline { scheduleTimeout(at: current.deadline) }
        switch decision {
        case .stop: stop("Check stopped in the background. Keep Coast Check open and try again.")
        case .expired: timedOut()
        case .wait: break
        case .run(.scan):
            guard phase == .scanning, let central, central.state == .poweredOn, !central.isScanning else { return }
            central.scanForPeripherals(withServices: [CBUUID(string: Reading.service)])
        case .run(.services):
            guard let board, board.state == .connected else { stop("Connection lost."); return }
            guard phase == .services, discovery.begin() else { return }
            board.discoverServices([CBUUID(string: Reading.service)])
        case .run(.fields):
            guard let board, board.state == .connected, let service = discovery.service else { stop("Connection lost."); return }
            board.discoverCharacteristics(Reading.allCases.map { CBUUID(string: $0.uuid) }, for: service)
        case .run(.reading): readNext()
        }
    }

    private func readNext() {
        guard phase == .reading, let board, board.state == .connected else {
            stop("Check interrupted.")
            return
        }
        let partial = discovery.partial
        guard let field = partial.next else {
            previousCount = highestCounts[board.identifier]
            highestCounts[board.identifier] = max(previousCount ?? 0, partial.count ?? 0)
            sample = partial
            stop()
            return
        }
        guard let service = discovery.service, let target = characteristics[field], target.service === service,
              target.properties.contains(.read) else {
            stop("Required value unavailable. No automatic retry.")
            return
        }
        board.readValue(for: target)
    }
}

extension ControllerCheck: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ manager: CBCentralManager) {
        guard manager === central else { return }
        switch manager.state {
        case .poweredOn:
            if phase == .scanning { advance(.scan) }
        case .unauthorized:
            permissionDenied = true
            stop("Bluetooth access is off for Coast Check. Review access in Settings.")
        case .poweredOff: stop("Turn on Bluetooth, then scan again.")
        case .unknown where phase == .scanning: break
        default: stop("Bluetooth unavailable. Check permission and Bluetooth settings.")
        }
    }

    func centralManager(_ manager: CBCentralManager, didDiscover device: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard manager === central, phase == .scanning, devices[device.identifier] == nil,
              device.state == .disconnected else { return }
        guard let match = BoardAdvertisement(advertisement: advertisementData, fallback: device.name),
              match.source == .vehicle else { return }
        devices[device.identifier] = device
        candidates.append(Candidate(id: device.identifier, name: match.name, detail: match.detail))
    }

    func centralManager(_ manager: CBCentralManager, didConnect device: CBPeripheral) {
        guard manager === central, board === device, phase == .connecting else { return }
        phase = .services
        advance(.services)
    }

    func centralManager(_ manager: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        if manager === central && device === board { stop("Connection failed. No automatic retry.") }
    }

    func centralManager(_ manager: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        if manager === central && device === board { stop("Connection lost. No automatic retry.") }
    }
}

extension ControllerCheck: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        guard board === device, phase == .services else { return }
        let matches = error == nil ? device.services?.filter { $0.uuid.uuidString == Reading.service } : nil
        handle(discovery.complete(matches ?? []))
    }

    private func handle(_ action: ControllerDiscovery<CBService>.Action) {
        switch action {
        case .ignore: return
        case .stop: stop("Couldn’t identify one stable controller. Scan again while parked.")
        case .inspect:
            phase = .fields
            advance(.fields)
        case .wait, .rediscover:
            characteristics.removeAll()
            phase = .services
            notice = "Controller services changed. Refreshing readings…"
            if action == .rediscover { advance(.services) }
        }
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor found: CBService, error: Error?) {
        guard board === device, phase == .fields, found === discovery.service else { return }
        guard error == nil, let fields = found.characteristics else {
            stop("Couldn’t read controller details.")
            return
        }
        for field in Reading.allCases {
            let matches = fields.filter { $0.uuid.uuidString == field.uuid }
            guard matches.count == 1, let match = matches.first, match.properties.contains(.read) else {
                stop("Controller doesn’t expose the expected readings.")
                return
            }
            characteristics[field] = match
        }
        phase = .reading
        advance(.reading)
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor value: CBCharacteristic, error: Error?) {
        guard board === device, phase == .reading, let service = discovery.service,
              let next = discovery.partial.next, value === characteristics[next], value.service === service else { return }
        guard error == nil, let bytes = value.value, bytes.count == 1 else {
            stop("Incomplete read. Check stopped.")
            return
        }
        do { try discovery.partial.accept(next, Array(bytes)) }
        catch {
            stop("Unrecognized controller data. Check stopped.")
            return
        }
        advance(.reading)
    }

    func peripheral(_ device: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        // Initial discovery waits for didConnect. A service addition can
        // also produce an empty list without invalidating this controller.
        guard device === board, phase != .connecting else { return }
        let controllers = invalidatedServices.filter { $0.uuid.uuidString == Reading.service }
        handle(discovery.invalidate(controllers))
    }
}
