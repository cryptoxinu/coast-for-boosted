import CoreBluetooth
import Foundation

/// One phone and one simulated board, with time under the test's control.
@MainActor final class Scenario {
    let key = UUID().uuidString
    let defaults: UserDefaults
    let session: BoardSession
    let peer = CBPeripheral()
    let central: CBCentralManager
    var now = Date(timeIntervalSince1970: 1_800_000_000)

    private let folder: URL

    init(routes: URL? = nil) {
        defaults = UserDefaults(suiteName: key)!
        folder = FileManager.default.temporaryDirectory.appending(path: "coast-replay-" + key)
        let store = RouteStore(directory: routes ?? folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs"))
        session = BoardSession(defaults: defaults, routes: RouteRecorder(store: store))
        UIApplication.shared.applicationState = .active
        // The session asks for the manager when it first needs the radio.
        session.clock = { .distantPast }
        session.scan()
        central = CBCentralManager.current!
        session.disconnect()
        central.peers = [peer]
        session.clock = { [unowned self] in now }
        session.scan()
        precondition(central.isScanning)
        advertise(peer)
        session.pair(peer.identifier)
        precondition(!central.isScanning && peer.state == .connecting)
    }

    var connects: Int { central.attempts.count }
    var s: BoardSession { session }

    func advertise(_ device: CBPeripheral) {
        session.centralManager(central, didDiscover: device, advertisementData: [
            CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: Field.vehicle)]
        ], rssi: -55)
    }

    // MARK: The board's side of the link

    func handle(_ field: Field) -> CBCharacteristic {
        peer.services!.flatMap { $0.characteristics! }.first { $0.field == field }!
    }

    func set(_ field: Field, _ bytes: [UInt8]) { handle(field).value = Data(bytes) }

    func discover() {
        precondition(peer.state == .connecting, "Nothing asked for this connection")
        peer.reads.removeAll()
        peer.switching.removeAll()
        peer.queries.removeAll()
        for c in peer.services!.flatMap({ $0.characteristics! }) { c.isNotifying = false }
        peer.state = .connected
        session.centralManager(central, didConnect: peer)
        answerDiscovery()
    }

    func answerDiscovery() {
        session.peripheral(peer, didDiscoverServices: nil)
        let queries = peer.queries
        peer.queries.removeAll()
        for service in queries.reversed() {
            session.peripheral(peer, didDiscoverCharacteristicsFor: service, error: nil)
        }
    }

    func settle() {
        while !peer.switching.isEmpty {
            let (c, enabled) = peer.switching.removeFirst()
            c.isNotifying = enabled
            session.peripheral(peer, didUpdateNotificationStateFor: c, error: nil)
        }
    }

    func respond(except omitted: Set<Field> = []) {
        var remaining = 200
        settle()
        while let i = peer.reads.firstIndex(where: { !omitted.contains($0.field) }) {
            remaining -= 1
            precondition(remaining > 0, "Reads never settle")
            let c = peer.reads.remove(at: i)
            session.peripheral(peer, didUpdateValueFor: c, error: nil)
            settle()
        }
    }

    func reply(_ field: Field, error: Error? = nil) {
        let i = peer.reads.firstIndex { $0.field == field }!
        let c = peer.reads.remove(at: i)
        session.peripheral(peer, didUpdateValueFor: c, error: error)
    }

    func notify(_ field: Field, _ bytes: [UInt8]) {
        let c = handle(field)
        c.value = Data(bytes)
        session.peripheral(peer, didUpdateValueFor: c, error: nil)
    }

    func closed(_ error: NSError? = nil) {
        peer.state = .disconnected
        session.centralManager(central, didDisconnectPeripheral: peer, error: error)
    }

    func drop(_ code: CBError.Code = .connectionTimeout) { closed(Replay.err(code)) }

    func failToConnect(_ code: CBError.Code) {
        peer.state = .disconnected
        session.centralManager(central, didFailToConnect: peer, error: Replay.err(code))
    }

    func power(_ state: CBManagerState) {
        central.state = state
        if state != .poweredOn { peer.state = .disconnected; central.isScanning = false }
        session.centralManagerDidUpdateState(central)
    }

    // MARK: Time and app state

    func advance(_ seconds: Int, answering: Bool = true, except omitted: Set<Field> = []) {
        for _ in 0..<seconds {
            now += 1
            if session.needsClock { session.tick() }
            if answering, peer.state == .connected { respond(except: omitted) }
        }
    }

    func leave() {
        session.resignedActive()
        UIApplication.shared.applicationState = .inactive
        session.enteredBackground()
        settle()
    }

    func open() {
        UIApplication.shared.applicationState = .active
        session.becameActive()
    }

    /// Leave for longer than the grace period.
    func rest(_ seconds: TimeInterval = 31) {
        leave()
        now += seconds
        session.releaseLink()
        if peer.state == .disconnecting { closed() }
    }

    // MARK: Common starting points

    /// The first link: saved automatically, read-only for its whole life.
    func firstLink() {
        discover()
        precondition(peer.reads.map(\.field) == [.model])
        respond()
        precondition(session.trust == .recorded && session.baseline != nil)
        precondition(session.writable.isEmpty && peer.subscriptions.isEmpty && peer.writes.isEmpty)
    }

    /// Any later link that matches the saved record.
    func verified() {
        firstLink()
        session.unlockControls(on: session.linkID)
        precondition(peer.state == .disconnecting)
        closed()
        discover()
        respond()
        precondition(session.trust == .verified && peer.writes.isEmpty)
    }

    /// Parked long enough for two speed readings.
    func parked() {
        verified()
        advance(5)
        precondition(session.canChangeLights(at: now) && session.controlLock(for: .mode, at: now) == nil)
    }

    func riding() {
        verified()
        advance(3)
        session.requestBoundary(.start)
        respond()
        precondition(session.active != nil)
        settle()
    }

    /// No path back to a link may carry a tap or a write with it.
    func assertNothingReplayed() {
        precondition(session.pending == nil && peer.writes.isEmpty)
    }

    func finish() {
        defer { try? FileManager.default.removeItem(at: folder) }
        session.disconnect()
        precondition(UIApplication.shared.expirations.isEmpty || session.state == .offline)
        defaults.removePersistentDomain(forName: key)
    }
}

extension BoardSession {
    /// The saved board `id` lost its pairing. Replay support only: the app reads `status`.
    func needsPairing(_ id: UUID) -> Bool { hold == .pairing && id == savedID }
}

@main @MainActor struct Replay {
    static var count = 0
    static let only = ProcessInfo.processInfo.arguments.dropFirst().first

    static func err(_ code: CBError.Code) -> NSError { NSError(domain: CBErrorDomain, code: code.rawValue) }
    static func att(_ code: CBATTError.Code) -> NSError { NSError(domain: CBATTErrorDomain, code: code.rawValue) }

    /// Every scenario must end without a single write, unless it taps a control itself.
    static func run(_ name: String, writes expected: Int = 0, routes: URL? = nil, _ body: (Scenario) -> Void) {
        if let only, !name.contains(only) { return }
        FileHandle.standardError.write(Data("RUN  \(name)\n".utf8))
        let r = Scenario(routes: routes)
        defer { r.finish() }
        body(r)
        precondition(r.peer.writes.count == expected, "\(r.peer.writes.count) writes")
        count += 1
        FileHandle.standardOutput.write(Data("PASS \(name)\n".utf8))
    }

    static func main() {
        firstConnection()
        reconnecting()
        interruptions()
        pairing()
        readings()
        background()
        rides()
        controls()
        beams()
        lapses()
        linkFixes()
        passive()
        energy()
        budget()
        release20()
        // Reproductions that fail until their fixes land. Only run when asked for by name.
        if only?.contains("known failure") == true { knownFailures() }
        FileHandle.standardOutput.write(Data("\(count) scenarios passed\n".utf8))
        exit(0)
    }

    // MARK: First connection

    static func firstConnection() {
        run("the first link saves the record and stays read-only") { r in
            r.firstLink()
            r.advance(120)
            precondition(r.s.trust == .recorded && r.s.controlLock(for: .lights, at: r.now) == .unlock)
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            precondition(r.peer.subscriptions.isEmpty && r.s.pending == nil && r.connects == 1)
        }
        run("unlock verifies the board on the next link") { r in
            r.firstLink()
            let old = r.s.linkID
            r.s.unlockControls(on: UUID())
            precondition(r.s.linkID == old)
            r.s.unlockControls(on: old)
            precondition(r.s.unlocking && r.connects == 1 && r.peer.state == .disconnecting)
            r.closed()
            precondition(r.connects == 2)
            r.discover()
            r.respond(except: [.firmware])
            precondition(r.s.trust == .inspection && r.s.writable.isEmpty && r.s.unlocking)
            r.respond()
            precondition(r.s.trust == .verified && !r.s.unlocking)
            precondition(r.peer.subscriptions.sorted { $0.rawValue < $1.rawValue } == [.battery, .odometer].sorted { $0.rawValue < $1.rawValue })
            r.assertNothingReplayed()
        }
        run("relaunch with a saved board: pending connect, verified, no writes") { r in
            r.firstLink()
            r.rest()
            let again = BoardSession(defaults: r.defaults)
            again.clock = { [unowned r] in r.now }
            again.becameActive()
            let central = CBCentralManager.current!
            central.peers = [r.peer]
            precondition(again.state == .connecting)
            again.centralManagerDidUpdateState(central)
            precondition(central.attempts == [r.peer.identifier])
            precondition(again.status == .looking("Boosted Mini X"))
            r.now += 3600
            again.tick()
            precondition(again.state == .connecting && central.attempts.count == 1)
            r.peer.state = .connected
            again.centralManager(central, didConnect: r.peer)
            again.peripheral(r.peer, didDiscoverServices: nil)
            for service in r.peer.queries { again.peripheral(r.peer, didDiscoverCharacteristicsFor: service, error: nil) }
            r.peer.queries.removeAll()
            while !r.peer.reads.isEmpty {
                let c = r.peer.reads.removeFirst()
                again.peripheral(r.peer, didUpdateValueFor: c, error: nil)
            }
            precondition(again.trust == .verified && again.writable.contains(.lights) && again.pending == nil)
            again.disconnect()
        }
        run("fewer than three modes never saves a record or unlocks") { r in
            r.set(.modeCount, [2])
            r.discover()
            r.respond()
            r.advance(30)
            precondition(r.s.baseline == nil && r.s.controlLock(for: .mode, at: r.now) == .modes(2))
            precondition(r.s.board.modeNames == ["Beginner", "Expert"] && r.s.board.modeName == "Expert")
        }
        run("unsupported firmware names its version") { r in
            r.set(.firmware, Array("v2.3.3".utf8))
            r.verified()
            r.advance(5)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .firmware("v2.3.3"))
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
        }
        run("a different board cannot redirect the saved one") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            let other = CBPeripheral()
            r.s.scan()
            r.advertise(other)
            r.s.pair(other.identifier)
            other.state = .disconnected
            r.s.centralManager(r.central, didFailToConnect: other, error: err(.connectionFailed))
            precondition(r.s.savedID == r.peer.identifier && r.s.status == .noReply && r.s.hold == .none)
            r.rest()
            r.open()
            precondition(r.central.attempts.last == r.peer.identifier)
        }
    }

    // MARK: Reconnecting

    static func reconnecting() {
        run("P0-1 link drops while the app is away") { r in
            r.firstLink()
            r.leave()
            r.drop()
            let n = r.connects
            precondition(r.s.state == .offline && n == 1)
            r.open()
            r.advance(2)
            precondition(r.s.state == .connecting && r.connects == 2 && r.s.failure == nil)
        }
        run("P0-1 away for two minutes") { r in
            r.firstLink()
            r.leave()
            r.now += 120
            r.open()
            if r.peer.state == .disconnecting { r.closed() }
            precondition(r.s.state == .connecting && r.connects == 2)
        }
        run("P0-1 relaunch reconnects") { r in
            r.firstLink()
            let again = BoardSession(defaults: r.defaults)
            again.becameActive()
            precondition(again.state == .connecting)
        }
        run("P0-1 leaving while connecting resumes") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            precondition(r.peer.state == .connecting)
            r.rest()
            precondition(r.s.state == .offline && r.peer.state == .disconnected)
            r.open()
            precondition(r.s.state == .connecting && r.peer.state == .connecting)
        }
        run("P0-2 drop during controls, then reopen") { r in
            r.parked()
            let n = r.connects
            r.drop()
            r.leave()
            r.open()
            r.advance(2, answering: false)
            precondition(r.connects > n)
            r.assertNothingReplayed()
        }
        run("P0-2 leaving before identity completes") { r in
            r.firstLink()
            r.rest()
            r.open()
            r.discover()
            r.respond(except: [.firmware])
            let n = r.connects
            r.rest()
            r.open()
            precondition(r.connects > n)
        }
        run("P0-2 an empty scan does not disable reconnecting") { r in
            r.verified()
            r.s.disconnect()
            r.closed()
            r.s.scan()
            let n = r.connects
            r.advance(21)
            precondition(r.connects == n + 1 && r.s.state == .connecting)
            r.rest()
            r.open()
            precondition(r.connects == n + 2)
        }
        run("P0-3 foreground drop retries without a tap") { r in
            r.verified()
            let n = r.connects
            r.drop()
            precondition(r.s.state == .connecting)
            r.advance(1)
            precondition(r.connects == n + 1 && r.peer.state == .connecting)
            r.discover()
            r.respond()
            precondition(r.s.trust == .verified)
            r.assertNothingReplayed()
        }
        run("P0-3 transient connect failure retries, then backs off") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            var n = r.connects
            for wait in [1, 2, 5, 15, 15] {
                r.failToConnect(.connectionFailed)
                r.advance(wait - 1)
                precondition(r.connects == n)
                r.advance(1)
                precondition(r.connects == n + 1 && r.s.state == .connecting && r.s.failure == nil)
                n += 1
            }
        }
        run("P0-4 connect stays pending") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            let n = r.connects
            r.advance(900)
            precondition(r.s.state == .connecting && r.connects == n && r.s.status == .looking("Boosted Mini X"))
        }
        for down in [CBManagerState.poweredOff, .resetting, .unauthorized] {
            run("P0-5 reconnect after manager state \(down.rawValue)") { r in
                r.verified()
                let n = r.connects
                r.power(down)
                precondition((r.s.scanIssue != nil) == (down != .resetting) && r.s.writable.isEmpty)
                r.power(.poweredOn)
                precondition(r.connects == n + 1 && r.s.scanIssue == nil && r.s.hold == .none)
            }
        }
        run("Bluetooth off while scanning resumes the scan") { r in
            r.firstLink()
            r.s.disconnect(forget: true)
            r.closed()
            r.s.scan()
            r.power(.poweredOff)
            precondition(r.s.status == .bluetoothOff)
            r.power(.poweredOn)
            precondition(r.s.state == .scanning && r.central.isScanning)
        }
        run("P0-6 a planned close reports an error") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.drop(.peripheralDisconnected)
            precondition(r.connects == 2 && r.s.failure == nil)
        }
        run("P0-6 controls link closes with an error in background") { r in
            r.verified()
            r.leave()
            r.drop()
            r.open()
            precondition(r.s.state == .connecting)
        }
        run("P0-7 reconnect waits for a closing link") { r in
            r.firstLink()
            r.s.disconnect()
            r.s.connect()
            precondition(r.s.state == .connecting && r.connects == 1)
            r.closed()
            precondition(r.connects == 2)
        }
        run("a close callback that never comes has a deadline") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.advance(4, answering: false)
            precondition(r.connects == 1)
            r.advance(2, answering: false)
            precondition(r.connects == 2 && r.s.state == .connecting)
        }
        run("P2-1 stale didConnect") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            let n = r.peer.discoveries
            r.s.centralManager(r.central, didConnect: r.peer)
            precondition(r.peer.discoveries == n)
            r.peer.state = .connected
            r.s.centralManager(r.central, didConnect: r.peer)
            precondition(r.peer.discoveries == n + 1)
        }
        run("iOS forgot the identifier: one lookup scan for the saved board only") { r in
            r.firstLink()
            r.rest()
            r.central.peers = []
            r.open()
            precondition(r.s.state == .scanning && r.s.lookingUpSavedBoard && r.central.isScanning)
            r.advertise(CBPeripheral())
            precondition(r.s.nearby.isEmpty && r.s.state == .scanning)
            let n = r.connects
            r.advertise(r.peer)
            precondition(r.connects == n + 1 && !r.central.isScanning)
            r.discover()
            r.respond()
            precondition(r.s.trust == .verified)
        }
        run("a failed lookup offers Try Again and doesn't loop") { r in
            r.firstLink()
            r.rest()
            r.central.peers = []
            r.open()
            r.advance(60)
            precondition(r.s.status == .notFound && r.s.state == .offline && !r.central.isScanning)
        }
        run("only Disconnect, Forget, lost pairing and a changed board stop reconnecting") { r in
            r.verified()
            r.s.disconnect()
            r.closed()
            var n = r.connects
            r.s.ensureConnection()
            r.advance(60)
            precondition(r.connects == n && r.s.autoConnect && r.s.status == .disconnected("Boosted Mini X"))
            r.s.connect()
            precondition(r.connects == n + 1)
            r.s.autoConnect = false
            r.rest()
            n = r.connects
            r.open()
            r.advance(30)
            precondition(r.connects == n)
            r.s.autoConnect = true
            precondition(r.connects == n + 1)
            r.s.disconnect(forget: true)
            r.closed()
            r.rest()
            r.open()
            precondition(r.connects == n + 1 && r.s.savedID == nil && r.s.status == .newRider)
        }
        run("the remote turns on mid-session") { r in
            r.parked()
            let n = r.connects
            // The board may drop the phone while the remote connects, then accept it again.
            r.drop(.peripheralDisconnected)
            r.advance(1)
            r.failToConnect(.connectionFailed)
            r.advance(2)
            precondition(r.connects == n + 2)
            r.discover()
            r.respond()
            r.advance(5)
            precondition(r.s.trust == .verified && r.s.canChangeLights(at: r.now))
            r.assertNothingReplayed()
        }
    }

    // MARK: Interruptions

    static func interruptions() {
        run("P1-7 lookup survives a long interruption") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.central.state = .unknown
            r.s.connect()
            r.s.resignedActive()
            r.power(.poweredOn)
            r.now += 300
            r.open()
            precondition(r.s.state == .connecting)
        }
        run("P1-8 repeated interruptions pause the deadline") { r in
            r.s.resignedActive()
            r.s.becameActive()
            r.s.resignedActive()
            r.now += 61
            r.s.tick()
            precondition(r.s.state == .connecting)
            r.s.becameActive()
            r.s.tick()
            precondition(r.s.state == .connecting)
        }
        run("the iOS pairing sheet pauses reads and deadlines") { r in
            r.discover()
            precondition(r.peer.reads.map(\.field) == [.model])
            r.s.resignedActive()
            precondition(r.s.status == .pairingPrompt)
            r.now += 45
            r.s.tick()
            r.s.becameActive()
            r.respond()
            precondition(r.s.state == .live && r.s.trust == .recorded)
        }
        run("a new board that never answers stops with one clear result") { r in
            r.advance(26)
            precondition(r.s.status == .noReply && r.s.savedID == nil && r.connects == 1)
        }
        run("late service change while checking identity") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.closed()
            r.discover()
            let old = r.peer.services!
            r.peer.replaceServices()
            r.peer.reads.removeAll()
            r.s.peripheral(r.peer, didModifyServices: old)
            precondition(r.s.refreshingServices && r.s.writable.isEmpty)
            r.answerDiscovery()
            r.respond()
            precondition(r.s.trust == .verified && r.s.pending == nil)
        }
        run("P1-2 service change on a verified link") { r in
            r.parked()
            let link = r.s.linkID
            let old = r.peer.services!
            r.peer.replaceServices()
            r.peer.reads.removeAll()
            r.s.peripheral(r.peer, didModifyServices: old)
            precondition(r.s.state == .connecting && r.s.writable.isEmpty && r.s.linkID != link)
            r.s.change(.lights, to: 0, on: link, confirmed: true)
            r.answerDiscovery()
            r.respond()
            precondition(r.s.trust == .verified && r.connects == 2)
            r.assertNothingReplayed()
        }
        run("a service change never unlocks the first link") { r in
            r.firstLink()
            let old = r.peer.services!
            r.peer.replaceServices()
            r.peer.reads.removeAll()
            r.s.peripheral(r.peer, didModifyServices: old)
            r.answerDiscovery()
            r.respond()
            precondition(r.s.trust == .recorded && r.s.writable.isEmpty && r.peer.subscriptions.isEmpty)
        }
        run("P1-2 service change in background") { r in
            r.firstLink()
            r.leave()
            let old = r.peer.services!
            r.peer.replaceServices()
            r.s.peripheral(r.peer, didModifyServices: old)
            if r.peer.state == .disconnecting { r.closed() }
            r.open()
            precondition(r.s.state != .offline)
        }
        run("repeated service changes reconnect instead of looping") { r in
            r.verified()
            for _ in 0..<2 {
                let old = r.peer.services!
                r.peer.replaceServices()
                r.peer.reads.removeAll()
                r.s.peripheral(r.peer, didModifyServices: old)
                if r.peer.state == .connected { r.answerDiscovery(); r.respond() }
            }
            precondition(r.peer.state == .disconnecting)
            r.closed()
            r.advance(2, answering: false)
            precondition(r.peer.state == .connecting)
        }
    }

    // MARK: Pairing

    static func pairing() {
        run("removed pairing, Pair again, then a clean reconnect") { r in
            r.verified()
            r.drop(.peerRemovedPairingInformation)
            let n = r.connects
            r.advance(60)
            precondition(r.connects == n && r.s.status == .pairAgain && !r.s.forgetDeviceFirst)
            let reopened = BoardSession(defaults: r.defaults)
            reopened.becameActive()
            precondition(reopened.needsPairing(r.peer.identifier) && reopened.state == .offline)
            r.rest()
            r.open()
            precondition(r.connects == n)
            r.s.scan()
            // While it scans, How to pair still shows the saved board's recovery steps.
            precondition(r.s.status != .pairAgain && r.s.pairingSteps.again, "\(r.s.status), \(r.s.pairingSteps)")
            r.advance(21)
            precondition(r.s.needsPairing(r.peer.identifier) && r.connects == n)
            r.s.scan()
            r.advertise(r.peer)
            r.s.pair(r.peer.identifier)
            r.discover()
            r.respond()
            precondition(r.s.hold == .none && r.s.autoConnect && r.s.trust == .verified)
            precondition(r.defaults.string(forKey: "pairingLost") == nil)
            r.assertNothingReplayed()
        }
        run("P0-10 a second lost pairing puts iPhone Settings first") { r in
            r.firstLink()
            r.drop(.peerRemovedPairingInformation)
            precondition(!r.s.forgetDeviceFirst)
            r.s.scan()
            r.advertise(r.peer)
            r.s.pair(r.peer.identifier)
            r.failToConnect(.peerRemovedPairingInformation)
            precondition(r.s.forgetDeviceFirst && r.s.status == .pairAgain)
        }
        run("Two pairing failures before the first save, then Pair Again puts Forget first") { r in
            precondition(r.s.savedID == nil)
            r.failToConnect(.peerRemovedPairingInformation)
            precondition(r.s.status == .pairAgain, "\(r.s.status)")
            precondition(r.s.pairingSteps == PairingSteps(again: true, forgetFirst: false), "Pair Again opened \(r.s.pairingSteps)")
            r.s.scan()
            r.advertise(r.peer)
            r.s.pair(r.peer.identifier)
            r.failToConnect(.peerRemovedPairingInformation)
            precondition(r.s.status == .pairAgain && r.s.savedID == nil && r.s.hold == .none)
            precondition(r.s.pairingSteps.steps.first == PairingSteps.forget && r.s.pairingSteps.title == "Pair again",
                         "Pair Again opened \(r.s.pairingSteps)")
            // Another board's first refusal starts its own count. Neither board is saved or trusted.
            let other = CBPeripheral()
            r.s.scan()
            r.advertise(other)
            r.s.pair(other.identifier)
            other.state = .disconnected
            r.s.centralManager(r.central, didFailToConnect: other, error: err(.peerRemovedPairingInformation))
            precondition(r.s.status == .pairAgain && r.s.pairingSteps == PairingSteps(again: true, forgetFirst: false),
                         "Another board: \(r.s.status), \(r.s.pairingSteps)")
            precondition(r.s.savedID == nil && r.s.baseline == nil && r.defaults.string(forKey: "pairingLost") == nil)
            // The first board pairs at last and is saved read-only, as any first link.
            r.s.scan()
            r.advertise(r.peer)
            r.s.pair(r.peer.identifier)
            r.firstLink()
            precondition(r.s.savedID == r.peer.identifier && r.s.pairingSteps == PairingSteps())
        }
        run("P0-11 repeated read refusal offers pairing") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            r.discover()
            r.reply(.model, error: att(.insufficientEncryption))
            precondition(r.s.hold == .none)
            r.closed()
            r.advance(2, answering: false)
            r.discover()
            r.reply(.model, error: att(.insufficientAuthentication))
            precondition(r.s.needsPairing(r.peer.identifier))
        }
        run("P0-11 repeated encryption timeout offers pairing") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            for _ in 0..<3 {
                precondition(!r.s.needsPairing(r.peer.identifier))
                r.drop(.encryptionTimedOut)
                r.advance(6, answering: false)
            }
            precondition(r.s.needsPairing(r.peer.identifier))
        }
        run("range and power errors never claim the pairing is gone") { r in
            r.firstLink()
            for code in [CBError.Code.connectionTimeout, .peripheralDisconnected, .connectionFailed, .unknown, .operationCancelled] {
                for _ in 0..<3 {
                    r.drop(code)
                    r.advance(16, answering: false)
                }
                precondition(r.s.hold == .none && r.s.state == .connecting)
            }
        }
        run("a board that hides its services twice needs pairing") { r in
            r.firstLink()
            r.s.disconnect()
            r.closed()
            r.s.connect()
            let all = r.peer.services
            r.peer.services = []
            for _ in 0..<2 {
                precondition(r.s.hold == .none)
                r.peer.state = .connected
                r.s.centralManager(r.central, didConnect: r.peer)
                r.s.peripheral(r.peer, didDiscoverServices: nil)
                r.closed()
                r.advance(3, answering: false)
            }
            r.peer.services = all
            precondition(r.s.needsPairing(r.peer.identifier))
        }
        run("P2-2 forget clears the pairing flag") { r in
            r.firstLink()
            r.drop(.peerRemovedPairingInformation)
            r.s.disconnect(forget: true)
            precondition(r.defaults.string(forKey: "pairingLost") == nil && r.s.status == .newRider)
        }
    }

    // MARK: Readings

    static func readings() {
        run("P0-8 an incomplete identity keeps the dashboard") { r in
            r.firstLink()
            r.rest()
            r.open()
            r.discover()
            r.respond(except: [.firmware])
            r.advance(19, except: [.firmware])
            precondition(r.s.missingReading == nil)
            r.peer.reads.removeAll { $0.field == .firmware }
            r.advance(10, except: [.firmware])
            precondition(r.s.state == .live && r.s.writable.isEmpty && r.s.missingReading == .firmware)
            precondition(r.s.status == .missing && r.connects == 2)
            r.peer.reads.removeAll { $0.field == .firmware }
            r.s.refreshReadings()
            r.respond()
            r.advance(5)
            precondition(r.s.status == .live && r.s.trust == .verified && r.connects == 2)
        }
        run("a board that only reports its model still opens") { r in
            r.discover()
            r.respond(except: [.battery, .mode])
            precondition(r.s.state == .connecting)
            r.advance(21, except: [.battery, .mode])
            precondition(r.s.state != .offline && r.s.writable.isEmpty)
        }
        for field in [Field.battery, .lights, .odometer, .speed, .charging] {
            run("P1-4 " + field.label + " stalls, recovers once, then says so") { r in
                r.firstLink()
                r.rest()
                r.open()
                r.discover()
                r.respond(except: [field])
                r.advance(14, except: [field])
                precondition(r.connects == 2 && r.peer.state == .disconnecting, "Coast should try a new link once")
                r.closed()
                r.discover()
                r.respond(except: [field])
                r.advance(60, except: [field])
                precondition(r.connects == 3 && r.s.state == .live && r.s.missingReading == field)
                precondition(r.s.status == .missing && !r.s.canChangeLights(at: r.now))
                r.s.refreshReadings()
                precondition(r.peer.state == .disconnecting)
                r.closed()
                r.discover()
                r.respond()
                r.advance(3)
                precondition(r.s.status == .live)
            }
        }
        run("P1-3 one missing speed reply") { r in
            r.verified()
            r.advance(17, except: [.speed])
            precondition(r.s.state != .offline)
        }
        run("a failed speed read retries within seconds") { r in
            r.verified()
            r.advance(2, answering: false)
            r.reply(.speed, error: NSError(domain: CBATTErrorDomain, code: 14))
            precondition(r.s.state == .live && r.s.board.values[.speed] == nil)
            r.advance(3)
            precondition(r.s.board.values[.speed] != nil)
        }
        run("a retired speed read never replies") { r in
            r.firstLink()
            r.advance(2, answering: false)
            precondition(r.peer.reads.contains { $0.field == .speed })
            r.s.resignedActive()
            r.s.becameActive()
            r.advance(14, except: [.speed])
            precondition(r.peer.state == .disconnecting)
        }
        run("P1-5 refresh never does nothing") { r in
            r.discover()
            r.respond(except: [.firmware])
            r.peer.reads.removeAll()
            r.advance(30, except: [.firmware])
            precondition(r.s.missingReading == .firmware)
            r.peer.state = .disconnected
            r.s.refreshReadings()
            precondition(r.s.state == .connecting)
        }
        run("P1-6 an unavailable field does not loop") { r in
            r.discover()
            r.respond(except: [.firmware])
            for _ in 0..<4 {
                r.peer.reads.removeAll { $0.field == .firmware }
                r.advance(60, except: [.firmware])
                r.peer.reads.removeAll { $0.field == .firmware }
                r.s.refreshReadings()
            }
            precondition(r.connects == 1 && r.s.state == .live && r.s.writable.isEmpty)
        }
        run("an identity mismatch locks the link and stops reconnecting") { r in
            r.parked()
            r.drop()
            r.set(.firmware, Array("v2.7.1".utf8))
            r.advance(1)
            r.discover()
            r.respond()
            r.advance(5)
            precondition(r.s.status == .changed && r.s.hold == .changed && r.s.trust == .inspection)
            precondition(r.s.writable.isEmpty && r.s.controlLock(for: .lights, at: r.now) == .changed)
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            let old = r.s.baseline
            r.drop()
            let n = r.connects
            r.advance(60)
            precondition(r.connects == n && r.s.baseline == old)
            r.s.connect()
            r.discover()
            r.respond()
            r.s.useNewDetails(on: r.s.linkID)
            precondition(r.s.baseline != old && r.s.trust == .recorded && r.s.writable.isEmpty)
        }
        run("parked traffic stays low") { r in
            r.verified()
            r.advance(5)
            var reads: [Field: Int] = [:]
            for _ in 0..<60 {
                r.now += 1
                r.s.tick()
                for c in r.peer.reads { reads[c.field, default: 0] += 1 }
                r.respond()
            }
            precondition((25...31).contains(reads[.speed] ?? 0), "\(reads)")
            precondition((reads[.battery] ?? 0) <= 2 && (reads[.odometer] ?? 0) <= 2, "\(reads)")
            precondition(r.s.trust == .verified && r.s.missingReading == nil)
        }
    }

    // MARK: Background

    static func background() {
        run("a 10 second switch keeps the link, with no reads") { r in
            r.parked()
            let link = r.s.linkID
            r.leave()
            r.peer.reads.removeAll()
            r.now += 10
            precondition(!r.s.needsClock && r.peer.reads.isEmpty && r.s.state == .live)
            r.s.change(.lights, to: 0, on: link, confirmed: true)
            r.open()
            precondition(r.s.linkID == link && r.connects == 2 && !r.s.canChangeLights(at: r.now))
            r.advance(5)
            precondition(r.s.canChangeLights(at: r.now))
        }
        run("after the grace period: snapshot, disconnect, nothing pending") { r in
            r.parked()
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packet in
                // Widgets and the Watch hear about a release before the radio lets go.
                precondition(r.peer.state == .connected)
                packets.append(packet)
            }
            let n = r.connects
            r.leave()
            precondition(r.s.lastReading?.battery == 82)
            precondition(packets.first?.connected == true && packets.first?.readings[.battery]?.value == "82")
            r.now += 31
            r.s.releaseLink()
            precondition(r.peer.state == .disconnecting && r.s.state == .offline && !r.s.needsClock)
            precondition(packets.last?.connected == false)
            r.s.onWatchPacket = nil
            r.closed()
            r.peer.reads.removeAll()
            r.now += 3600
            r.s.ensureConnection()
            r.s.tick()
            precondition(r.connects == n && r.peer.reads.isEmpty && r.s.lastReading?.battery == 82)
            precondition(UIApplication.shared.expirations.isEmpty)
            r.open()
            precondition(r.connects == n + 1)
            r.discover()
            r.respond()
            precondition(!r.s.canChangeLights(at: r.now))
            r.advance(3)
            precondition(r.s.canChangeLights(at: r.now))
            r.assertNothingReplayed()
        }
        run("iOS ends the grace period early") { r in
            r.verified()
            r.leave()
            r.now += 5
            for expire in UIApplication.shared.expirations.values { expire() }
            precondition(r.peer.state == .disconnecting && UIApplication.shared.expirations.isEmpty)
        }
        run("a pending request never survives in the background") { r in
            r.firstLink()
            r.drop()
            r.advance(1)
            precondition(r.peer.state == .connecting)
            r.leave()
            precondition(r.peer.state == .disconnecting && r.s.state == .offline)
            // The cancelled request can still complete.
            r.peer.state = .connected
            r.s.centralManager(r.central, didConnect: r.peer)
            precondition(r.peer.state == .disconnecting && r.peer.discoveries == 1)
        }
    }

    // MARK: Rides

    static func rides() {
        run("ride subscriptions start and stop with the ride") { r in
            r.riding()
            precondition([Field.speed, .charging, .mode, .battery, .odometer].allSatisfy { r.handle($0).isNotifying })
            precondition(!r.handle(.modeCount).isNotifying && !r.handle(.lights).isNotifying)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .riding)
            r.notify(.speed, [0x28, 0x0a])
            precondition(r.s.board.stockMPH! > 7)
            r.s.requestBoundary(.finish)
            // A notification can't stand in for the requested final reading.
            r.notify(.odometer, [0x05, 0x40, 0x9c, 0])
            precondition(r.s.active != nil && r.peer.reads.allSatisfy { $0.field != .odometer })
            r.respond()
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == false)
            precondition([Field.speed, .charging, .mode].allSatisfy { !r.handle($0).isNotifying })
            r.set(.speed, [0, 0])
            r.advance(5)
            precondition(r.s.canChangeLights(at: r.now))
        }
        run("a trip tag stays with its ride and writes nothing") { r in
            let trip = UUID()
            r.s.tagActiveRide(trip: trip)
            precondition(r.s.active == nil, "No ride, nothing to tag")
            r.riding()
            r.s.tagActiveRide(trip: trip)
            r.s.tagActiveRide(trip: UUID())
            precondition(r.s.active?.tripID == trip, "A tagged ride keeps its first trip")
            r.s.requestBoundary(.finish)
            r.respond()
            precondition(r.s.active == nil && r.s.prefs.rides.first?.tripID == trip && r.s.prefs.rides.first?.interrupted == false)
        }
        run("controls wait until ride notifications have stopped") { r in
            r.riding()
            r.s.requestBoundary(.finish)
            while !r.peer.switching.isEmpty || r.s.active != nil {
                if !r.peer.switching.isEmpty, r.peer.switching.allSatisfy({ $0.0.field != .odometer }) { break }
                r.settle()
                r.respond()
            }
            r.handle(.speed).isNotifying = true
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            precondition(!r.s.canChangeLights(at: r.now) && r.s.pending == nil)
            r.handle(.speed).isNotifying = false
        }
        run("P0-2 a drop during a ride keeps the ride and recovers distance") { r in
            r.riding()
            let ride = r.s.active!
            r.advance(30)
            let n = r.connects
            r.drop()
            precondition(r.s.active?.id == ride.id && r.s.rideGap != nil)
            r.advance(1)
            precondition(r.connects == n + 1)
            r.now += 60
            r.set(.odometer, [0x00, 0x46, 0x9c, 0])
            r.discover()
            r.respond()
            precondition(r.s.active?.id == ride.id && r.s.rideGap == nil)
            precondition(r.s.active!.ticks == ride.startTicks + 0x600 && r.s.active!.clean == false)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .riding)
            r.s.requestBoundary(.finish)
            r.respond()
            precondition(r.s.prefs.rides.first?.id == ride.id && r.s.prefs.rides.first?.interrupted == false)
            r.assertNothingReplayed()
        }
        run("the route log survives a drop and closes with the ride") { r in
            r.riding()
            let id = r.s.active!.id
            r.advance(6)
            let before = r.s.routes.log!.board.count
            precondition(before > 0 && r.s.routes.log!.rideID == id)
            r.drop()
            precondition(r.s.routes.log?.rideID == id)
            r.advance(1)
            r.discover()
            r.respond()
            r.advance(6)
            precondition(r.s.routes.log!.rideID == id && r.s.routes.log!.board.count > before)
            r.s.requestBoundary(.finish)
            precondition(r.s.routes.recording, "The ride hasn't ended yet")
            r.respond()
            precondition(r.s.active == nil && !r.s.routes.recording && !r.s.routes.writeFailed)
            precondition(r.s.notice != "Route may be incomplete.")
        }
        run("a route that can't be saved says so", routes: URL(filePath: "/dev/null/routes")) { r in
            r.riding()
            r.advance(6)
            r.s.requestBoundary(.finish)
            r.respond()
            precondition(r.s.active == nil && r.s.notice == "Route may be incomplete.")
            precondition(r.s.prefs.rides.first?.interrupted == false)
        }
        run("power updates only during a ride") { r in
            let service = r.peer.services!.first { $0.uuid.uuidString == Field.power.service }!
            let power = CBCharacteristic(.power, [0, 0, 0, 0])
            power.service = service
            service.characteristics!.append(power)
            r.verified()
            r.settle()
            precondition(!power.isNotifying)
            r.advance(3)
            r.s.requestBoundary(.start)
            r.respond()
            precondition(r.s.active != nil && power.isNotifying)
            r.advance(1)
            r.notify(.power, [100, 0, 0, 0])
            r.advance(2)
            precondition(r.s.routes.log!.board.last!.power == 100)
            r.s.requestBoundary(.finish)
            r.respond()
            r.advance(5)
            precondition(r.s.active == nil && !power.isNotifying && r.s.canChangeLights(at: r.now))
        }
        run("a background drop during a ride leaves a pending connect") { r in
            r.riding()
            r.leave()
            let n = r.connects
            r.drop()
            precondition(r.s.needsClock && !UIApplication.shared.expirations.isEmpty)
            // iOS is about to suspend Coast: the request must be with iOS first.
            for expire in UIApplication.shared.expirations.values { expire() }
            precondition(r.connects == n + 1 && r.peer.state == .connecting && UIApplication.shared.expirations.isEmpty)
            r.now += 120
            r.discover()
            r.respond()
            precondition(r.s.active != nil && r.s.rideGap == nil)
            r.now += 8
            r.notify(.speed, [0x28, 0x0a])
            precondition(!r.peer.reads.isEmpty, "A notification should lead to the next background read")
        }
        run("Review S5: an open Beams sheet never reads settings during a background reconnect") { r in
            r.verified()
            r.advance(3)
            r.s.lightingScreen = true
            r.respond()
            r.s.requestBoundary(.start)
            r.respond()
            precondition(r.s.active != nil)
            r.leave()
            r.drop()
            for expire in UIApplication.shared.expirations.values { expire() }
            r.now += 120
            r.discover()
            r.respond()
            // Every link reads each field once at the start. Nothing after that.
            let start = r.peer.readLog.count
            for _ in 0..<40 {
                r.now += 0.5
                if r.s.needsClock { r.s.tick() }
                guard let c = r.peer.reads.first else { continue }
                r.reply(c.field)
            }
            let settings = r.peer.readLog.dropFirst(start).filter { [.brightness, .startup, .pattern].contains($0) }
            precondition(settings.isEmpty && r.s.active != nil, "\(settings.count) setting reads in the background")
            r.open()
        }
        run("a ride waits ten minutes, then saves what it has") { r in
            r.riding()
            r.drop()
            r.advance(599, answering: false)
            precondition(r.s.active != nil)
            r.advance(3, answering: false)
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == true && r.s.state == .connecting)
        }
        run("finishing during a gap saves a partial ride") { r in
            r.riding()
            r.drop()
            r.s.requestBoundary(.finish)
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == true)
        }
        run("a ride never resumes on a changed board") { r in
            r.riding()
            r.drop()
            r.advance(1)
            r.set(.firmware, Array("v2.7.1".utf8))
            r.discover()
            r.respond()
            precondition(r.s.active == nil && r.s.boardChanged && r.s.prefs.rides.first?.interrupted == true)
        }
        run("a ride never resumes while charging") { r in
            r.riding()
            r.drop()
            r.advance(1)
            r.set(.charging, [3])
            r.discover()
            r.respond()
            precondition(r.s.active == nil && r.s.board.isCharging == true)
        }
        run("one stalled read does not end a ride") { r in
            r.riding()
            let id = r.s.active!.id
            for c in r.peer.services!.flatMap({ $0.characteristics! }) where c.field == .speed { c.isNotifying = false }
            r.advance(30, except: [.speed])
            if r.peer.state == .disconnecting { r.closed(); r.advance(1); r.discover(); r.respond() }
            r.advance(5)
            precondition(r.s.active?.id == id)
        }
        run("one odd odometer sample does not end a ride") { r in
            r.riding()
            let ride = r.s.active!
            r.now += 2
            r.notify(.odometer, [1, 0, 0, 0])
            precondition(r.s.active?.ticks == ride.ticks && r.s.active?.clean == false)
            r.set(.odometer, [0x10, 0x40, 0x9c, 0])
            r.advance(4)
            precondition(r.s.active?.id == ride.id && r.s.active!.ticks > ride.ticks)
        }
        run("a confirmed odometer reset ends the ride") { r in
            r.riding()
            r.set(.odometer, [1, 0, 0, 0])
            r.now += 2
            r.notify(.odometer, [1, 0, 0, 0])
            precondition(r.s.active != nil)
            r.now += 2
            r.notify(.odometer, [2, 0, 0, 0])
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == true)
        }
        run("missing battery data only excludes the ride from range") { r in
            r.riding()
            let id = r.s.active!.id
            r.notify(.battery, [])
            r.set(.battery, [])
            r.set(.odometer, [0x10, 0x40, 0x9c, 0])
            r.advance(60)
            precondition(r.s.active?.id == id && r.s.active?.clean == false && r.connects == 2)
            r.s.requestBoundary(.finish)
            r.respond()
            precondition(r.s.prefs.rides.first?.interrupted == false && r.s.prefs.rides.first?.eligible == false)
        }
        run("ride can finish without a working odometer") { r in
            r.riding()
            r.handle(.odometer).properties = []
            r.s.requestBoundary(.finish)
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == true)
            r.handle(.odometer).properties = [.read, .notify, .write]
        }
        run("P0-2 ride ended in background, then reopen") { r in
            r.riding()
            r.leave()
            r.s.endRide(interrupted: true)
            precondition(r.peer.state == .disconnecting)
            r.closed()
            let n = r.connects
            r.open()
            precondition(r.connects == n + 1)
        }
        run("the Watch starts a ride while Coast is in the background") { r in
            r.verified()
            r.rest()
            let n = r.connects
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            precondition(r.s.canConnectForRide && r.s.startRideFromWatch() == .connecting)
            // A second tap joins the first request.
            precondition(r.s.startRideFromWatch() == .connecting && r.connects == n + 1)
            r.discover()
            r.respond()
            precondition(r.s.active != nil && r.s.rideRequest == nil && r.s.needsClock)
            precondition(packets.last?.rideStart == r.s.active?.start && r.s.startRideFromWatch() == nil)
            precondition(UIApplication.shared.expirations.isEmpty)
            r.assertNothingReplayed()
        }
        run("the Watch launches Coast in the background") { r in
            r.verified()
            r.s.disconnect()
            r.closed()
            // A fresh process without a scene. The radio turns on after the request.
            let s = BoardSession(defaults: r.defaults)
            s.clock = { r.now }
            s.enteredBackground()
            precondition(s.state == .offline && !s.needsClock && s.canConnectForRide)
            precondition(s.startRideFromWatch() == .connecting)
            let central = CBCentralManager.current!
            central.peers = [r.peer]
            s.centralManagerDidUpdateState(central)
            precondition(central.attempts == [r.peer.identifier] && s.needsClock)
            precondition(UIApplication.shared.expirations.count == 1)
            // Giving up leaves nothing behind.
            s.disconnect()
            precondition(s.rideRequest == nil && s.active == nil && s.state == .offline && !s.needsClock)
            r.peer.state = .disconnected
            s.centralManager(central, didDisconnectPeripheral: r.peer, error: nil)
            precondition(UIApplication.shared.expirations.isEmpty && central.attempts.count == 1)
        }
        run("a Watch start says why it can't connect") { r in
            precondition(r.s.startRideFromWatch() == .refused("Pair your board on iPhone"))
            r.verified()
            precondition(r.s.startRideFromWatch() == nil)
            r.drop(.peerRemovedPairingInformation)
            precondition(r.s.startRideFromWatch() == .refused("Pair again on iPhone") && r.s.rideRequest == nil)
            r.s.disconnect(forget: true)
            precondition(r.s.startRideFromWatch() == .refused("Pair your board on iPhone") && r.s.rideRequest == nil)
        }
        run("ending the Watch workout while iPhone connects starts no ride") { r in
            r.verified()
            r.rest()
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            precondition(r.s.startRideFromWatch() == .connecting)
            precondition(r.s.cancelRideFromWatch() && r.s.rideRequest == nil)
            precondition(!r.s.cancelRideFromWatch(), "Nothing left to withdraw")
            precondition(packets.last?.rideNotice == nil)
            // In the background, withdrawing the only reason to connect lets the board go.
            precondition(r.s.state == .offline && !r.s.needsClock)
            precondition(r.s.active == nil && r.s.prefs.rides.isEmpty)
            r.closed()
            precondition(UIApplication.shared.expirations.isEmpty)
            r.assertNothingReplayed()
        }
        run("a Watch start that fails tells the Watch why") { r in
            r.verified()
            r.rest()
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            precondition(r.s.startRideFromWatch() == .connecting)
            r.failToConnect(.peerRemovedPairingInformation)
            precondition(r.s.rideRequest == nil && r.s.active == nil)
            precondition(packets.last?.rideNotice == "No ride. Pair again on iPhone")
            precondition(UIApplication.shared.expirations.isEmpty, "Nothing holds the process for a withdrawn start")
            precondition(r.s.watchPacket(at: r.now.addingTimeInterval(61)).rideNotice == nil)
            r.s.requestBoundary(.start)
            precondition(r.s.watchPacket(at: r.now).rideNotice == nil, "A new start clears an old reason")
            r.assertNothingReplayed()
        }
    }

    // MARK: Controls

    static func controls() {
        run("the first Beams tap needs confirmation, later taps don't", writes: 2) { r in
            r.parked()
            precondition(r.s.lightsNeedConfirmation)
            r.s.change(.lights, to: 0, on: r.s.linkID)
            precondition(r.s.pending == nil && r.peer.writes.isEmpty)
            lights(r, to: 0, confirmed: true)
            precondition(!r.s.lightsNeedConfirmation && r.s.confirmations == 1)
            r.advance(4)
            lights(r, to: 1)
            precondition(r.peer.writes.map { Array($0.1) } == [[0], [1]] && r.s.confirmations == 2)
            precondition(!BoardSession(defaults: r.defaults).lightsNeedConfirmation)
            r.s.disconnect(forget: true)
            precondition(BoardSession(defaults: r.defaults).lightsNeedConfirmation)
        }
        run("automatic lights and full-byte brightness can still change", writes: 2) { r in
            r.set(.lights, [2])
            r.set(.brightness, [255])
            r.parked()
            r.s.lightingScreen = true
            r.respond()
            precondition(r.s.board.display(.brightness) == "Unknown (255)", "Never shown as 100%")
            r.s.change(.brightness, to: 101, on: r.s.linkID, confirmed: true)
            r.s.change(.lights, to: 2, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == nil)
            lights(r, to: 1, confirmed: true)
            r.advance(4)
            r.s.change(.brightness, to: 50, on: r.s.linkID)
            finishWrite(r, .brightness, [50])
            precondition(r.s.board.byte(.brightness) == 50)
        }
        run("a tap made before a reconnect is never replayed") { r in
            r.parked()
            let link = r.s.linkID
            r.s.change(.lights, to: 0, on: link, confirmed: true)
            precondition(r.s.pending == .lights)
            r.drop()
            r.advance(1)
            r.discover()
            r.respond()
            r.advance(10)
            r.s.change(.lights, to: 0, on: link, confirmed: true)
            r.s.selectMode(0, on: link, from: 2, count: 3, confirmed: true)
            precondition(r.s.canChangeLights(at: r.now))
            r.assertNothingReplayed()
        }
        run("an unconfirmed light change warns, reconnects and isn't resent", writes: 1) { r in
            r.parked()
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            r.respond()
            precondition(r.peer.writes.count == 1 && r.s.pending == .lights)
            r.drop()
            precondition(r.s.message?.title.contains("unconfirmed") == true && r.s.pending == nil)
            r.advance(1)
            r.discover()
            r.respond()
            r.advance(20)
            precondition(r.s.trust == .verified)
        }
        run("movement during the checks blocks the write") { r in
            r.parked()
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            r.set(.speed, [0x28, 0x0a])
            r.respond()
            precondition(r.s.pending == nil && r.s.state == .live && r.s.notice != nil)
            r.advance(3)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .moving)
        }
        run("charging blocks every control") { r in
            r.set(.charging, [2])
            r.verified()
            r.advance(5)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .charging)
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
        }
        run("P0-9 interrupted mode check, nothing sent") { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            precondition(r.s.pending == .mode)
            r.s.resignedActive()
            r.s.becameActive()
            precondition(r.s.state == .live && r.s.pending == nil)
        }
        run("P0-9 failed mode pre-check, nothing sent") { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            let field = r.peer.reads.first!.field
            r.reply(field, error: NSError(domain: CBATTErrorDomain, code: 14))
            precondition(r.s.state == .live && r.s.pending == nil)
        }
        run("a confirmed mode change sends one write", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            finishWrite(r, .mode, [0])
            precondition(r.s.board.modeName == "Beginner" && r.s.confirmations == 1 && r.s.message == nil)
        }
        run("a mode readback that disagrees warns and reconnects", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            r.respond()
            precondition(r.s.message?.title.contains("unconfirmed") == true && r.peer.state == .disconnecting)
            r.closed()
            r.discover()
            r.respond()
        }
        run("Coast never asks for the serial, remote or update services") { r in
            r.parked()
            let forbidden = ["58856524", "58856525", "588560E2", "F4C4772C", "AFC05DA0", "00001016"]
            let known = BoardServices.supported.union(Field.allCases.map(\.uuid))
            precondition(known.allSatisfy { id in !forbidden.contains { id.hasPrefix($0) } })
            precondition(Field.settable.isDisjoint(with: [.modeCount, .name, .boardUnits, .power]))
            for field in Field.allCases where !Field.settable.contains(field) {
                r.s.change(field, to: 1, on: r.s.linkID, confirmed: true)
            }
            precondition(r.s.pending == nil)
        }
    }

    // MARK: Release 16 link fixes

    static func linkFixes() {
        run("S10 a timed-out ride request never records a late reply") { r in
            r.verified()
            r.drop()
            r.advance(1, answering: false)
            precondition(r.peer.state == .connecting)
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            precondition(r.s.startRideFromWatch() == .connecting && r.s.rideRequest != nil)
            r.advance(40, answering: false)
            r.discover()
            r.respond(except: [.odometer])
            precondition(r.s.awaitingMileage && r.s.active == nil)
            r.advance(5, answering: false)
            precondition(r.s.rideRequest == nil && !r.s.awaitingMileage)
            precondition(packets.last?.rideNotice == "No ride. Board didn’t answer")
            r.respond()
            r.advance(3)
            precondition(r.s.active == nil && r.s.prefs.rides.isEmpty)
            precondition(UIApplication.shared.expirations.isEmpty, "\(UIApplication.shared.expirations.count)")
        }
        run("S11 a Watch start on a charging board tells the Watch and lets go") { r in
            r.verified()
            r.rest()
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            r.set(.charging, [2])
            precondition(r.s.startRideFromWatch() == .connecting)
            r.discover()
            r.respond()
            precondition(r.s.active == nil && r.s.rideRequest == nil && !r.s.awaitingMileage)
            precondition(packets.last?.rideNotice == "No ride. Board is charging")
            precondition(r.peer.state == .disconnecting)
            r.closed()
            precondition(UIApplication.shared.expirations.isEmpty && r.s.state == .offline, "\(UIApplication.shared.expirations.count) \(r.s.state) \(r.s.phase)")
        }
        run("an Unlock that finds no board goes back to looking") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.closed()
            precondition(r.peer.state == .connecting && r.s.unlocking)
            precondition(r.s.controlLock(for: .lights, at: r.now) == .checking)
            r.advance(Int(BoardSession.unlockWait) + 1, answering: false)
            precondition(!r.s.unlocking && r.s.controlLock(for: .lights, at: r.now) == .offline)
            if r.peer.state == .disconnecting { r.closed() }
            r.advance(3, answering: false)
            precondition(r.peer.state == .connecting, "The normal pending connect takes over")
            r.discover()
            r.respond()
            precondition(r.s.trust == .verified)
        }
        run("turning Bluetooth off ends an Unlock wait") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.closed()
            precondition(r.s.unlocking)
            r.power(.poweredOff)
            precondition(!r.s.unlocking && r.s.controlLock(for: .lights, at: r.now) != .checking)
        }
        run("leaving Coast ends an Unlock wait") { r in
            r.firstLink()
            r.s.unlockControls(on: r.s.linkID)
            r.closed()
            precondition(r.s.unlocking)
            r.leave()
            precondition(!r.s.unlocking && r.s.controlLock(for: .lights, at: r.now) != .checking)
        }
        run("a battery lapse ends an unsent tap, even if the reply comes back") { r in
            r.parked()
            while r.now.timeIntervalSince(r.s.board.dates[.battery]!) < 34 { r.advance(1, except: [.battery]) }
            precondition(r.peer.reads.contains { $0.field == .battery })
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == .lights)
            r.advance(2, answering: false)
            precondition(r.s.pending == nil, "The clock saw the lapse")
            r.reply(.battery)
            r.respond()
            r.advance(2)
            r.assertNothingReplayed()
        }
        run("a late battery reply can't restore trust for a waiting tap") { r in
            r.parked()
            while r.now.timeIntervalSince(r.s.board.dates[.battery]!) < 34 { r.advance(1, except: [.battery]) }
            r.s.change(.lights, to: 0, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == .lights)
            // The clock was suspended: the reply arrives first.
            r.now += 2
            r.reply(.battery)
            precondition(r.s.pending == nil)
            r.respond()
            r.assertNothingReplayed()
        }
        run("a late battery reply cannot restore trust for a waiting mode change") { r in
            r.parked()
            while r.now.timeIntervalSince(r.s.board.dates[.battery]!) < 34 { r.advance(1, except: [.battery]) }
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            precondition(r.s.pending == .mode)
            // Past the battery limit, while speed is still fresh enough for a mode change.
            r.now += 1.5
            r.reply(.battery)
            precondition(r.s.pending == nil)
            r.respond()
            r.assertNothingReplayed()
        }
        run("a protected battery read after the dashboard shows asks to pair again") { r in
            r.firstLink()
            for attempt in 1...2 {
                r.drop()
                if r.peer.state != .connecting { r.advance(16, answering: false) }
                precondition(r.peer.state == .connecting)
                r.discover()
                r.respond(except: [.battery])
                precondition(r.s.state == .live, "The dashboard is already showing")
                r.reply(.battery, error: att(.insufficientEncryption))
                precondition(r.peer.state == .disconnecting, "The link ends, attempt \(attempt)")
                r.closed()
            }
            precondition(r.s.hold == .pairing && r.s.failure == .pairing)
        }
        run("Refresh reconnects when a characteristic discovery never called back") { r in
            r.firstLink()
            r.drop()
            r.advance(1, answering: false)
            r.peer.reads.removeAll()
            r.peer.queries.removeAll()
            r.peer.state = .connected
            r.s.centralManager(r.central, didConnect: r.peer)
            r.s.peripheral(r.peer, didDiscoverServices: nil)
            let queries = r.peer.queries
            r.peer.queries.removeAll()
            for service in queries.reversed() where service.uuid.uuidString != Field.firmware.service {
                r.s.peripheral(r.peer, didDiscoverCharacteristicsFor: service, error: nil)
            }
            r.respond()
            r.advance(30)
            precondition(r.s.state == .live && r.s.trust == .inspection)
            let n = r.connects
            r.s.refreshReadings()
            precondition(r.peer.state == .disconnecting, "Nothing on this link can recover the missing handle")
            r.closed()
            precondition(r.connects == n + 1)
        }
        run("a ride ended by a rejected sample keeps its last accepted values") { r in
            r.riding()
            r.advance(4)
            let ride = r.s.active!
            r.drop()
            r.advance(1, answering: false)
            r.set(.battery, [95])
            r.set(.charging, [3])
            r.discover()
            r.respond()
            let saved = r.s.prefs.rides.first!
            precondition(r.s.active == nil && saved.id == ride.id && saved.interrupted && !saved.clean)
            precondition(saved.ticks == ride.ticks && saved.remaining == ride.remaining && saved.end == ride.end)
            precondition(r.s.finished?.note == "Charging started.")
        }
        run("a gap over ten minutes ends the ride on the first reply, before any tick") { r in
            r.riding()
            let ride = r.s.active!
            r.leave()
            r.drop()
            for expire in UIApplication.shared.expirations.values { expire() }
            precondition(r.peer.state == .connecting)
            // Suspended through the whole gap: no clock tick runs.
            r.now += 1800
            r.discover()
            r.respond()
            let saved = r.s.prefs.rides.first!
            precondition(r.s.active == nil && saved.id == ride.id && saved.interrupted && saved.ticks == ride.ticks)
            precondition(r.s.finished?.note == "The board didn’t come back.")
        }
        run("odometer notifications stay off for the whole finish") { r in
            r.riding()
            precondition(r.handle(.odometer).isNotifying)
            r.s.requestBoundary(.finish)
            r.settle()
            precondition(!r.handle(.odometer).isNotifying && r.peer.reads.contains { $0.field == .odometer })
            r.advance(1, answering: false)
            precondition(!r.peer.switching.contains { $0.0.field == .odometer && $0.1 })
            r.respond()
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == false)
        }
        run("turning automatic connection off cancels a pending connect") { r in
            r.firstLink()
            r.rest()
            r.open()
            precondition(r.peer.state == .connecting)
            let n = r.connects
            let cancels = r.central.cancellations.count
            r.s.autoConnect = false
            precondition(r.central.cancellations.count == cancels + 1 && r.s.state == .offline)
            r.closed()
            r.advance(5)
            precondition(r.peer.state == .disconnected && r.connects == n)
            r.s.autoConnect = true
            precondition(r.peer.state == .connecting && r.connects == n + 1)
        }
        run("a late battery ID from another pack ends the ride") { r in
            let service = r.peer.services!.first { $0.uuid.uuidString == Field.packID.service }!
            let pack = CBCharacteristic(.packID, [1, 2, 3, 4])
            pack.service = service
            service.characteristics!.append(pack)
            r.riding()
            let ride = r.s.active!
            precondition(!ride.source.hasSuffix("/—"))
            r.drop()
            r.advance(1, answering: false)
            r.set(.packID, [9, 9, 9, 9])
            r.discover()
            r.respond(except: [.packID])
            r.advance(14, except: [.packID])
            precondition(r.s.active?.id == ride.id && r.s.rideGap == nil, "A stalled pack read lets the ride resume")
            r.reply(.packID)
            precondition(r.s.active == nil && r.s.prefs.rides.first?.interrupted == true)
            precondition(r.s.prefs.rides.first?.remaining == ride.remaining)
            precondition(r.s.finished?.note == "The battery changed.")
        }
        run("one low odometer sample after a reconnect doesn't end the ride") { r in
            r.riding()
            r.notify(.odometer, [0x10, 0x40, 0x9c, 0])
            r.advance(4)
            let ride = r.s.active!
            r.drop()
            r.advance(1, answering: false)
            // The copy on disk lagged behind, so only the ride can tell this sample is low.
            r.s.prefs.mileage = nil
            r.set(.odometer, [0x08, 0x40, 0x9c, 0])
            r.discover()
            r.respond(except: [.odometer])
            r.reply(.odometer)
            precondition(r.s.active?.id == ride.id && r.s.rideGap != nil, "\(String(describing: r.s.active?.ticks)) \(ride.ticks) \(String(describing: r.s.board.ticks)) \(String(describing: r.s.rideGap)) \(String(describing: r.s.message)) \(r.s.prefs.rides.count)")
            r.set(.odometer, [0x14, 0x40, 0x9c, 0])
            r.advance(4)
            precondition(r.s.active?.id == ride.id && r.s.rideGap == nil && r.s.active!.ticks > ride.ticks)
        }
        run("a second low odometer sample after a reconnect ends the ride") { r in
            r.riding()
            r.notify(.odometer, [0x10, 0x40, 0x9c, 0])
            r.advance(4)
            let ride = r.s.active!
            r.drop()
            r.advance(1, answering: false)
            r.s.prefs.mileage = nil
            r.set(.odometer, [0x08, 0x40, 0x9c, 0])
            r.discover()
            r.respond(except: [.odometer])
            r.reply(.odometer)
            precondition(r.s.active != nil)
            r.advance(4)
            precondition(r.s.active == nil && r.s.prefs.rides.first?.ticks == ride.ticks)
            precondition(r.s.finished?.note == "The odometer changed.")
        }
        run("BT1 a Watch start late in the background grace records a ride") { r in
            r.parked()
            r.leave()
            // Charging is now too old to start a ride, and nothing reads it in the background
            // unless the ride request counts as recording.
            r.now += 22
            precondition(r.s.state == .live && !r.s.needsClock)
            precondition(!r.s.board.fresh(.charging, at: r.now, seconds: 25))
            precondition(r.s.startRideFromWatch() == .connecting && r.s.rideRequest != nil && r.s.needsClock)
            r.respond()
            r.advance(12)
            precondition(r.s.active != nil && r.s.rideRequest == nil)
            // The end of the grace period no longer lets go of the board.
            r.s.releaseLink()
            precondition(r.s.state == .live && r.s.active != nil)
        }
        run("BT2 a background ride without notifications keeps reading with no clock") { r in
            r.firstLink()
            r.advance(3)
            r.s.requestBoundary(.start)
            r.respond()
            precondition(r.s.active != nil && r.s.trust == .recorded && r.peer.subscriptions.isEmpty)
            r.leave()
            var counts: [Field: Int] = [:]
            for _ in 0..<80 {
                r.now += 0.5
                guard let c = r.peer.reads.first else { break }
                counts[c.field, default: 0] += 1
                r.reply(c.field)
            }
            precondition((counts[.speed] ?? 0) >= 20 && (counts[.odometer] ?? 0) >= 10, "\(counts)")
            precondition((counts[.battery] ?? 0) >= 1 && (counts[.charging] ?? 0) >= 1, "\(counts)")
            precondition(!r.peer.reads.isEmpty, "One read is always in flight")
            r.open()
            r.advance(1)
        }
        run("BT2 a failed background read doesn't end the read chain") { r in
            r.firstLink()
            r.advance(3)
            r.s.requestBoundary(.start)
            r.respond()
            precondition(r.s.active != nil && r.peer.subscriptions.isEmpty)
            r.leave()
            for _ in 0..<40 {
                r.now += 0.5
                guard let c = r.peer.reads.first else { break }
                r.reply(c.field)
            }
            // Speed and odometer both fail, so each waits before a retry.
            var failed: Set<Field> = []
            for _ in 0..<10 where failed.count < 2 {
                r.now += 0.2
                guard let c = r.peer.reads.first else { break }
                if c.field == .speed || c.field == .odometer {
                    failed.insert(c.field)
                    r.reply(c.field, error: att(.unlikelyError))
                } else {
                    r.reply(c.field)
                }
            }
            precondition(failed.count == 2 && r.peer.state == .connected)
            precondition(!r.peer.reads.isEmpty, "Battery or charging keeps the chain going")
            r.open()
        }
        run("BT1 a Watch start on a charging board in the background grace says why at once") { r in
            r.parked()
            r.set(.charging, [2])
            r.advance(20)
            precondition(r.s.board.isCharging == true)
            r.leave()
            r.now += 5
            precondition(r.s.startRideFromWatch() == .refused("No ride. Board is charging"))
            precondition(r.s.rideRequest == nil && r.s.active == nil)
            if r.peer.state == .disconnecting { r.closed() }
            precondition(UIApplication.shared.expirations.isEmpty)
        }
        run("BT3 a mode notification after the acknowledgement never confirms it", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            precondition(r.peer.writes.count == 1)
            r.set(.mode, [0])
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            while !r.peer.reads.contains(where: { $0.field == .mode }), let field = r.peer.reads.first?.field {
                r.reply(field)
            }
            precondition(r.s.pending == .mode)
            // Core Bluetooth delivers a notification through the same callback as the reply.
            r.handle(.mode).isNotifying = true
            r.reply(.mode)
            r.handle(.mode).isNotifying = false
            precondition(r.s.confirmations == 0 && r.s.message?.title.contains("unconfirmed") == true)
        }
        run("BT4 withdrawing a Watch start on iPhone tells the Watch why") { r in
            r.verified()
            r.drop()
            r.advance(1, answering: false)
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            precondition(r.s.startRideFromWatch() == .connecting)
            r.s.disconnect()
            precondition(r.s.rideRequest == nil && packets.last?.rideNotice == "No ride. Disconnected on iPhone")
            r.closed()
            precondition(r.s.startRideFromWatch() == .connecting)
            r.s.scan()
            precondition(r.s.rideRequest == nil && packets.last?.rideNotice == "No ride. iPhone is looking for boards")
        }
        run("BT4 a changed board withdraws a Watch start with a reason") { r in
            r.verified()
            r.rest()
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            r.set(.firmware, Array("v2.7.1".utf8))
            precondition(r.s.startRideFromWatch() == .connecting)
            r.discover()
            r.respond()
            precondition(r.s.rideRequest == nil && r.s.active == nil)
            precondition(packets.last?.rideNotice == "No ride. Review board on iPhone")
            if r.peer.state == .disconnecting { r.closed() }
        }
        run("BT5 a Watch end never withdraws a start made on iPhone") { r in
            r.verified()
            r.advance(3)
            r.s.requestBoundary(.start)
            precondition(r.s.awaitingMileage && !r.s.cancelRideFromWatch())
            r.respond()
            precondition(r.s.active != nil)
            r.s.requestBoundary(.finish)
            r.respond()
            r.advance(3)
            r.s.requestBoundary(.start)
            r.s.watchRequestedBoundary()
            precondition(r.s.cancelRideFromWatch() && !r.s.awaitingMileage)
        }
        run("a Watch start dropped when the phone locks tells the Watch") { r in
            r.verified()
            r.advance(3)
            var packets: [WatchPacket] = []
            r.s.onWatchPacket = { packets.append($0) }
            r.s.requestBoundary(.start)
            r.s.watchRequestedBoundary()
            r.leave()
            precondition(!r.s.awaitingMileage && packets.last?.rideNotice == "No ride. Keep Coast open to start")
        }
        run("GPS for a ride started in the background waits for the iPhone to open") { r in
            r.verified()
            r.rest()
            r.s.prefs.useGPS = true
            precondition(r.s.startRideFromWatch() == .connecting)
            r.discover()
            r.respond()
            precondition(r.s.active != nil && r.s.gps.tracking && r.s.gps.waitingForForeground)
            precondition(r.s.watchPacket(at: r.now).gpsHint == RideGPS.openPhone)
        }
    }

    // MARK: Beams settings (reported on a real board)

    static let settings: [(Field, Int)] = [(.brightness, 50), (.startup, 1), (.pattern, 0)]

    static func beams() {
        run("root cause (a): settings without a write say so, send nothing, and Beams still works", writes: 1) { r in
            for (field, _) in settings { r.handle(field).properties = [.read] }
            r.parked()
            precondition(r.s.controlLock(for: .lights, at: r.now) == nil)
            for (field, value) in settings {
                precondition(r.s.controlLock(for: field, at: r.now) == .unavailable && !r.s.writable.contains(field))
                r.s.change(field, to: value, on: r.s.linkID, confirmed: true)
                precondition(r.s.pending == nil && r.s.notice == "\(field.label) can’t be changed on this board.", r.s.notice ?? "nil")
                precondition(r.s.failureDetail == "Beams · \(field.label) · properties: Read", r.s.failureDetail ?? "nil")
            }
            lights(r, to: 0, confirmed: true)
        }
        run("root cause (a): a setting that can't be read is named") { r in
            r.handle(.startup).properties = [.write]
            r.parked()
            r.s.change(.startup, to: 1, on: r.s.linkID, confirmed: true)
            precondition(r.s.notice == "Lights at startup can’t be read on this board.", r.s.notice ?? "nil")
            precondition(r.s.board.byte(.startup) == nil && r.s.access[.startup]?.status(.startup, on: r.s.board) == "No read available")
        }
        run("root cause (b): an unreadable setting is unknown, not off, and is read again on request", writes: 1) { r in
            r.set(.startup, [0, 0])
            r.parked()
            r.s.lightingScreen = true
            r.respond()
            precondition(r.s.board.byte(.startup) == nil && r.s.access[.startup]?.invalid == true)
            r.s.change(.startup, to: 1, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == nil && r.s.notice == "Couldn’t read Lights at startup. Try again.", r.s.notice ?? "nil")
            r.set(.startup, [0])
            r.advance(3)
            precondition(r.s.board.byte(.startup) == 0, "The tap asked for one more read")
            r.s.change(.startup, to: 1, on: r.s.linkID, confirmed: true)
            finishWrite(r, .startup, [1])
        }
        run("success: brightness, startup and blink each write once with response and read back", writes: 3) { r in
            r.parked()
            r.s.lightingScreen = true
            r.respond()
            for (field, value) in settings {
                r.s.change(field, to: value, on: r.s.linkID, confirmed: true)
                finishWrite(r, field, [UInt8(value)])
                precondition(r.s.board.byte(field) == value && r.s.notice == nil)
                r.advance(4)
            }
            precondition(r.peer.writeTypes == [.withResponse, .withResponse, .withResponse] && r.s.confirmations == 3)
        }
        run("opening the Beams sheet reads each setting once and never polls") { r in
            r.parked()
            let start = r.peer.readLog.count
            let settingReads = { r.peer.readLog.dropFirst(start).filter { [.brightness, .startup, .pattern].contains($0) }.count }
            r.s.lightingScreen = true
            precondition(settingReads() == 3)
            r.advance(60)
            precondition(settingReads() == 3, "\(settingReads()) reads")
            r.s.lightingScreen = false
            r.advance(30)
            precondition(settingReads() == 3)
            r.s.lightingScreen = true
            r.advance(30)
            precondition(settingReads() == 6)
        }
        run("cancelling the first confirmation sends nothing") { r in
            r.parked()
            let before = r.s.notice
            let change = r.s.lightTap(.brightness, to: 50)
            precondition(change?.field == .brightness && r.s.pending == nil && r.s.notice == before, r.s.notice ?? "nil")
            r.advance(5)
        }
        run("a refused tap says why before asking for confirmation") { r in
            r.parked()
            r.set(.speed, [0x28, 0x0a])
            r.advance(1)
            precondition(r.s.lightTap(.brightness, to: 50) == nil && r.s.notice == "Board moving.", r.s.notice ?? "nil")
        }
        run("charging names itself") { r in
            r.set(.charging, [2])
            r.verified()
            r.advance(5)
            r.s.change(.pattern, to: 0, on: r.s.linkID, confirmed: true)
            precondition(r.s.notice == "Charging." && r.s.failureDetail == "Beams · Blink when braking · charging", r.s.notice ?? "nil")
        }
        run("moving during the checks names itself") { r in
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == .brightness)
            r.set(.speed, [0x28, 0x0a])
            r.respond()
            precondition(r.s.pending == nil && r.s.notice == "Board moving.", r.s.notice ?? "nil")
        }
        run("root cause (e): an old lights reading names itself") { r in
            r.parked()
            for _ in 0..<15 where r.s.board.values[.lights] != nil { r.advance(1, except: [.lights]) }
            precondition(r.s.board.values[.lights] == nil && r.s.state == .live)
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == nil && r.s.notice == "Lights reading is old. Try again.", r.s.notice ?? "nil")
        }
        run("root cause (d): a failed read during the check names the setting") { r in
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            while !r.peer.reads.contains(where: { $0.field == .brightness }) { r.reply(r.peer.reads.first!.field) }
            r.reply(.brightness, error: att(.unlikelyError))
            precondition(r.s.pending == nil && r.s.notice == "Couldn’t read Brightness. Try again.", r.s.notice ?? "nil")
            precondition(r.s.failureDetail == "Beams · Brightness · brightness read failed" && r.s.state == .live)
        }
        run("a check interrupted by Control Center never says Not connected") { r in
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == .brightness)
            UIApplication.shared.applicationState = .inactive
            r.s.resignedActive()
            precondition(r.s.pending == nil && r.peer.state == .connected)
            precondition(r.s.notice == "No change sent. Try again." && r.s.failureDetail == "Beams · Brightness · app not active", r.s.notice ?? "nil")
            r.open()
        }
        run("no reply before the write ends the tap and says so") { r in
            r.parked()
            r.s.change(.pattern, to: 0, on: r.s.linkID, confirmed: true)
            // No poll runs during a check, so the speed reading lapses first and ends the tap (B1).
            r.advance(4, answering: false)
            precondition(r.s.pending == nil && r.s.notice == "Speed reading is old. Try again.", r.s.notice ?? "nil")
            r.advance(5, answering: false)
            precondition(r.s.pending == nil)
        }
        run("root cause (a): write without response is sent once and proven by its read-back", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            precondition(r.s.writable.contains(.brightness))
            precondition(r.s.access[.brightness]?.channels == "Read · Write without response offered")
            unacknowledged(r, .brightness, 50)
            r.set(.brightness, [50])
            r.reply(.brightness)
            precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.board.byte(.brightness) == 50)
        }
        run("write without response: an old first read-back is checked again", writes: 1) { r in
            r.handle(.pattern).properties = [.read, .writeWithoutResponse]
            r.parked()
            unacknowledged(r, .pattern, 0)
            r.reply(.pattern)
            precondition(r.s.pending == .pattern && r.peer.reads.isEmpty, "Waits for the next tick")
            r.set(.pattern, [0])
            r.advance(1)
            precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil)
        }
        run("write without response: a wrong read-back warns, reconnects, never resends", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            unacknowledged(r, .brightness, 50)
            r.set(.brightness, [35])
            r.reply(.brightness)
            precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
            precondition(r.peer.state == .disconnecting)
            r.closed()
            r.discover()
            r.respond()
            r.advance(20)
            precondition(r.s.trust == .verified)
        }
        run("write without response: the old value after every recheck is unconfirmed", writes: 1) { r in
            r.handle(.startup).properties = [.read, .writeWithoutResponse]
            r.parked()
            unacknowledged(r, .startup, 1)
            r.reply(.startup)
            r.advance(3)
            precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
        }
        // Review S3: the module may apply a Write Command late. The send lands between clock ticks.
        for applies in [true, false] {
            let name = applies ? "a module that applies 2.5 s after the send confirms"
                : "a module that never applies is unconfirmed after rechecks spread over 3 s, and nothing is resent"
            run("write without response: \(name)", writes: 1) { r in
                r.handle(.brightness).properties = [.read, .writeWithoutResponse]
                r.parked()
                let tick = r.now
                r.now += 0.9
                let before = r.peer.readLog.count
                unacknowledged(r, .brightness, 50)
                let sentAt = r.now
                var readBacks: [TimeInterval] = [0]
                r.reply(.brightness)
                for second in 1...6 where r.s.pending != nil {
                    r.now = tick + Double(second)
                    if applies, r.now.timeIntervalSince(sentAt) >= 2.5 { r.set(.brightness, [50]) }
                    let count = r.peer.readLog.count
                    if r.s.needsClock { r.s.tick() }
                    if r.peer.readLog.count > count { readBacks.append(r.now.timeIntervalSince(sentAt)) }
                    r.respond()
                }
                precondition(r.peer.readLog.dropFirst(before).filter { $0 == .brightness }.count == readBacks.count + 1)
                if applies {
                    precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil, "\(readBacks) \(r.s.message?.title ?? "")")
                } else {
                    precondition(readBacks.count == BeamsTransaction.rechecks + 1 && readBacks.last! >= 3, "\(readBacks)")
                    precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil && r.peer.state == .disconnecting)
                    r.closed()
                    r.advance(1)
                    r.discover()
                    r.respond()
                    r.advance(20)
                    precondition(r.s.trust == .verified && r.s.pending == nil)
                }
            }
        }
        run("write without response: no reply to the read-back is unconfirmed", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            unacknowledged(r, .brightness, 50)
            r.advance(9, answering: false)
            precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
        }
        run("write without response: a disconnect after the send is unconfirmed and not replayed", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            let link = r.s.linkID
            unacknowledged(r, .brightness, 50)
            r.drop()
            precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
            r.advance(1)
            r.discover()
            r.respond()
            r.advance(10)
            r.s.change(.brightness, to: 50, on: link, confirmed: true)
            precondition(r.s.notice == "The board reconnected. Try again." && r.s.pending == nil)
        }
        run("write without response into a full queue sends nothing") { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.peer.canSendWriteWithoutResponse = false
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            r.respond()
            precondition(r.s.pending == nil && r.s.notice == "Board busy. Try again.", r.s.notice ?? "nil")
        }
        run("an unverified link never blames the board's properties") { r in
            r.firstLink()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.notice == "Tap to unlock.", r.s.notice ?? "nil")
            r.s.unlockControls(on: r.s.linkID)
            r.closed()
            r.discover()
            r.respond(except: [.firmware])
            precondition(r.s.trust == .inspection && r.s.state == .live)
            r.s.change(.startup, to: 1, on: r.s.linkID, confirmed: true)
            precondition(r.s.notice == "Checking the board. Try again.", r.s.notice ?? "nil")
        }
        run("a setting that offers both writes always uses the acknowledged one", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .write, .writeWithoutResponse]
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            finishWrite(r, .brightness, [50])
            precondition(r.peer.writeTypes == [.withResponse])
        }
    }

    // MARK: A reading that lapses before the write ends an unsent command

    static func lapses() {
        run("a charging reading that lapses during the checks ends an unsent Beams tap") { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            holdUntilLastSecond(r, .charging)
            let tapped = r.peer.readLog.count
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == .brightness, r.s.notice ?? "nil")
            r.now += 1
            r.s.tick()
            precondition(r.s.board.values[.charging] == nil, "Charging lapsed while the tap waited")
            precondition(r.s.pending == nil && r.s.notice == "Charging reading is old. Try again.", r.s.notice ?? "nil")
            // The held reply arrives late, then every later poll answers normally. Nothing revives the tap.
            r.respond()
            r.advance(3)
            precondition(r.s.pending == nil && !r.peer.readLog.dropFirst(tapped).contains(.brightness), "No check ran for the ended tap")
        }
        // Each reading a Beams write rests on, at its freshness limit and just beyond, for both write types.
        for (held, name) in [(Field.charging, "Charging"), (.lights, "Lights")] {
            for type in [CBCharacteristicWriteType.withResponse, .withoutResponse] {
                let label = "\(name.lowercased()), \(type == .withResponse ? "with response" : "without response")"
                run("a tap inside the \(label) limit still writes once", writes: 1) { r in
                    if type == .withoutResponse { r.handle(.brightness).properties = [.read, .writeWithoutResponse] }
                    r.parked()
                    holdUntilLastSecond(r, held)
                    r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
                    // The held reply lands while the reading is still within its limit. It drains, the checks run again.
                    r.reply(held)
                    precondition(r.s.pending == .brightness, r.s.notice ?? "nil")
                    r.respond()
                    precondition(r.peer.writes.count == 1 && r.peer.writeTypes == [type])
                    r.set(.brightness, [50])
                    // A write without response read back the old value at once. Its recheck proves it.
                    if type == .withResponse { r.s.peripheral(r.peer, didWriteValueFor: r.handle(.brightness), error: nil) }
                    r.advance(2)
                    precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil, r.s.notice ?? "nil")
                }
                for tick in [true, false] {
                    run("a tap past the \(label) limit ends \(tick ? "at the next tick" : "before the late reply")") { r in
                        if type == .withoutResponse { r.handle(.brightness).properties = [.read, .writeWithoutResponse] }
                        r.parked()
                        holdUntilLastSecond(r, held)
                        r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
                        precondition(r.s.pending == .brightness)
                        r.now += 1
                        if tick { r.s.tick() }
                        r.reply(held)
                        precondition(r.s.pending == nil && r.s.notice == "\(name) reading is old. Try again.", r.s.notice ?? "nil")
                        r.respond()
                        r.advance(3)
                        precondition(r.s.pending == nil)
                    }
                }
            }
        }
        run("a mode check inside the charging limit still writes once", writes: 1) { r in
            r.s.controlScreen = true  // Mode changes need a mode reading under 12 s old.
            r.parked()
            holdUntilLastSecond(r, .charging)
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            precondition(r.s.pending == .mode, r.s.notice ?? "nil")
            r.reply(.charging)
            finishWrite(r, .mode, [0])
            precondition(r.s.board.modeName == "Beginner" && r.s.confirmations == 1)
        }
        for tick in [true, false] {
            run("a mode check past the charging limit ends \(tick ? "at the next tick" : "before the late reply")") { r in
                r.s.controlScreen = true
                r.parked()
                holdUntilLastSecond(r, .charging)
                r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
                precondition(r.s.pending == .mode, r.s.notice ?? "nil")
                r.now += 1
                if tick { r.s.tick() }
                r.reply(.charging)
                precondition(r.s.pending == nil && r.s.notice == "No change sent. Try again when the board is stopped.", r.s.notice ?? "nil")
                r.respond()
                r.advance(3)
                precondition(r.s.pending == nil)
            }
        }
    }

    /// Holds `held`'s parked poll until its last reading is in its final second: still fresh now,
    /// expired one second later.
    static func holdUntilLastSecond(_ r: Scenario, _ held: Field) {
        let limit = Snapshot.telemetryLimits(parked: true)[held]!
        var seconds = 0
        while !(r.peer.reads.contains { $0.field == held } && !r.s.board.fresh(held, at: r.now + 1, seconds: limit)) {
            r.advance(1, except: [held])
            seconds += 1
            precondition(seconds < 60, "The \(held.label.lowercased()) poll never went out")
        }
        precondition(r.s.board.values[held] != nil && r.s.beamsRefusal(.brightness, to: 50, on: r.s.linkID) == nil,
                     r.s.beamsRefusal(.brightness, to: 50, on: r.s.linkID)?.detail ?? "")
    }

    /// Answers the checks until a write without response goes out, leaving only its read-back pending.
    static func unacknowledged(_ r: Scenario, _ field: Field, _ value: Int) {
        r.s.change(field, to: value, on: r.s.linkID, confirmed: true)
        precondition(r.s.pending == field)
        while r.peer.writes.isEmpty {
            precondition(!r.peer.reads.isEmpty, "Checks stalled")
            r.reply(r.peer.reads.first!.field)
        }
        precondition(r.peer.writeTypes == [.withoutResponse] && Array(r.peer.writes[0].1) == [UInt8(value)])
        precondition(r.peer.reads.map(\.field) == [field], "The read-back follows at once")
    }

    static func lights(_ r: Scenario, to value: Int, confirmed: Bool = false) {
        r.s.change(.lights, to: value, on: r.s.linkID, confirmed: confirmed)
        finishWrite(r, .lights, [UInt8(value)])
    }

    static func finishWrite(_ r: Scenario, _ field: Field, _ bytes: [UInt8]) {
        precondition(r.s.pending == field)
        r.respond()
        precondition(r.peer.writes.last?.0 == field && Array(r.peer.writes.last!.1) == bytes)
        r.set(field, bytes)
        r.s.peripheral(r.peer, didWriteValueFor: r.handle(field), error: nil)
        r.respond()
        precondition(r.s.pending == nil)
    }
}
