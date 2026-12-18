import XCTest
@testable import Coast

final class BoardModelTests: XCTestCase {
    func testEveryCodeMapsToOneModel() {
        let expected: [Int: (BoardModel, String, BoardShape, Int)] = [
            1: (.dual, "Boosted Dual", .longV2, 3), 2: (.dualPlus, "Boosted Dual+", .longV2, 4),
            3: (.plus, "Boosted Plus", .longV3, 4), 4: (.stealth, "Boosted Stealth", .longV3, 5),
            5: (.miniS, "Boosted Mini S", .mini, 3), 6: (.miniX, "Boosted Mini X", .mini, 3)
        ]
        for (code, (model, name, shape, modes)) in expected {
            var board = Snapshot()
            board.ingest(.model, [UInt8(code)])
            XCTAssertEqual(board.model, model)
            XCTAssertEqual(board.display(.model), "\(name) (\(code))")
            XCTAssertEqual(model.name, name)
            XCTAssertEqual(model.shape, shape)
            XCTAssertEqual(model.modeNames, Array(Snapshot.modes.prefix(modes)))
            XCTAssertEqual(model.generation, code <= 2 ? 2 : 3)
        }
        XCTAssertEqual(BoardModel.allCases.count, 6)
        XCTAssertFalse(BoardModel.plus.modeNames.contains("Hyper"))
        XCTAssertFalse(BoardModel.miniX.modeNames.contains("Pro"))
    }

    func testRevFirstGenerationAndUnknownCodesStayExcluded() {
        for code: UInt8 in [0, 7, 8, 255] {
            var board = Snapshot.demo
            board.ingest(.model, [code])
            XCTAssertNil(board.model)
            XCTAssertNil(BoardModel(rawValue: Int(code)))
            XCTAssertEqual(board.display(.model), "Unknown (\(code))", "Diagnostics keep the raw code")
            XCTAssertFalse(board.canShowDashboard)
            XCTAssertNil(board.stockMiles)
            XCTAssertNil(board.stockMPH)
            XCTAssertNil(ControllerRecord(board))
            XCTAssertNil(Ride(board: board, source: "A", setup: Setup(), at: .now))
            XCTAssertFalse(board.permits(.lights, [0]))
        }
    }

    func testStockIsExactlyOneOnEveryModel() {
        for model in BoardModel.allCases {
            let stock = Setup(model: model)
            XCTAssertEqual(stock.factor, 1, "\(model)")
            XCTAssertEqual(stock.miles(ticks: 100_000), Mileage.miles(ticks: 100_000, model: model.rawValue), accuracy: 1e-12)
            XCTAssertEqual(stock.ticks(miles: stock.miles(ticks: 12_345)), 12_345, accuracy: 1e-6)
            var prefs = Preferences()
            prefs.board = model
            XCTAssertEqual(prefs.setup, stock)
            XCTAssertEqual(prefs.setup.title, "Stock · \(model.stockParts)")
        }
        XCTAssertEqual(BoardModel.stealth.stockParts, "85 mm · 56T")
        XCTAssertEqual(BoardModel.dual.stockParts, "80 mm · 56T")
    }

    func testCustomPartsScaleAgainstTheModelsStock() {
        XCTAssertEqual(Setup(model: .stealth, parts: Parts(mm: 90, teeth: 56)).factor, 90.0 / 85, accuracy: 1e-12)
        XCTAssertEqual(Setup(model: .miniS, parts: Parts(mm: 80, teeth: 60)).factor, 56.0 / 60, accuracy: 1e-12)
        XCTAssertEqual(Setup(model: .dualPlus, parts: Parts(mm: 97, teeth: 68), calibration: 1.02).factor,
                       97.0 / 80 * 56 / 68 * 1.02, accuracy: 1e-12)
        // The same parts cover the same ground whichever model is shown.
        let parts = Parts(mm: 100, teeth: 66)
        let mini = Setup(model: .miniX, parts: parts), stealth = Setup(model: .stealth, parts: parts)
        XCTAssertEqual(mini.miles(ticks: 50_000), stealth.miles(ticks: 50_000), accuracy: 1e-9)
        XCTAssertEqual(mini.key, stealth.key)
        XCTAssertNotEqual(Setup(model: .miniX).key, Setup(model: .stealth).key)
        XCTAssertEqual(Setup(model: .stealth, parts: Parts(mm: 90, teeth: 56)).title, "90 mm · 56T")
    }

    func testRatedRangeMatchesEachModelsSpecInEco() throws {
        let packs: [(BoardModel, Int?, Double?)] = [
            (.miniS, nil, 7), (.miniX, nil, 14), (.plus, nil, 14), (.stealth, nil, 14),
            (.dual, nil, nil), (.dualPlus, nil, nil), (.dual, 1, 7), (.dualPlus, 2, 12),
            (.miniS, 2, 12), (.miniX, 1, 7)
        ]
        for (model, pack, rated) in packs {
            XCTAssertEqual(model.ratedMiles(pack: pack), rated, "\(model) \(String(describing: pack))")
            let range = RangeModel(history: [], source: "", setup: Setup(model: model), modes: model.modeCount,
                                   model: model, pack: pack)
            XCTAssertEqual(range.modeCount, model.modeCount)
            let eco = try XCTUnwrap(range.range(mode: 1, charge: 100, reserve: 0))
            guard let rated else {
                XCTAssertNil(eco.rated, "\(model): an unknown pack has no rated range")
                XCTAssertEqual(eco.full, 7, accuracy: 0.1, "\(model): an unknown pack is assumed small")
                continue
            }
            // The original formula's Eco figure at the default rider weight, about 0.2% under the spec.
            XCTAssertEqual(try XCTUnwrap(eco.rated), rated, accuracy: rated * 0.01, "\(model)")
            XCTAssertEqual(eco.full, rated, accuracy: rated * 0.01, "\(model): stock parts start at the rated range")
        }
        // Faster modes cost more, and the Mini S's SR pack holds half a Mini X's XR.
        let miniS = RangeModel(history: [], source: "", setup: Setup(model: .miniS), modes: 3, model: .miniS)
        let miniX = RangeModel(history: [], source: "", setup: Setup(model: .miniX), modes: 3, model: .miniX)
        XCTAssertLessThan(miniX.rates[2].miles, miniX.rates[1].miles)
        XCTAssertEqual(miniS.rates[2].miles * 2, miniX.rates[2].miles, accuracy: 0.01)
        XCTAssertEqual(BoardModel.miniS.topMPH[2], 18)
        XCTAssertEqual(BoardModel.stealth.topMPH.last, 23.6)
    }

    func testModeSegmentsUseTheSameDistanceScaleAsTheRide() throws {
        for model in BoardModel.allCases {
            var board = Snapshot.demo
            board.ingest(.model, [UInt8(model.rawValue)])
            let setup = Setup(model: model, calibration: 1.04)
            var ride = try XCTUnwrap(Ride(board: board, source: "test", setup: setup, at: .now))
            ride.end = ride.start.addingTimeInterval(1200)
            ride.ticks += 100_000
            ride.remaining -= 30
            ride.segments = [
                ModeSegment(mode: 1, ticks: ride.startTicks, battery: ride.initial),
                ModeSegment(mode: 2, ticks: ride.startTicks + 40_000, battery: ride.initial - 12)
            ]
            let segments = try XCTUnwrap(RideExport(ride).segments)
            XCTAssertEqual(segments[0].miles, ride.miles * 0.4, accuracy: 1e-9, model.name)
            XCTAssertEqual(segments[1].miles, ride.miles * 0.6, accuracy: 1e-9, model.name)
            let samples = RangeModel.samples([ride], trips: []).sorted { $0.mode < $1.mode }
            XCTAssertEqual(samples.count, 2)
            for (sample, segment) in zip(samples, segments) {
                XCTAssertEqual(sample.rate, Double(sample.spent) / segment.miles, accuracy: 1e-9, model.name)
            }
        }
    }

    func testStockRangeAndUndoKeepTheirBoardAfterReload() throws {
        var prefs = Preferences(board: .stealth)
        prefs.tuningBoard = "first"
        prefs.choose(ChosenRange(miles: 8, mode: 4))
        prefs.apply(CalibrationSuggestion(setup: prefs.setup, calibration: 1.03, measured: 1.03,
                                          rides: 2, miles: 4, applicable: true, cause: nil))
        var restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        restored.tuningBoard = "second"
        XCTAssertEqual(restored.setup.calibration, 1)
        XCTAssertFalse(restored.undoCalibration())
        restored.tuningBoard = "first"
        restored.board = .miniS
        XCTAssertNil(restored.chosenRange)
        XCTAssertFalse(restored.undoCalibration())
        restored.board = .stealth
        XCTAssertEqual(restored.chosenRange, ChosenRange(miles: 8, mode: 4))
        XCTAssertEqual(restored.setup.calibration, 1.03)
        XCTAssertTrue(restored.undoCalibration())
        XCTAssertEqual(restored.setup, Setup(model: .stealth))
    }

    func testPackEnergyDefaultsToTheModelsStockPack() {
        XCTAssertEqual(PackCapacity.wattHours(pack: nil, model: .miniS).wattHours, PackCapacity.standardRange)
        XCTAssertEqual(PackCapacity.wattHours(pack: nil, model: .stealth).wattHours, PackCapacity.extendedRange)
        XCTAssertEqual(PackCapacity.wattHours(pack: 2, model: .miniS).wattHours, PackCapacity.extendedRange)
    }
}

extension BoardModelTests {
    @MainActor
    func testOverrideChangesScalingButNeverTheWritePath() throws {
        XCTAssertEqual(Field.settable, [.mode, .lights, .startup, .brightness, .pattern])
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let now = Date.now
        for code: UInt8 in [5, 6] {
            let session = BoardSession(defaults: store)
            var board = Snapshot.demo
            board.ingest(.model, [code])
            board.ingest(.speed, [0, 0], at: now.addingTimeInterval(-2))
            board.ingest(.speed, [0, 0], at: now)
            session.simulateConnection(board: board, id: UUID())
            func locks() -> [Field: String] {
                Dictionary(uniqueKeysWithValues: Field.allCases.map { ($0, String(describing: session.controlLock(for: $0, at: now))) })
            }
            let writable = session.writable, before = locks()
            let permits = Field.allCases.map { field in (0...255).filter { session.board.permits(field, [UInt8($0)]) } }
            for model in BoardModel.allCases {
                session.prefs.boardOverride = model
                XCTAssertEqual(session.prefs.setup.model, model)
                XCTAssertEqual(session.writable, writable)
                XCTAssertEqual(locks(), before, "Override \(model) on code \(code)")
                XCTAssertEqual(Field.allCases.map { field in (0...255).filter { session.board.permits(field, [UInt8($0)]) } }, permits)
            }
            XCTAssertEqual(session.board.byte(.model), Int(code), "The override never touches the board")
            session.prefs.boardOverride = nil
            session.disconnect(forget: true)
        }
    }

    @MainActor
    func testDemoPreviewsEachModelWithStockParts() throws {
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        session.prefs.parts = Parts(mm: 97, teeth: 60)
        for model in BoardModel.allCases {
            session.preview(model: model)
            XCTAssertEqual(session.board.model, model)
            XCTAssertEqual(session.board.byte(.modeCount), model.modeCount)
            XCTAssertEqual(session.board.modeNames, model.modeNames)
            XCTAssertEqual(session.prefs.setup, Setup(model: model))
            XCTAssertEqual(session.boardName, model.name)
            XCTAssertEqual(session.modeSlots, Array(0..<model.modeCount))
            session.disconnect()
            XCTAssertEqual(session.prefs.parts, Parts(mm: 97, teeth: 60), "The demo never keeps its setup")
        }
        session.preview()
        XCTAssertEqual(session.board.model, .stealth, "The default demo shows every mode")
        session.disconnect()
    }
}

extension BoardModelTests {
    /// Settings as earlier versions saved them: a preset, per-preset pulleys as a flat list, and keys by preset name.
    private func legacyGarage(wheel: String, pulleys: Any = [] as [Any], customMM: Int? = nil) throws -> Data {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        var ride = try XCTUnwrap(Ride(board: .demo, source: "board/pack", setup: Setup(), at: start))
        ride.ticks += 100_000
        ride.end = start.addingTimeInterval(1800)
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Preferences())) as? [String: Any])
        var rideFields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ride)) as? [String: Any])
        rideFields["setup"] = ["wheel": "Boosted 105s", "teeth": 68, "calibration": 1.04]
        garage["rides"] = [rideFields]
        garage["wheel"] = wheel
        garage["pulleys"] = pulleys
        garage["customMM"] = customMM
        garage["favorites"] = [["wheel": "Orangatang Kegel", "teeth": 56, "calibration": 1]]
        garage["tuning"] = ["Boosted 105s-68": 1.04, "Lunar • Stock-56": 0.98, "Orangatang Caguama-68-90mm": 1.02,
                            "Orangatang Dad Bod-68": 1.2]
        garage["baselines"] = ["Boosted 105s-68": 7, "Lunar • Stock-56": 9, "Orangatang Kegel-56": 8]
        garage["calibrationHistory"] = [["date": 0, "wheel": "Boosted 105s", "teeth": 68, "from": 1, "to": 1.04]]
        return try JSONSerialization.data(withJSONObject: garage)
    }

    func testOldPresetsMigrateWithTheirCalibration() throws {
        var prefs = try JSONDecoder().decode(Preferences.self, from: legacyGarage(wheel: "Boosted 105s",
                                                                                     pulleys: ["Boosted 105s", 68, "Lunar • Stock", 56]))
        let oldFactor = 105.0 / 80 * 56 / 68 * 1.04
        let oldMiles = 100_000 * 0.000036128 * oldFactor
        XCTAssertEqual(prefs.rides[0].setup, Setup(model: .miniX, parts: Parts(mm: 105, teeth: 68), calibration: 1.04),
                       "Old rides read as custom parts on the Mini reference")
        XCTAssertEqual(prefs.rides[0].miles, oldMiles, accuracy: 1e-9)
        prefs.migrateSetup()
        XCTAssertEqual(prefs.parts, Parts(mm: 105, teeth: 68))
        XCTAssertEqual(prefs.partsName, "Boosted 105s")
        XCTAssertEqual(prefs.setupTitle, "Boosted 105s · 105 mm · 68T")
        XCTAssertEqual(prefs.setup.calibration, 1.04)
        XCTAssertEqual(prefs.setup.factor, oldFactor, accuracy: 1e-12)
        XCTAssertEqual(prefs.setup, prefs.rides[0].setup, "Range history still matches the current setup")
        XCTAssertEqual(prefs.tuning["stock-6"], 0.98)
        XCTAssertEqual(prefs.tuning["90mm-68T"], 1.02)
        XCTAssertEqual(prefs.tuning["105mm-68T"], 1.04, "The selected preset wins a merged key")
        XCTAssertNil(prefs.baselines["105mm-68T"], "A first estimate at the old default stayed unset")
        XCTAssertEqual(prefs.baselines["stock-6"], 9)
        XCTAssertNil(prefs.baselines["80mm-56T"])
        XCTAssertNil(prefs.chosenRange)
        XCTAssertEqual(prefs.lastCalibrationChange?.from, 1)
        XCTAssertTrue(prefs.undoCalibration())
        XCTAssertEqual(prefs.setup.calibration, 1)
        XCTAssertNil(prefs.wheel)
        XCTAssertNil(prefs.pulleys)
        XCTAssertTrue(prefs.valid)
        // Saved again, nothing of the old form is left, and a second pass changes nothing.
        let saved = try JSONEncoder().encode(prefs)
        let text = String(decoding: saved, as: UTF8.self)
        for key in ["\"wheel\"", "\"pulleys\"", "\"favorites\"", "\"customMM\""] { XCTAssertFalse(text.contains(key), key) }
        var again = try JSONDecoder().decode(Preferences.self, from: saved)
        again.migrateSetup()
        XCTAssertEqual(again.setup, prefs.setup)
        XCTAssertEqual(again.rides, prefs.rides)
        XCTAssertEqual(again.tuning, prefs.tuning)
    }

    func testOldStockAndCustomDiametersMigrate() throws {
        var stock = try JSONDecoder().decode(Preferences.self, from: legacyGarage(wheel: "Lunar • Stock"))
        stock.migrateSetup()
        XCTAssertNil(stock.parts)
        XCTAssertNil(stock.partsName)
        XCTAssertEqual(stock.setup.calibration, 0.98)
        XCTAssertEqual(stock.chosenRange, ChosenRange(miles: 9, mode: 2))
        // A keyed pulley table and a custom diameter, with the 68T default for the Caguama.
        var custom = try JSONDecoder().decode(Preferences.self, from: legacyGarage(wheel: "Orangatang Caguama",
                                                                                     pulleys: ["Lunar • Stock": 56], customMM: 90))
        custom.migrateSetup()
        XCTAssertEqual(custom.parts, Parts(mm: 90, teeth: 68))
        XCTAssertNil(custom.partsName, "A typed diameter had no preset name")
        XCTAssertEqual(custom.setup.calibration, 1.02)
        XCTAssertEqual(LegacySetup.key("Orangatang Kegel-56"), "80mm-56T")
        XCTAssertNil(LegacySetup.key("Unknown-56"))
        XCTAssertNil(LegacySetup.key("Boosted 105s"))
    }

    @MainActor
    func testSessionMigratesSavedSettingsOnLaunch() throws {
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyGarage(wheel: "Boosted 105s")) as? [String: Any])
        var board = Snapshot.demo
        board.ingest(.model, [4])
        garage["controllerRecords"] = [id.uuidString: try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(try XCTUnwrap(ControllerRecord(board)))))]
        store.set(try JSONSerialization.data(withJSONObject: garage), forKey: "garage")
        store.set(id.uuidString, forKey: "paired")
        let session = BoardSession(defaults: store)
        XCTAssertNil(session.message, "Old settings open without the recovery alert")
        XCTAssertEqual(session.prefs.parts, Parts(mm: 105, teeth: 68))
        XCTAssertEqual(session.prefs.board, .stealth, "The saved record names the model before the board connects")
        XCTAssertEqual(session.prefs.setup.calibration, 1.04)
        XCTAssertEqual(session.prefs.rides.count, 1)
        XCTAssertEqual(session.prefs.setup, session.prefs.rides[0].setup, "Old rides still count for the current setup")
        XCTAssertEqual(session.prefs.rides[0].miles, oldRideMiles, accuracy: 1e-9)
    }

    /// Old settings on stock wheels, with a stock ride and a stock calibration change.
    private func legacyStockGarage() throws -> Data {
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyGarage(wheel: "Lunar • Stock")) as? [String: Any])
        var rides = try XCTUnwrap(garage["rides"] as? [[String: Any]])
        var stockRide = rides[0]
        stockRide["id"] = UUID().uuidString
        stockRide["setup"] = ["wheel": "Lunar • Stock", "teeth": 56, "calibration": 0.98]
        rides.append(stockRide)
        garage["rides"] = rides
        garage["calibrationHistory"] = [["date": 0, "wheel": "Lunar • Stock", "teeth": 56, "from": 1, "to": 0.98]]
        return try JSONSerialization.data(withJSONObject: garage)
    }

    /// 100,000 ticks on stock Mini wheels at 0.98.
    private var oldStockMiles: Double { 100_000 * 0.000036128 * 0.98 }

    @MainActor
    func testOldStockMigratesOntoAMiniS() throws {
        let session = try launch(legacyStockGarage(), model: 5)
        XCTAssertEqual(session.prefs.rides[1].setup, session.prefs.setup, "An old stock ride still counts for stock")
        XCTAssertEqual(session.prefs.rides[1].miles, oldStockMiles, accuracy: 1e-9)
        XCTAssertEqual(session.prefs.lastCalibrationChange?.to, 0.98, "Undo still finds the stock change")
        XCTAssertNil(session.message)
        XCTAssertEqual(session.prefs.setup, Setup(model: .miniS, calibration: 0.98), "Same scale as the Mini: stock stays stock")
        XCTAssertEqual(session.prefs.chosenRange, ChosenRange(miles: 9, mode: 2))
        XCTAssertEqual(session.prefs.rides[0].setup.model, .miniS)
        XCTAssertEqual(session.prefs.rides[0].miles, oldRideMiles, accuracy: 1e-9)
    }

    @MainActor
    func testOldStockOnAPlusBecomesTrueStock() throws {
        let session = try launch(legacyStockGarage(), model: 3)
        XCTAssertEqual(session.prefs.rides[1].setup, Setup(model: .plus, parts: Parts(mm: 80, teeth: 56), calibration: 0.98))
        XCTAssertEqual(session.prefs.rides[1].miles, oldStockMiles, accuracy: 1e-9, "Old stock distances stay exact")
        XCTAssertEqual(session.prefs.calibrationHistory?.first?.key, "80mm-56T", "History stays with the measured parts")
        XCTAssertNil(session.message)
        XCTAssertNil(session.prefs.parts, "The rider's board is stock")
        XCTAssertEqual(session.prefs.setup.calibration, 0.98 * 80 / 85, accuracy: 1e-12,
                       "The adjustment keeps its real-world meaning on the bigger wheels")
        XCTAssertEqual(session.prefs.chosenRange, ChosenRange(miles: 9, mode: 2))
        XCTAssertEqual(session.prefs.rides[0].setup.model, .plus)
        XCTAssertEqual(session.prefs.rides[0].miles, oldRideMiles, accuracy: 1e-9, "Saved distances don't change")
    }
}

extension BoardModelTests {
    @MainActor
    func testForgottenBoardStillMigratesByItsRecords() throws {
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyStockGarage()) as? [String: Any])
        // A forgotten board kept only its odometer record.
        garage["mileage"] = [UUID().uuidString: ["model": 5, "ticks": 1000, "date": 0, "discontinuity": false]]
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        store.set(try JSONSerialization.data(withJSONObject: garage), forKey: "garage")
        let session = BoardSession(defaults: store)
        XCTAssertEqual(session.prefs.board, .miniS, "No paired board, but every record names a Mini S")
        XCTAssertEqual(session.prefs.setup, Setup(model: .miniS, calibration: 0.98))
    }

    func testScaledAdjustmentStaysValid() throws {
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyGarage(wheel: "Lunar • Stock")) as? [String: Any])
        garage["tuning"] = ["Lunar • Stock-56": 0.61]
        let decoder = JSONDecoder()
        decoder.userInfo[.legacyModel] = BoardModel.stealth
        var prefs = try decoder.decode(Preferences.self, from: JSONSerialization.data(withJSONObject: garage))
        prefs.board = .stealth
        prefs.migrateSetup(model: .stealth)
        XCTAssertEqual(prefs.setup.parts, Parts(mm: 80, teeth: 56), "Out of range on true stock: keep the old parts")
        XCTAssertEqual(prefs.setup.calibration, 0.61)
        XCTAssertTrue(prefs.valid)
    }

    @MainActor
    func testRideInProgressFollowsTheBoardModel() throws {
        let legacy = try legacyStockGarage()
        let garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        var ride = try XCTUnwrap((garage["rides"] as? [[String: Any]])?.last)
        let id = UUID()
        ride["id"] = id.uuidString
        let session = try launch(legacy, model: 5, inProgress: JSONSerialization.data(withJSONObject: ride))
        let restored = try XCTUnwrap(session.prefs.rides.first { $0.id == id })
        XCTAssertEqual(restored.setup, session.prefs.setup, "An old stock ride in progress is a Mini S stock ride")
        XCTAssertTrue(restored.interrupted)
    }

    @MainActor
    func testPairedBoardsRecordWinsOverOthers() throws {
        let session = try launch(legacyStockGarage(), model: 5, others: [3])
        XCTAssertEqual(session.prefs.board, .miniS)
    }

    @MainActor
    func testRecordsThatDisagreeKeepTheMiniXReading() throws {
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacyStockGarage()) as? [String: Any])
        garage["mileage"] = [UUID().uuidString: ["model": 5, "ticks": 1000, "date": 0, "discontinuity": false],
                             UUID().uuidString: ["model": 3, "ticks": 2000, "date": 0, "discontinuity": false]]
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        store.set(try JSONSerialization.data(withJSONObject: garage), forKey: "garage")
        let session = BoardSession(defaults: store)
        XCTAssertNil(session.prefs.board, "No way to tell which board these settings belong to")
        XCTAssertEqual(session.prefs.setup, Setup(model: .miniX, calibration: 0.98))
    }

    /// The legacy ride: 100,000 ticks on 105s with 68T at 1.04, on the Mini's scale.
    private var oldRideMiles: Double { 100_000 * 0.000036128 * 105 / 80 * 56 / 68 * 1.04 }

    /// Opens a session on old settings whose saved controller record names `model`.
    @MainActor
    private func launch(_ legacy: Data, model: UInt8, others: [UInt8] = [], inProgress: Data? = nil) throws -> BoardSession {
        let suite = "BoardModelTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        var garage = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        var board = Snapshot.demo
        var records: [String: Any] = [:]
        for (key, code) in [(id.uuidString, model)] + others.map({ (UUID().uuidString, $0) }) {
            board.ingest(.model, [code])
            records[key] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(try XCTUnwrap(ControllerRecord(board))))
        }
        garage["controllerRecords"] = records
        store.set(try JSONSerialization.data(withJSONObject: garage), forKey: "garage")
        if let inProgress { store.set(inProgress, forKey: "inProgress") }
        store.set(id.uuidString, forKey: "paired")
        return BoardSession(defaults: store)
    }
}
