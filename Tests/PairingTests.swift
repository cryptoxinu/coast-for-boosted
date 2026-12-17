import CoreBluetooth
import XCTest
@testable import Coast

final class PairingTests: XCTestCase {
    func testScanRecognizesRenamedBoardFromCoreBluetoothPayload() throws {
        let payload: [String: Any] = [
            CBAdvertisementDataLocalNameKey: "Midnight",
            CBAdvertisementDataOverflowServiceUUIDsKey: [CBUUID(string: Field.vehicle)],
            CBAdvertisementDataIsConnectable: NSNumber(value: true),
            CBAdvertisementDataManufacturerDataKey: Data([2, 0, 2, 7, 2, 255, 255, 255])
        ]
        let board = try XCTUnwrap(BoardAdvertisement(advertisement: payload, fallback: "Old name"))
        XCTAssertEqual(board.name, "Midnight")
        XCTAssertEqual(board.source, .vehicle)
        XCTAssertEqual(board.pairingHint, true)
        var remote = payload
        remote[CBAdvertisementDataServiceUUIDsKey] = BoardAdvertisement.remoteServices.map { CBUUID(string: $0) }
        XCTAssertNil(BoardAdvertisement(advertisement: remote, fallback: nil, remembered: true))
        var unavailable = payload
        unavailable[CBAdvertisementDataIsConnectable] = NSNumber(value: false)
        XCTAssertNil(BoardAdvertisement(advertisement: unavailable, fallback: nil))
    }

    func testBluetoothGuidanceDistinguishesUnavailableAndDenied() {
        XCTAssertNil(ScanIssue(state: .poweredOn))
        XCTAssertNil(ScanIssue(state: .unknown))
        XCTAssertNil(ScanIssue(state: .resetting))
        XCTAssertEqual(ScanIssue(state: .unauthorized), .permission)
        XCTAssertEqual(ScanIssue(state: .poweredOff), .off)
        XCTAssertEqual(ScanIssue(state: .unsupported), .unsupported)
        XCTAssertNotEqual(BoardStatus.bluetoothOff.title, BoardStatus.noPermission.title)
        XCTAssertNil(BoardStatus.bluetoothOff.action)
        XCTAssertEqual(BoardStatus.noPermission.action, .openSettings)
    }

    func testDiscoveryDeadlineBeginsAtActualScan() {
        let start = Date(timeIntervalSince1970: 100)
        let scan = BoardScan(start: start)
        XCTAssertEqual(scan.secondsLeft(at: start.addingTimeInterval(-1)), 20)
        XCTAssertEqual(scan.secondsLeft(at: start), 20)
        XCTAssertEqual(scan.secondsLeft(at: start.addingTimeInterval(19.5)), 1)
        XCTAssertEqual(scan.secondsLeft(at: start.addingTimeInterval(20)), 0)
        XCTAssertFalse(scan.acceptsResults(at: start.addingTimeInterval(20)))
        XCTAssertTrue(scan.acceptsResults(at: start.addingTimeInterval(19)))
    }
}

extension PairingTests {
    func testConnectionUsesCurrentRadioStateAndDoesNotDoubleConnect() {
        XCTAssertEqual(ConnectionStart(.disconnected), .connect)
        XCTAssertEqual(ConnectionStart(.connected), .discover)
        XCTAssertEqual(ConnectionStart(.connected, fromSystemList: true), .connect)
        XCTAssertEqual(ConnectionStart(.disconnected, fromSystemList: true), .connect)
        XCTAssertEqual(ConnectionStart(.connecting), .wait)
        XCTAssertEqual(ConnectionStart(.disconnecting), .busy)
    }

    func testInterruptionsMoveOnlyTheCurrentDeadline() {
        let start = Date(timeIntervalSince1970: 100)
        let deadline = start.addingTimeInterval(8)
        XCTAssertEqual(LinkPhase.fields(deadline: deadline).postponed(by: 20).deadline, start.addingTimeInterval(28))
        XCTAssertEqual(LinkPhase.services(deadline: deadline).postponed(by: 0), .services(deadline: deadline))
        XCTAssertNil(LinkPhase.connecting(deadline: nil).postponed(by: 20).deadline)
        for phase in [LinkPhase.idle, .waiting(retryAt: deadline), .live(since: start), .demo] {
            XCTAssertEqual(phase.postponed(by: 20), phase)
            XCTAssertNil(phase.deadline)
        }
    }

    @MainActor
    func testUnavailableBoardEndsSelectionWithVisibleRecovery() throws {
        let name = "CoastTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let session = BoardSession(defaults: store)
        session.pair(UUID())
        XCTAssertEqual(session.state, .offline)
        XCTAssertTrue(session.nearby.isEmpty)
        XCTAssertNil(session.boardScan)
        XCTAssertEqual(session.status, .notFound)
        XCTAssertEqual(session.status.actionTitle, "Try Again")
        XCTAssertNil(session.savedID)
        XCTAssertTrue(session.writable.isEmpty)
        session.preview()
        session.pair(UUID())
        XCTAssertTrue(session.demo)
    }
}

extension PairingTests {
    func testPairingDoesNotQueueTelemetryBeforeControllerReply() {
        var queue = InitialReads()
        XCTAssertTrue(queue.next(readable: [.battery], recognized: false).isEmpty)
        let available: Set<Field> = [.mode, .battery, .modeCount, .model]
        XCTAssertEqual(queue.next(readable: available, recognized: false), [.model])
        XCTAssertTrue(queue.next(readable: available, recognized: false).isEmpty)
        XCTAssertEqual(queue.next(readable: available, recognized: true), [.modeCount, .mode, .battery])
        XCTAssertEqual(queue.next(readable: available.union([.firmware]), recognized: true), [.firmware])
        XCTAssertTrue(queue.next(readable: available, recognized: true).isEmpty)
        for field in [Field.model, .modeCount, .mode, .firmware] { queue.received(field) }
        XCTAssertTrue(queue.awaitingResponse)
        queue.received(.battery)
        XCTAssertFalse(queue.awaitingResponse)
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testServiceChangeKeepsTheSelectedBoardAndRevokesStaleData() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        let id = UUID()
        session.simulateConnection(board: .demo, id: id)
        session.servicesChanged([])
        XCTAssertEqual(session.state, .live)
        XCTAssertEqual(session.board.byte(.battery), 82)
        let service = CBMutableService(type: CBUUID(string: Field.vehicle), primary: true)
        session.servicesChanged([service])
        XCTAssertEqual(session.state, .connecting)
        XCTAssertEqual(session.stage, .services)
        XCTAssertEqual(session.savedID, id)
        XCTAssertTrue(session.board.values.isEmpty)
        XCTAssertEqual(session.trust, .inspection)
        XCTAssertTrue(session.writable.isEmpty)
        session.disconnect()
        XCTAssertEqual(session.state, .offline)
    }
}
#endif

extension PairingTests {
    func testDiscoveryDiscardsTheObsoleteReplyBeforeRequestingAFreshService() throws {
        var discovery = BoardServices()
        let old = CBMutableService(type: CBUUID(string: Field.vehicle), primary: true)
        let new = CBMutableService(type: old.uuid, primary: true)
        let other = CBMutableService(type: CBUUID(string: "180D"), primary: true)
        XCTAssertTrue(discovery.start())
        XCTAssertFalse(discovery.invalidate([]))
        XCTAssertFalse(discovery.invalidate([other]))
        XCTAssertTrue(discovery.invalidate([old]))
        XCTAssertFalse(discovery.invalidate([old]))
        XCTAssertFalse(discovery.start())
        XCTAssertEqual(discovery.finish(), .rediscover)
        XCTAssertTrue(discovery.start())
        XCTAssertEqual(discovery.refreshes, 1)
        XCTAssertFalse(discovery.start())
        XCTAssertEqual(discovery.finish(), .accept)
        XCTAssertEqual(discovery.finish(), .ignore)
        XCTAssertNil(discovery.select([old]))
        let current = try XCTUnwrap(discovery.select([old, new, other]))
        XCTAssertEqual(current.count, 1)
        XCTAssertTrue(current.first === new)
        XCTAssertTrue(discovery.requestCharacteristics(for: new))
        XCTAssertFalse(discovery.acceptCharacteristics(for: old))
        XCTAssertTrue(discovery.acceptCharacteristics(for: new))
        XCTAssertFalse(discovery.acceptCharacteristics(for: new))
    }

    func testChangedFieldsDropOutstandingCallbacksAndRejectAmbiguousReplacements() {
        var discovery = BoardServices()
        let first = CBMutableService(type: CBUUID(string: Field.vehicle), primary: true)
        let second = CBMutableService(type: first.uuid, primary: true)
        let third = CBMutableService(type: first.uuid, primary: true)
        XCTAssertTrue(discovery.start())
        XCTAssertEqual(discovery.finish(), .accept)
        XCTAssertNotNil(discovery.select([first]))
        XCTAssertTrue(discovery.requestCharacteristics(for: first))
        XCTAssertTrue(discovery.invalidate([first]))
        XCTAssertFalse(discovery.acceptCharacteristics(for: first))
        XCTAssertTrue(discovery.start())
        XCTAssertEqual(discovery.finish(), .accept)
        XCTAssertNil(discovery.select([second, third]))
    }

    func testDashboardNeedsTheModelAndOneLiveReading() {
        var board = Snapshot.demo
        let now = Date.now
        XCTAssertTrue(board.canShowDashboard(at: now))
        board.ingest(.battery, [])
        XCTAssertTrue(board.canShowDashboard(at: now))
        board.ingest(.mode, [])
        XCTAssertFalse(board.canShowDashboard(at: now))
        board.ingest(.battery, [40], at: now)
        XCTAssertTrue(board.canShowDashboard(at: now))
        XCTAssertFalse(board.canShowDashboard(at: now.addingTimeInterval(36)))
        board.ingest(.model, [])
        XCTAssertFalse(board.canShowDashboard(at: now))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testInvalidationRevokesAVerifiedLinkAndPausesARide() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        let changed = CBMutableService(type: CBUUID(string: Field.vehicle), primary: true)
        let id = UUID()
        session.prefs.useGPS = false
        for recording in [false, true] {
            session.prefs.controllerRecords[id.uuidString] = ControllerRecord(.demo)
            session.simulateConnection(board: .demo, id: id)
            XCTAssertEqual(session.trust, .verified)
            let link = session.linkID
            if recording { session.beginRide(); XCTAssertNotNil(session.active) }
            session.servicesChanged([changed])
            XCTAssertNotEqual(session.linkID, link)
            XCTAssertEqual(session.trust, .inspection)
            XCTAssertTrue(session.writable.isEmpty)
            XCTAssertNil(session.pending)
            XCTAssertFalse(session.canChangeLights(at: .now))
            XCTAssertEqual(session.rideGap != nil, recording)
            XCTAssertEqual(session.active?.clean, recording ? false : nil)
            session.disconnect()
            XCTAssertEqual(session.state, .offline)
        }
        XCTAssertNil(session.active)
        XCTAssertEqual(session.prefs.rides.first?.interrupted, true)
        XCTAssertNil(session.failure)
    }
}
#endif

extension PairingTests {
    func testOneRediscoveryCoalescesOldServicesAndDoesNotDuplicateReads() {
        var discovery = BoardServices()
        let vehicle = CBMutableService(type: CBUUID(string: Field.vehicle), primary: true)
        let battery = CBMutableService(type: CBUUID(string: Field.battery.service), primary: true)
        let info = CBMutableService(type: CBUUID(string: Field.firmware.service), primary: true)
        let replacement = CBMutableService(type: vehicle.uuid, primary: true)
        XCTAssertTrue(discovery.start())
        XCTAssertEqual(discovery.finish(), .accept)
        XCTAssertNotNil(discovery.select([vehicle, battery, info]))
        XCTAssertTrue(discovery.requestCharacteristics(for: info))
        XCTAssertTrue(discovery.invalidate([vehicle]))
        XCTAssertTrue(discovery.start())
        XCTAssertFalse(discovery.invalidate([battery]))
        XCTAssertEqual(discovery.finish(), .accept)
        XCTAssertEqual(discovery.select([vehicle, replacement, battery, info])?.count, 2)
        XCTAssertFalse(discovery.requestCharacteristics(for: info))
        XCTAssertTrue(discovery.acceptCharacteristics(for: info))
        XCTAssertTrue(discovery.invalidate([replacement]))
        XCTAssertEqual(discovery.refreshes, 1)
    }

    func testRetiredReadCannotSatisfyANewRequestWithTheSameUUID() {
        var discovery = BoardServices()
        let uuid = CBUUID(string: Field.battery.uuid)
        let old = CBMutableCharacteristic(type: uuid, properties: .read, value: nil, permissions: .readable)
        let new = CBMutableCharacteristic(type: uuid, properties: .read, value: nil, permissions: .readable)
        discovery.retire(.battery, characteristic: old)
        XCTAssertTrue(discovery.isDraining(.battery, old))
        XCTAssertFalse(discovery.isDraining(.battery, new))
        XCTAssertFalse(discovery.discardOldReply(new))
        XCTAssertTrue(discovery.discardOldReply(old))
        XCTAssertFalse(discovery.isDraining(.battery, old))
        XCTAssertFalse(discovery.discardOldReply(old))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testShortBackgroundKeepsTheLinkWithoutUnlockingAnything() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        let id = UUID()
        session.simulateConnection(board: .demo, id: id)
        let link = session.linkID
        session.resignedActive()
        XCTAssertFalse(session.needsClock)
        session.enteredBackground()
        XCTAssertFalse(session.needsClock)
        XCTAssertNil(session.failure)
        XCTAssertEqual(session.state, .live)
        session.becameActive()
        XCTAssertEqual(session.linkID, link)
        XCTAssertEqual(session.savedID, id)
        XCTAssertEqual(session.trust, .recorded)
        XCTAssertTrue(session.needsClock)
        XCTAssertNotNil(session.baseline)
        XCTAssertTrue(session.writable.isEmpty)
        XCTAssertNil(session.board.byte(.speed))
        session.disconnect()
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testBackgroundReleaseSavesASnapshotAndForgetEndsEverything() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        var packets: [WatchPacket] = []
        session.onWatchPacket = { packets.append($0) }
        let id = UUID()
        store.set(id.uuidString, forKey: "paired")
        session.simulateConnection(board: .demo, id: id)
        session.releaseLink()
        XCTAssertEqual(session.state, .live, "Only a background link is released")
        session.enteredBackground()
        XCTAssertEqual(packets.last?.connected, true)
        // The snapshot is saved for the Watch and widgets before the link goes.
        XCTAssertEqual(session.lastReading?.battery, 82)
        let snapshot = session.lastReading
        session.releaseLink()
        XCTAssertEqual(session.state, .offline)
        XCTAssertFalse(session.needsClock)
        XCTAssertNil(session.failure)
        XCTAssertNil(session.message)
        XCTAssertTrue(session.autoConnect)
        XCTAssertEqual(session.hold, .none)
        session.ensureConnection()
        XCTAssertEqual(session.state, .offline, "Nothing reconnects a parked board in the background")
        let reopened = BoardSession(defaults: store)
        XCTAssertEqual(reopened.lastReading, snapshot)
        session.disconnect(forget: true)
        XCTAssertEqual(packets.last?.noBoard, true, "The Watch hears that the board was forgotten")
        session.becameActive()
        XCTAssertNil(session.savedID)
        XCTAssertNil(session.lastReading)
        XCTAssertEqual(session.state, .offline)
        XCTAssertNil(BoardSession(defaults: store).lastReading)
    }

    @MainActor
    func testControlsNeedARecordFromAnEarlierLink() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        let id = UUID()
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        session.simulateConnection(board: board, id: id)
        let old = session.linkID
        XCTAssertNotNil(session.baseline)
        XCTAssertEqual(session.trust, .recorded)
        XCTAssertEqual(session.controlLock(for: .lights, at: .now), .unlock)
        XCTAssertTrue(session.canUnlock)
        XCTAssertTrue(session.writable.isEmpty)
        session.change(.lights, to: 0, on: old, confirmed: true)
        session.selectMode(1, on: old, from: 2, count: 5, confirmed: true)
        XCTAssertNil(session.pending)
        XCTAssertEqual(session.board.byte(.lights), board.byte(.lights))
        XCTAssertEqual(session.board.modeNames.last, "Hyper")
        session.resignedActive()
        XCTAssertFalse(session.canUnlock)
        session.unlockControls(on: old)
        XCTAssertEqual(session.linkID, old)
        session.becameActive()
        session.disconnect()
        session.simulateConnection(board: board, id: id)
        XCTAssertEqual(session.trust, .verified)
        XCTAssertFalse(session.canUnlock)
        session.unlockControls(on: old)
        XCTAssertEqual(session.state, .live)
        session.change(.lights, to: 0, on: old, confirmed: true)
        XCTAssertNil(session.pending)
        session.disconnect()
        session.simulateConnection(board: .demo, id: id)
        XCTAssertTrue(session.boardChanged)
        XCTAssertEqual(session.status, .changed)
        XCTAssertEqual(session.trust, .inspection)
        XCTAssertEqual(session.controlLock(for: .lights, at: .now), .changed)
        XCTAssertEqual(session.boardDifferences, ["mode count"])
        XCTAssertTrue(session.writable.isEmpty)
        session.useNewDetails(on: old)
        XCTAssertTrue(session.boardChanged)
        session.useNewDetails(on: session.linkID)
        XCTAssertEqual(session.trust, .recorded, "New details never unlock the link they came from")
        session.disconnect()
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testInactivityRevokesParkedEvidenceButKeepsControllerAndRide() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        var board = Snapshot.demo
        board.ingest(.speed, [0, 0], at: Date.now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0])
        let id = UUID()
        session.simulateConnection(board: board, id: id)
        session.disconnect()
        session.simulateConnection(board: board, id: id)
        XCTAssertEqual(session.trust, .verified)
        XCTAssertTrue(session.board.stopped(at: .now))
        session.resignedActive()
        session.becameActive()
        XCTAssertFalse(session.board.stopped(at: .now))
        XCTAssertFalse(session.canChangeLights(at: .now))
        XCTAssertTrue(session.recordMatches)
        session.prefs.useGPS = false
        session.beginRide()
        let ride = try XCTUnwrap(session.active)
        session.enteredBackground()
        XCTAssertTrue(session.needsClock)
        XCTAssertEqual(session.active?.id, ride.id)
        XCTAssertNotNil(store.data(forKey: "inProgress"))
        session.becameActive()
        session.disconnect()
    }
}
#endif

extension PairingTests {
    @MainActor
    func testRememberedBoardSurvivesRelaunchAndReconnectsByDefault() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        store.set(id.uuidString, forKey: "paired")
        let first = BoardSession(defaults: store)
        XCTAssertEqual(first.savedID, id)
        XCTAssertTrue(first.autoConnect)
        XCTAssertNil(first.baseline)
        first.autoConnect = false
        let reopened = BoardSession(defaults: store)
        XCTAssertFalse(reopened.autoConnect)
        XCTAssertEqual(reopened.savedID, id)
        XCTAssertNil(reopened.baseline)
        XCTAssertFalse(reopened.canUnlock)
        reopened.disconnect(forget: true)
        let forgotten = BoardSession(defaults: store)
        XCTAssertNil(forgotten.savedID)
        XCTAssertFalse(forgotten.autoConnect)
    }
}

extension PairingTests {
    func testWatchPreferencesMigrateAndPersist() throws {
        var prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(Preferences()))
        XCTAssertEqual(prefs.watchLayout.main, .speed)
        prefs.watchLayout.right = .trip
        prefs.watchLayout.accent = .mint
        prefs.watchLayout.rightIcon = "star.fill"
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(prefs.watchLayout, saved.watchLayout)
        XCTAssertTrue(saved.valid)
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testPhoneAndWatchUseSameGearingAndExpireOriginalSpeed() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        var board = Snapshot.demo
        let now = Date.now
        // Reverse motion at 10 stock mph. The dashboard shows speed, not direction.
        board.ingest(.speed, [0x40, 0xf2], at: now.addingTimeInterval(-2))
        let id = UUID()
        session.simulateConnection(board: board, id: id)
        for (setup, expected) in [(Setup(parts: Parts(mm: 105, teeth: 68)), 10.808823529),
                                  (Setup(parts: Parts(mm: 85, teeth: 68)), 8.75),
                                  (Setup(), 10),
                                  (Setup(parts: Parts(mm: 90, teeth: 60), calibration: 1.1), 11.55)] {
            session.prefs.setup = setup
            XCTAssertEqual(try XCTUnwrap(session.correctedSpeed(at: now)), expected, accuracy: 0.000001)
            for metric in [false, true] {
                session.prefs.metric = metric
                let packet = session.watchPacket(at: now)
                let data = try JSONEncoder().encode(packet)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(id.uuidString))
                XCTAssertEqual(try JSONDecoder().decode(WatchPacket.self, from: data), packet)
                XCTAssertEqual(packet.reading(.speed, at: now).value, session.prefs.number(expected))
                XCTAssertEqual(packet.reading(.speed, at: now).unit, metric ? "km/h" : "mph")
                XCTAssertEqual(packet.reading(.speed, at: now.addingTimeInterval(1)), .missing)
                XCTAssertEqual(packet.reading(.battery, at: now).value, "82")
                XCTAssertEqual(packet.reading(.odometer, at: now).value, session.prefs.number(board.stockMiles))
                XCTAssertEqual(packet.reading(.ride, at: now), .missing)
                XCTAssertFalse(packet.isFresh(at: now.addingTimeInterval(8)))
                XCTAssertEqual(packet.reading(.battery, at: now.addingTimeInterval(9)), .missing)
            }
        }
        session.resignedActive()
        XCTAssertFalse(session.watchPacket(at: now).connected)
        session.disconnect()
        XCTAssertTrue(session.watchPacket(at: now).readings.isEmpty)
    }

    @MainActor
    func testEveryModeGetsARangeIncludingTwoModeBoards() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        var board = Snapshot.demo
        // Two modes are Beginner and Expert, which the board numbers 0 and 2.
        board.ingest(.modeCount, [2])
        board.ingest(.mode, [2])
        session.simulateConnection(board: board, id: UUID())
        let model = session.rangeModel
        let beginner = try XCTUnwrap(session.rangeEstimate(for: 0, model: model))
        let expert = try XCTUnwrap(session.rangeEstimate)
        XCTAssertEqual(session.rangeEstimate(for: 2, model: model), expert)
        XCTAssertGreaterThan(beginner.miles, expert.miles, "A gentler mode goes farther")
        XCTAssertNil(session.rangeEstimate(for: 1), "Eco isn't on this board")
        let packet = session.watchPacket(at: .now)
        XCTAssertEqual(packet.reading(.range, at: .now).value, session.prefs.number(expert.miles))
    }

    @MainActor
    func testParkedWatchReadingsOutlastOneSlowRefresh() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        let now = Date.now
        // Parked, battery and odometer are read about every 30 s. The Watch must not blank
        // between two reads, but readings past the iPhone's own limits (35 s and 40 s) must expire.
        for (age, shown) in [(30.0, true), (41.0, false)] {
            var board = Snapshot.demo
            board.ingest(.battery, [82], at: now.addingTimeInterval(-age))
            board.ingest(.odometer, [0x00, 0x40, 0x9c, 0], at: now.addingTimeInterval(-age))
            session.simulateConnection(board: board, id: UUID())
            let packet = session.watchPacket(at: now)
            for metric in [WatchMetric.battery, .odometer] {
                XCTAssertEqual(packet.reading(metric, at: now) != .missing, shown, "\(metric) at \(age) s")
            }
            session.disconnect()
        }
    }
}
#endif

extension PairingTests {
    func testLateSpeedReplyCannotBecomeFreshWhenRideClockResumes() {
        var read = SpeedRead()
        let now = Date.now
        XCTAssertFalse(read.accept(at: now))
        read.begin(at: now)
        XCTAssertTrue(read.accept(at: now.addingTimeInterval(0.25)))
        XCTAssertFalse(read.accept(at: now.addingTimeInterval(0.5)))
        for offset: TimeInterval in [-1, 3, 14, 60] {
            read.begin(at: now)
            XCTAssertFalse(read.accept(at: now.addingTimeInterval(offset)))
        }
    }

    func testSpeedPollStartsAtRequestTimeAndDoesNotOverlap() {
        var read = SpeedRead()
        let now = Date.now
        XCTAssertTrue(read.pollDue(at: now, period: 2))
        read.begin(at: now)
        XCTAssertFalse(read.pollDue(at: now.addingTimeInterval(2), period: 2))
        XCTAssertTrue(read.accept(at: now.addingTimeInterval(0.08)))
        XCTAssertFalse(read.pollDue(at: now.addingTimeInterval(1), period: 2))
        XCTAssertTrue(read.pollDue(at: now.addingTimeInterval(2), period: 2))
        let next = now.addingTimeInterval(2)
        read.begin(at: next)
        XCTAssertTrue(read.accept(at: next.addingTimeInterval(0.25)))
        XCTAssertTrue(read.pollDue(at: next.addingTimeInterval(1), period: 1))
        XCTAssertFalse(read.pollDue(at: next.addingTimeInterval(1), period: 2))
        read.begin(at: next)
        XCTAssertFalse(read.accept(at: next.addingTimeInterval(3)))
        XCTAssertTrue(read.pollDue(at: next.addingTimeInterval(3), period: 2))
    }
}

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testWatchBurstsKeepOneDeadlineAndRefreshUsesLatestPacket() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        session.simulateConnection(board: .demo, id: UUID())
        let now = Date.now
        let first = session.watchPacket(at: now)
        let second = session.watchPacket(at: now.addingTimeInterval(0.1))
        let newest = session.watchPacket(at: now.addingTimeInterval(0.4))
        let start = ContinuousClock.now
        var live = WatchLiveDelivery()
        func next(_ packet: WatchPacket, _ ms: Int, reachable: Bool = true,
                  refresh: Bool = false, lowPower: Bool = false) -> WatchLiveDelivery.Action {
            live.next(packet, at: start + .milliseconds(ms), reachable: reachable,
                      requested: refresh, lowPower: lowPower)
        }
        XCTAssertEqual(next(first, 0), .send)
        let target = start + .milliseconds(900)
        XCTAssertEqual(next(second, 100), .schedule(target))
        XCTAssertEqual(next(newest, 400), .schedule(target))
        XCTAssertEqual(next(newest, 900), .send)
        XCTAssertEqual(next(newest, 910), .idle)
        XCTAssertEqual(next(newest, 920, refresh: true), .schedule(start + .milliseconds(1800)))
        XCTAssertEqual(next(newest, 1800), .send)
        let later = session.watchPacket(at: now.addingTimeInterval(2))
        XCTAssertEqual(next(later, 2800, lowPower: true), .schedule(start + .milliseconds(3800)))
        XCTAssertEqual(next(later, 2900, reachable: false), .idle)
        XCTAssertEqual(next(later, 3000), .send)
        session.disconnect()
        let offline = session.watchPacket(at: now.addingTimeInterval(3.1))
        XCTAssertEqual(next(offline, 3100), .send)
        XCTAssertEqual(next(offline, 3900), .idle)
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testLeavingWhileLookingKeepsTheBoardAndNothingPending() throws {
        let key = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let session = BoardSession(defaults: store)
        session.simulateLooking()
        let id = session.savedID
        XCTAssertEqual(session.status, .looking(session.boardName))
        XCTAssertEqual(session.controlLock(for: .lights, at: .now), .offline)
        session.enteredBackground()
        XCTAssertEqual(session.state, .offline)
        XCTAssertFalse(session.needsClock)
        XCTAssertEqual(session.savedID, id)
        XCTAssertTrue(session.autoConnect)
        XCTAssertEqual(session.hold, .none)
        XCTAssertTrue(session.writable.isEmpty)
        session.disconnect(forget: true)
        session.becameActive()
        XCTAssertEqual(session.state, .offline)
        XCTAssertNil(session.savedID)
        XCTAssertEqual(session.status, .newRider)
    }

    func testOnlyRemovedPairingPromptsForNewPairing() {
        let removed = NSError(domain: CBErrorDomain, code: CBError.Code.peerRemovedPairingInformation.rawValue)
        let auth = NSError(domain: CBATTErrorDomain, code: CBATTError.Code.insufficientAuthentication.rawValue)
        let timedOut = NSError(domain: CBErrorDomain, code: CBError.Code.connectionTimeout.rawValue)
        XCTAssertEqual(PairingIssue(removed), .removed)
        XCTAssertEqual(PairingIssue(auth), .protectedRead)
        let encryption = NSError(domain: CBErrorDomain, code: CBError.Code.encryptionTimedOut.rawValue)
        XCTAssertEqual(PairingIssue(encryption), .encryption)
        XCTAssertNil(PairingIssue(timedOut))
        XCTAssertNil(PairingIssue(CocoaError(.fileReadUnknown)))
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension PairingTests {
    @MainActor
    func testControlsWaitForFirmwareAndSayWhatIsMissing() throws {
        let key = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let session = BoardSession(defaults: store)
        var partial = Snapshot.demo
        partial.ingest(.firmware, [])
        let start = Date.now
        var time = start
        session.clock = { time }
        let id = UUID()
        session.prefs.controllerRecords[id.uuidString] = ControllerRecord(.demo)
        XCTAssertTrue(partial.canShowDashboard)
        session.simulateConnection(board: partial, id: id)
        XCTAssertEqual(session.trust, .inspection)
        XCTAssertFalse(session.recordMatches)
        XCTAssertFalse(session.boardChanged)
        XCTAssertEqual(session.controlLock(for: .lights, at: time), .checking)
        session.tick()
        for (offset, missing): (TimeInterval, Field?) in [(19, nil), (21, nil), (28, .firmware)] {
            time = start.addingTimeInterval(offset)
            session.tick()
            XCTAssertEqual(session.missingReading, missing)
        }
        XCTAssertEqual(session.state, .live)
        XCTAssertEqual(session.status, .missing)
        XCTAssertEqual(session.controlLock(for: .lights, at: time), .missing)
        XCTAssertTrue(session.writable.isEmpty)
        session.disconnect()
    }
}
#endif
