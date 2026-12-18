import XCTest
@testable import Coast

final class CoastTests: XCTestCase {
    func testOriginalMiniConversions() throws {
        var board = Snapshot()
        board.ingest(.model, [6])
        board.ingest(.odometer, [0x10, 0x27, 0, 0])
        board.ingest(.speed, [0x40, 0xf2])
        XCTAssertEqual(try XCTUnwrap(board.stockMiles), 0.36128, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(board.stockMPH), -10, accuracy: 0.00001)
        board.ingest(.model, [4])
        XCTAssertEqual(try XCTUnwrap(board.stockMiles), 0.38386, accuracy: 0.000001)
        board.ingest(.model, [7])
        XCTAssertNil(board.stockMiles)
    }

    func testFreshInstallUsesStockMiniXGearing() {
        let setup = Preferences().setup
        XCTAssertEqual(setup, Setup(model: .miniX))
        XCTAssertTrue(setup.stock)
        XCTAssertEqual(setup.title, "Stock · 80 mm · 56T")
        XCTAssertEqual(Preferences().boardName, "Boosted board")
    }

    func testProfiles() {
        XCTAssertEqual(Setup(parts: Parts(mm: 105, teeth: 56)).factor, 1.3125)
        XCTAssertEqual(Setup(parts: Parts(mm: 105, teeth: 63)).factor, 1.166666667, accuracy: 0.000001)
        XCTAssertEqual(Setup().factor, 1)
        XCTAssertEqual(Setup(parts: Parts(mm: 80, teeth: 56)).factor, 1)
        XCTAssertEqual(Setup(parts: Parts(mm: 85, teeth: 56)).factor, 1.0625)
    }

    func testBadPacketsInvalidateOldValues() {
        var board = Snapshot.demo
        board.ingest(.battery, [101])
        board.ingest(.speed, [0])
        board.ingest(.odometer, [1, 2, 3])
        XCTAssertNil(board.byte(.battery))
        XCTAssertNil(board.stockMPH)
        XCTAssertNil(board.stockMiles)
        XCTAssertFalse(board.stopped(at: Date()))
    }

    func testControlsAreBoundedAndRequireFreshStationaryTelemetry() {
        var board = Snapshot.demo
        let now = Date()
        board.ingest(.speed, [0, 0], at: now)
        XCTAssertFalse(board.stopped(at: now))
        XCTAssertFalse(board.stopped(at: now.addingTimeInterval(2)))
        board.ingest(.speed, [0, 0], at: now.addingTimeInterval(2))
        XCTAssertTrue(board.stopped(at: now.addingTimeInterval(2)))
        XCTAssertFalse(board.stopped(at: now.addingTimeInterval(7)))
        XCTAssertFalse(board.permits(.mode, [2]))
        XCTAssertFalse(board.permits(.mode, [3]))
        XCTAssertFalse(board.permits(.battery, [1]))
        XCTAssertFalse(board.permits(.lights, [2]))
        XCTAssertFalse(board.permits(.brightness, [255]))
        XCTAssertTrue(board.permits(.brightness, [100]))
        board.ingest(.lights, [6])
        XCTAssertFalse(board.permits(.lights, [1]))
        XCTAssertFalse(board.permits(.brightness, [42]))
        board.ingest(.speed, [255, 255])
        XCTAssertFalse(board.stopped(at: now))
    }
}

extension CoastTests {
    func testNoControllerOrPackWrite() {
        let board = Snapshot.demo
        for field in Field.allCases where !field.beams {
            for value in UInt8.min...UInt8.max { XCTAssertFalse(board.permits(field, [value])) }
        }
        XCTAssertFalse(board.permits(.lights, [0, 1]))
        XCTAssertTrue(board.permits(.lights, [0]))
        XCTAssertFalse(board.permits(.pattern, [3]))
    }

    func testCalibrationAndTripHistory() throws {
        let setup = Setup(parts: Parts(mm: 105, teeth: 56))
        var board = Snapshot.demo
        let start = Date()
        var ride = try XCTUnwrap(Ride(board: board, source: "A", setup: setup, at: start))
        let ticks = ride.startTicks + 100000
        board.ingest(.odometer, withUnsafeBytes(of: ticks.littleEndian) { Array($0) })
        board.ingest(.battery, [32])
        ride.observe(board, at: start.addingTimeInterval(1800))
        XCTAssertTrue(ride.eligible)
        XCTAssertEqual(ride.miles, 4.7418, accuracy: 0.00001)
        let tuned = try XCTUnwrap(setup.calibrated(referenceMiles: 4.5, measuredMiles: ride.miles))
        XCTAssertEqual(tuned.factor * 3.6128, 4.5, accuracy: 0.00001)
        XCTAssertNil(setup.calibrated(referenceMiles: 0.2, measuredMiles: 0.2))
        func trend(_ wheel: Setup, _ source: String, _ mode: Int) -> [Ride] {
            Ride.rangeTrend([ride], source: source, setup: wheel, mode: mode)
        }
        XCTAssertEqual(trend(setup, "A", 2).map(\.id), [ride.id])
        // Release 20 M3: a calibration on the same parts keeps the ride, measured at the new calibration.
        XCTAssertEqual(trend(tuned, "A", 2).map(\.id), [ride.id])
        XCTAssertEqual(trend(tuned, "A", 2).first?.miles ?? 0, ride.miles * tuned.calibration, accuracy: 0.00001)
        var pulley = setup
        pulley.parts?.teeth = 68
        XCTAssertTrue(trend(pulley, "A", 2).isEmpty, "Other parts still start over")
        XCTAssertTrue(trend(setup, "B", 2).isEmpty)
        XCTAssertTrue(trend(setup, "A", 1).isEmpty)
        ride.interrupted = true
        XCTAssertTrue(trend(setup, "A", 2).isEmpty)
    }

    func testChargingResetAndShortTripsExcluded() throws {
        var board = Snapshot.demo
        let setup = Setup(parts: Parts(mm: 105, teeth: 56))
        var ride = try XCTUnwrap(Ride(board: board, source: "A", setup: setup, at: .now))
        XCTAssertFalse(ride.eligible)
        board.ingest(.odometer, [0,0,0,0])
        ride.observe(board, at: .now)
        XCTAssertFalse(ride.clean)
        XCTAssertEqual(ride.miles, 0)
        for bytes: [UInt8] in [[1], [2], []] {
            board.ingest(.charging, bytes)
            XCTAssertNil(Ride(board: board, source: "A", setup: setup, at: .now))
        }
    }
}

extension CoastTests {
    func testCustomAndStockRemainIndependent() throws {
        var p = Preferences(parts: Parts(mm: 105, teeth: 68))
        XCTAssertEqual(p.setup.factor, 1.08088235294, accuracy: 1e-8)
        p.setup.calibration = 0.97
        p.parts = Parts(mm: 85, teeth: 68)
        XCTAssertEqual(p.setup.factor, 0.875, accuracy: 1e-8)
        p.parts = nil
        XCTAssertEqual(p.setup.factor, 1)
        p.parts = Parts(mm: 105, teeth: 56)
        XCTAssertEqual(p.setup.factor, 1.3125)
        p.parts = Parts(mm: 105, teeth: 68)
        XCTAssertEqual(p.setup.calibration, 0.97)
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(restored.setup, p.setup)
    }
}

extension CoastTests {
    @MainActor
    func testDemoCannotPersistSettingsOrAlterRealHistory() throws {
        let suite = "CoastTests.\(UUID())"
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: storage)
        session.prefs.parts = Parts(mm: 85, teeth: 68)
        session.preview()
        session.change(.lights, to: 0, on: session.linkID)
        XCTAssertEqual(session.board.byte(.lights), 0)
        session.change(.mode, to: 1, on: session.linkID)
        XCTAssertEqual(session.board.byte(.mode), 2)
        session.beginRide()
        session.tick()
        session.endRide()
        XCTAssertEqual(session.prefs.rides.count, 4)
        session.disconnect()
        XCTAssertEqual(session.prefs.parts, Parts(mm: 85, teeth: 68))
        XCTAssertTrue(session.prefs.rides.isEmpty)
        let restored = BoardSession(defaults: storage)
        XCTAssertEqual(restored.prefs.parts, Parts(mm: 85, teeth: 68))
        XCTAssertTrue(restored.prefs.rides.isEmpty)
    }
}

extension CoastTests {
    func testUnrecognizedFirmwareAndStaleStatesCannotAuthorizeLights() {
        var s = Snapshot.demo
        let now = Date()
        s.ingest(.speed, [0,0], at: now)
        s.ingest(.speed, [0,0], at: now.addingTimeInterval(2))
        XCTAssertTrue(s.canUseBeams(at: now.addingTimeInterval(2)))
        s.ingest(.speed, [0,0], at: now.addingTimeInterval(17))
        s.ingest(.speed, [0,0], at: now.addingTimeInterval(19))
        XCTAssertFalse(s.canUseBeams(at: now.addingTimeInterval(19)))
        for v in ["2.6.0", "2.7.2-custom", "", "2.7", "9.9.9"] {
            s.ingest(.firmware, Array(v.utf8))
            XCTAssertFalse(s.permits(.lights, [1]))
        }
    }
}

extension CoastTests {
    func testControllerRecordIgnoresSelectedModeButDetectsLostModes() throws {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        let baseline = try XCTUnwrap(ControllerRecord(board))
        board.ingest(.mode, [4])
        XCTAssertEqual(baseline, ControllerRecord(board))
        board.ingest(.modeCount, [2])
        let next = try XCTUnwrap(ControllerRecord(board))
        XCTAssertEqual(next.differences(from: baseline), ["mode count"])
        board.ingest(.firmware, [])
        XCTAssertNil(ControllerRecord(board))
    }
}

extension CoastTests {
    func testNoLiveValuesSurviveAStalledStream() {
        var board = Snapshot.demo
        let now = Date()
        board.expireTelemetry(at: now.addingTimeInterval(13))
        XCTAssertNil(board.stockMPH)
        XCTAssertNil(board.ticks)
        XCTAssertNil(board.byte(.lights))
        XCTAssertNotNil(board.byte(.battery))
        board.expireTelemetry(at: now.addingTimeInterval(36))
        XCTAssertNil(board.byte(.battery))
        XCTAssertNil(board.byte(.charging))
        XCTAssertNil(board.modeName)
        XCTAssertEqual(board.model, .miniX)
        XCTAssertFalse(board.canUseBeams(at: now.addingTimeInterval(36)))
        board.ingest(.battery, [48], at: now.addingTimeInterval(37))
        XCTAssertEqual(board.display(.battery), "48%")
    }

    func testEfficiencyChartUsesOnlyMatchingTripsInTimeOrder() throws {
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        let now = Date()
        var rides: [Ride] = []
        for day in 0..<14 {
            let start = now.addingTimeInterval(Double(-day * 86400))
            var ride = try XCTUnwrap(Ride(board: .demo, source: "A", setup: setup, at: start))
            ride.end = start.addingTimeInterval(900)
            ride.ticks += UInt32(40000 + day * 1000)
            ride.remaining -= 20
            ride.interrupted = day == 1
            rides.append(ride)
        }
        let trend = Ride.rangeTrend(rides, source: "A", setup: setup, mode: 2)
        XCTAssertEqual(trend.count, 12)
        XCTAssertEqual(trend.first?.id, rides[12].id)
        XCTAssertEqual(trend.last?.id, rides[0].id)
        XCTAssertFalse(trend.contains { $0.id == rides[1].id })
        XCTAssertEqual(rides[0].milesPerTenPercent, rides[0].miles / 2, accuracy: 0.00001)
    }
}

extension CoastTests {
    func testReducedOrInconsistentModesBlockAccessoryChanges() {
        var board = Snapshot.demo
        let now = Date()
        board.ingest(.speed, [0, 0], at: now)
        let stopped = now.addingTimeInterval(2)
        board.ingest(.speed, [0, 0], at: stopped)
        XCTAssertTrue(board.canUseBeams(at: stopped))
        board.ingest(.modeCount, [2], at: stopped)
        board.ingest(.mode, [1], at: stopped)
        XCTAssertFalse(board.canUseBeams(at: stopped))
        board.ingest(.modeCount, [3], at: stopped)
        board.ingest(.mode, [4], at: stopped)
        XCTAssertFalse(board.canUseBeams(at: stopped))
        board.ingest(.modeCount, [5], at: stopped)
        XCTAssertTrue(board.canUseBeams(at: stopped))
        board.ingest(.mode, [], at: stopped)
        XCTAssertFalse(board.canUseBeams(at: stopped))
    }
}
