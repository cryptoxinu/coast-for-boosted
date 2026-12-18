import CoreBluetooth
import UserNotifications
import XCTest
@testable import Coast

final class FeatureAuditTests: XCTestCase {
    func testBrightnessIsPercentageAndUnknownReadingsAreLocked() {
        var board = Snapshot.demo
        board.ingest(.brightness, [80])
        XCTAssertEqual(board.display(.brightness), "80%")
        for n in UInt8.min...UInt8.max {
            XCTAssertEqual(board.permits(.brightness, [n]), n <= 100 && n % 5 == 0, "Byte \(n)")
        }
        board.ingest(.brightness, [197])
        XCTAssertTrue(board.permits(.brightness, [60]), "A full-byte reading is a valid starting point")
        XCTAssertFalse(board.permits(.brightness, [197]))
        XCTAssertFalse(board.display(.brightness).contains("%"))
    }
}

extension FeatureAuditTests {
    func testStoredMileageBeforeFirstRideAndTripRestart() throws {
        var board = Snapshot.demo
        board.ingest(.odometer, [0x10, 0x27, 0, 0])
        var first = try XCTUnwrap(Mileage(board, previous: nil))
        XCTAssertEqual(first.total, 0.36128, accuracy: 0.000001)
        XCTAssertNil(first.trip)
        first.restartTrip(setup: Setup())
        var prefs = Preferences()
        prefs.mileage = ["Mini": first]
        prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        board.ingest(.odometer, [0x20, 0x4e, 0, 0])
        var next = try XCTUnwrap(Mileage(board, previous: prefs.mileage?["Mini"]))
        XCTAssertEqual(try XCTUnwrap(next.trip), 0.36128, accuracy: 0.000001)
        next.restartTrip(setup: Setup())
        XCTAssertEqual(next.trip, 0)
        XCTAssertEqual(next.total, 0.72256, accuracy: 0.000001)
        XCTAssertTrue(prefs.rides.isEmpty)
        board.ingest(.model, [4])
        let changed = try XCTUnwrap(Mileage(board, previous: next))
        XCTAssertTrue(changed.discontinuity)
        XCTAssertNil(changed.trip)
        XCTAssertEqual(changed.total, 0.76772, accuracy: 0.000001)
    }

    func testOdometerZeroMalformedRollbackAndMaximum() throws {
        var board = Snapshot.demo
        board.ingest(.odometer, [255, 255, 255, 255])
        var first = try XCTUnwrap(Mileage(board, previous: nil))
        XCTAssertEqual(first.ticks, .max)
        first.restartTrip(setup: Setup())
        board.ingest(.odometer, [0, 0, 0])
        XCTAssertNil(Mileage(board, previous: first))
        board.ingest(.odometer, [0, 0, 0, 0])
        let zero = try XCTUnwrap(Mileage(board, previous: first))
        XCTAssertEqual(zero.total, 0)
        XCTAssertTrue(zero.discontinuity)
        XCTAssertNil(zero.trip)
    }

    func testOnlyRepeatedRefusalsCountAsLostPairing() {
        func error(_ domain: String, _ code: Int) -> NSError { NSError(domain: domain, code: code) }
        let removed = error(CBErrorDomain, CBError.Code.peerRemovedPairingInformation.rawValue)
        let refused = error(CBATTErrorDomain, CBATTError.Code.insufficientEncryption.rawValue)
        let encryption = error(CBErrorDomain, CBError.Code.encryptionTimedOut.rawValue)
        let range = error(CBErrorDomain, CBError.Code.connectionTimeout.rawValue)
        var evidence = PairingEvidence()
        XCTAssertTrue(evidence.observe(removed))
        evidence.reset()
        XCTAssertEqual((1...2).map { _ in evidence.observe(refused) }, [false, true])
        evidence.reset()
        XCTAssertEqual((1...3).map { _ in evidence.observe(encryption) }, [false, false, true])
        evidence.reset()
        XCTAssertEqual((1...2).map { _ in evidence.observeMissingService() }, [false, true])
        evidence.reset()
        for other in [range, CocoaError(.fileReadUnknown) as NSError, nil] {
            for _ in 1...10 { XCTAssertFalse(evidence.observe(other)) }
        }
    }

    func testBaselineWaitsForOfferedMotorReadings() {
        var board = Snapshot.demo
        let flags = FieldAccess(readable: true, updates: false, acknowledgedWrite: false)
        var access: [Field: FieldAccess] = [.motorID: flags, .motorFirmware: flags]
        XCTAssertFalse(board.identityReady(access: access))
        board.ingest(.motorID, [1, 2, 3, 4])
        board.ingest(.motorFirmware, [2, 7])
        XCTAssertFalse(board.identityReady(access: access))
        board.ingest(.motorFirmware, [2, 7, 2])
        XCTAssertTrue(board.identityReady(access: access))
        access[.motorID]?.readFailed = true
        XCTAssertFalse(board.identityReady(access: access))
    }

    func testRangeRequiresRealPackIdentifier() {
        var board = Snapshot.demo
        for bytes: [UInt8] in [[], [0, 0, 0, 0], [255, 255, 255, 255], [2, 4]] {
            board.ingest(.packID, bytes)
            XCTAssertEqual(board.trainingPackID, "—")
        }
        board.ingest(.packID, [2, 3, 4, 5])
        XCTAssertEqual(board.trainingPackID, "02030405")
    }

    func testLightReadsAreBoundedAndOdometerCallbacksUnambiguous() {
        var policy = PollPolicy(recording: false, background: false, lowPower: false, inspecting: false)
        XCTAssertEqual(policy.interval(.odometer), 30)
        for field in [Field.pattern, .startup, .brightness] {
            // Read once when the Beams sheet opens, never on a timer.
            for open in [false, true] {
                policy.controlScreen = open
                XCTAssertNil(policy.interval(field))
            }
            for recording in [true, false] {
                XCTAssertFalse(SubscriptionPlan(trust: .verified, recording: recording).wants(field, readable: true))
            }
        }
    }

    private func parked() -> Snapshot {
        var board = Snapshot.demo
        board.ingest(.speed, [0, 0], at: Date.now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0])
        return board
    }

    func testAllBeamsCommandsRequireFreshReadsAckAndReadback() throws {
        for (field, target): (Field, UInt8) in [(.lights, 0), (.startup, 1), (.pattern, 0), (.brightness, 55)] {
            var board = parked()
            var change = try XCTUnwrap(BeamsTransaction(field, target: target, board: board,
                                                         baseline: ControllerRecord(board), at: .now))
            XCTAssertFalse(change.markSent())
            let checks: [Field] = field == .lights ? [.lights, .charging, .speed] : [.lights, field, .charging, .speed]
            for check in checks {
                XCTAssertEqual(change.action, .read(check))
                board.ingest(check, try XCTUnwrap(board.values[check]))
                change.receive(check, board: board, at: .now)
            }
            XCTAssertEqual(change.action, .write(field, target))
            XCTAssertTrue(change.markSent())
            XCTAssertFalse(change.markSent())
            change.acknowledge()
            XCTAssertEqual(change.action, .read(field))
            var mismatch = change
            mismatch.receive(field, board: board, at: .now)
            XCTAssertEqual(mismatch.action, .stop)
            board.ingest(field, [target])
            change.receive(field, board: board, at: .now)
            XCTAssertEqual(change.action, .confirmed)
        }
    }

    func testLightPreflightStopsOnUnexpectedChange() throws {
        for (field, bytes): (Field, [UInt8]) in [(.lights, [0]), (.brightness, [30]), (.charging, [1]),
                                                  (.speed, [1, 0]), (.modeCount, [4]), (.firmware, [])] {
            var board = parked()
            var change = try XCTUnwrap(BeamsTransaction(.brightness, target: 55, board: board,
                                                         baseline: ControllerRecord(board), at: .now))
            change.receive(.speed, board: board, at: .now)
            XCTAssertEqual(change.action, .read(.lights))
            board.ingest(field, bytes)
            change.receive(.lights, board: board, at: .now)
            XCTAssertEqual(change.action, .stop)
            XCTAssertFalse(change.markSent())
        }
    }
}

extension FeatureAuditTests {
    func testMileageCursorChecksEverySampleAndRejectsJump() throws {
        var board = Snapshot.demo
        var cursor = MileageCursor()
        let now = Date.now
        func sample(_ ticks: UInt32, seconds: Double) throws -> Mileage {
            board.ingest(.odometer, withUnsafeBytes(of: ticks.littleEndian) { Array($0) }, at: now.addingTimeInterval(seconds))
            return try XCTUnwrap(Mileage(board, previous: cursor.latest))
        }
        var first = try sample(1000, seconds: 0)
        first.restartTrip(setup: Setup())
        XCTAssertTrue(cursor.accept(first))
        XCTAssertTrue(cursor.accept(try sample(1200, seconds: 3)))
        XCTAssertFalse(cursor.accept(try sample(1500000, seconds: 4)))
        XCTAssertEqual(cursor.latest?.ticks, 1200)
        XCTAssertFalse(cursor.accept(try sample(1100, seconds: 6)))
        XCTAssertEqual(cursor.latest?.ticks, 1200)
        XCTAssertTrue(cursor.accept(try sample(1110, seconds: 8)))
        XCTAssertEqual(cursor.latest?.discontinuity, true)
        XCTAssertNil(cursor.latest?.trip)
    }

    func testBadFinalSampleCannotCompleteOrCalibrate() throws {
        var board = Snapshot.demo
        let now = Date.now
        var ride = try XCTUnwrap(Ride(board: board, source: "demo", setup: Preferences().setup, at: now))
        ride.ticks += 32000
        board.ingest(.odometer, [255, 255, 255, 255])
        ride.finish(board, at: now.addingTimeInterval(600), interrupted: false)
        XCTAssertTrue(ride.interrupted)
        XCTAssertFalse(ride.eligible)
        XCTAssertFalse(ride.canCalibrate)
    }

    /// The home screen's range learns from a ride saved the way the session saves one.
    @MainActor
    func testARecordedRideCalibratesTheHomeScreenRange() throws {
        let name = "CoastTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let session = BoardSession(defaults: store)
        session.preview()
        let before = try XCTUnwrap(session.rangeEstimate(for: 4))
        // Range model v2: `rides` counts the whole model; the per-mode count is on the rate.
        XCTAssertEqual(session.rangeModel.rates[4].samples, 0)
        var board = session.board
        board.ingest(.mode, [4])
        var ride = try XCTUnwrap(Ride(board: board, source: session.source, setup: session.prefs.setup, at: .now.addingTimeInterval(-1800)))
        let miles = 0.4 * before.full * 0.6
        ride.ticks += UInt32(ride.setup.ticks(miles: miles).rounded())
        ride.remaining = ride.initial - 40
        ride.end = ride.start.addingTimeInterval(miles / 14 * 3600)
        XCTAssertTrue(ride.eligible)
        session.prefs.rides.append(ride)
        let after = try XCTUnwrap(session.rangeEstimate(for: 4))
        XCTAssertEqual(session.rangeModel.rates[4].samples, 1)
        XCTAssertEqual(after.rides, before.rides + 1)
        XCTAssertLessThan(after.full, before.full, "A ride that used more battery than expected lowers the estimate")
        XCTAssertEqual(after.ratedLeft, before.ratedLeft)
    }

    @MainActor
    func testDemoMileageAndRangeStayLocalAndModeSpecific() throws {
        let name = "CoastTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let session = BoardSession(defaults: store)
        session.preview()
        let expert = try XCTUnwrap(session.rangeEstimate(for: 2))
        XCTAssertEqual(expert.rides, 3)
        // Hyper has no rides yet, so it's scaled from Expert and promises less.
        let hyper = try XCTUnwrap(session.rangeEstimate(for: 4))
        XCTAssertEqual(session.rangeModel.rates[4].origin, .scaled(from: 2))
        XCTAssertLessThan(hyper.miles, expert.miles)
        session.requestBoundary(.restartTrip)
        let original = session.currentMileage?.total
        session.prefs.parts = Parts(mm: 90, teeth: 56)
        XCTAssertEqual(session.currentMileage?.total, original)
        // v2: rides on other wheels inform these through the shared terms, but never count as these wheels' rides.
        XCTAssertEqual(session.rangeModel.rates[2].origin, .otherSetups)
        session.requestBoundary(.start)
        session.tick()
        session.requestBoundary(.finish)
        XCTAssertGreaterThan(try XCTUnwrap(session.currentMileage?.trip), 0)
        session.disconnect()
        XCTAssertNil(session.lastMileage)
        XCTAssertNil(store.data(forKey: "garage"))
    }
}

extension FeatureAuditTests {
    func testReserveAlertFallsBackWhenPermissionIsRevokedOrNoDisplayIsAllowed() {
        for status: UNAuthorizationStatus in [.denied, .notDetermined] {
            XCTAssertThrowsError(try RideReserveAlert.request(12, authorization: status, visible: true, sound: .enabled))
        }
        XCTAssertThrowsError(try RideReserveAlert.request(12, authorization: .authorized, visible: false, sound: .enabled))
    }

    func testReserveAlertRespectsCurrentSoundSetting() throws {
        let quiet = try RideReserveAlert.request(12, authorization: .authorized, visible: true, sound: .disabled)
        XCTAssertNil(quiet.content.sound)
        XCTAssertTrue(quiet.content.body.contains("12%"))
        let audible = try RideReserveAlert.request(10, authorization: .authorized, visible: true, sound: .enabled)
        XCTAssertNotNil(audible.content.sound)
        XCTAssertNil(audible.trigger)
    }

    func testReserveAlertOnlyOncePerRideAtOrBelowThreshold() {
        var alert = RideReserveAlert()
        XCTAssertNil(alert.observe(charge: nil, reserve: 15))
        XCTAssertNil(alert.observe(charge: 16, reserve: 15))
        XCTAssertNil(alert.observe(charge: -1, reserve: 15))
        XCTAssertEqual(alert.observe(charge: 15, reserve: 15), 15)
        XCTAssertNil(alert.observe(charge: 16, reserve: 15))
        XCTAssertNil(alert.observe(charge: 12, reserve: 15))
    }

    func testJSONContainsSetupAndDistanceWithoutIdentifiers() throws {
        var ride = try XCTUnwrap(Ride(board: .demo, source: "private-board/private-pack", setup: Setup(parts: Parts(mm: 105, teeth: 68)), at: .now))
        ride.ticks += 32000
        let text = try RideExport.json([ride])
        XCTAssertFalse(text.contains("private"))
        XCTAssertFalse(text.contains(ride.id.uuidString))
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        let row = try XCTUnwrap(array.first)
        XCTAssertEqual(row["wheelMM"] as? Int, 105)
        XCTAssertEqual(row["pulleyTeeth"] as? Int, 68)
        XCTAssertEqual(row["modeSlot"] as? Int, 3)
        XCTAssertEqual(row["miles"] as? Double, ride.miles)
    }

    /// Release 20 rides L4: a ride that switched to Hyper for a hill exports both modes with their miles and battery,
    /// and its start temperature, in JSON and CSV.
    func testExportsKeepModeSegmentsAndTemperature() throws {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        let start = Date.now.addingTimeInterval(-1800)
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: Preferences().setup, at: start))
        let perMile = UInt32(ride.setup.ticks(miles: 1).rounded())
        board.ingest(.odometer, withUnsafeBytes(of: (ride.startTicks + 2 * perMile).littleEndian) { Array($0) })
        board.ingest(.battery, [70])
        board.ingest(.mode, [4])
        ride.observe(board, at: start.addingTimeInterval(600))
        board.ingest(.odometer, withUnsafeBytes(of: (ride.startTicks + 3 * perMile).littleEndian) { Array($0) })
        board.ingest(.battery, [60])
        ride.observe(board, at: start.addingTimeInterval(900))
        ride.celsius = 3.5
        let row = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(try RideExport.json([ride]).utf8)) as? [[String: Any]])?.first)
        XCTAssertEqual(row["celsius"] as? Double, 3.5)
        let segments = try XCTUnwrap(row["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.map { $0["modeSlot"] as? Int }, [3, 5])
        XCTAssertEqual(segments[0]["miles"] as? Double ?? 0, 2, accuracy: 0.01)
        XCTAssertEqual(segments[1]["miles"] as? Double ?? 0, 1, accuracy: 0.01)
        XCTAssertEqual(segments.map { $0["batteryStart"] as? Int }, [82, 70])
        XCTAssertEqual(segments.map { $0["batteryEnd"] as? Int }, [70, 60])
        let csv = RideDataFile.csv([ride]).split(separator: "\n")
        XCTAssertTrue(csv[0].contains(",modes,celsius,interrupted"))
        XCTAssertTrue(csv[1].hasSuffix(",3;5,3.5,false"), String(csv[1]))
    }
}

extension FeatureAuditTests {
    func testOneZeroPacketDoesNotEraseTripOrPoisonFutureReadings() throws {
        var board = Snapshot.demo
        var prior = try XCTUnwrap(Mileage(board, previous: nil))
        prior.restartTrip(setup: Setup())
        var cursor = MileageCursor()
        board.ingest(.odometer, [0, 0, 0, 0])
        let falseReset = try XCTUnwrap(Mileage(board, previous: prior))
        XCTAssertFalse(cursor.accept(falseReset, saved: prior))
        XCTAssertFalse(cursor.accept(falseReset, saved: prior))
        let ticks = prior.ticks + 100
        board.ingest(.odometer, withUnsafeBytes(of: ticks.littleEndian) { Array($0) })
        let recovered = try XCTUnwrap(Mileage(board, previous: cursor.latest ?? prior))
        XCTAssertTrue(cursor.accept(recovered, saved: prior))
        XCTAssertEqual(cursor.latest?.origin, prior.ticks)
        XCTAssertEqual(try XCTUnwrap(cursor.latest?.trip), 0.0036128, accuracy: 0.0000001)
    }
}
