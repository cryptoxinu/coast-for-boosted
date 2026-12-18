import XCTest
@testable import Coast

final class GPSCalibrationTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let mps = RideAnalysis.mphPerMetersPerSecond

    /// Board readings at 1 Hz and GPS fixes 0.3 s later, at `ratio` × board speed.
    private func log(seconds: Int = 90, mph: (Int) -> Double = { _ in 15 }, ratio: Double = 1.05, factor: Double = 1,
                     boardEvery: Int = 1, boardSign: Double = 1, speedAccuracy: Double = 0.3, accuracy: Double = 5,
                     course: ((Int) -> Double?)? = { _ in 10 }) -> RideLog {
        var log = RideLog(rideID: UUID(), start: start)
        for t in 0..<seconds {
            let time = start.addingTimeInterval(Double(t))
            if t % boardEvery == 0 { log.board.append(BoardSample(time: time, stockMPH: boardSign * mph(t) / factor, battery: 80)) }
            let heading = course?(t)
            log.gps.append(GPSSpeedSample(time: time.addingTimeInterval(0.3), speed: mph(t) * ratio / mps,
                                          speedAccuracy: speedAccuracy, horizontalAccuracy: accuracy,
                                          course: heading, courseAccuracy: heading == nil ? nil : 5))
        }
        return log
    }

    private func ride(_ check: GPSCheck?, days: Double = 0, setup: Setup = Setup(parts: Parts(mm: 105, teeth: 68))) -> Ride {
        var ride = RouteFixture.ride(start: start.addingTimeInterval(days * 86400))
        ride.setup = setup
        ride.gpsCheck = check
        return ride
    }

    private func check(implied: Double, miles: Double, calibration: Double = 1, spread: Double = 0.01) -> GPSCheck {
        GPSCheck(ratio: implied / calibration, samples: 200, miles: miles, spread: spread, distanceRatio: nil, calibration: calibration)
    }

    // MARK: Alignment and filters

    func testBoardSpeedInterpolatesAndRejectsStaleOrReverse() {
        let board = [BoardSample(time: start, stockMPH: 10), BoardSample(time: start.addingTimeInterval(1), stockMPH: 12),
                     BoardSample(time: start.addingTimeInterval(4), stockMPH: 12), BoardSample(time: start.addingTimeInterval(5), stockMPH: -3)]
        XCTAssertEqual(GPSCalibration.boardSpeed(at: start.addingTimeInterval(0.5), in: board, factor: 1.5) ?? 0, 16.5, accuracy: 0.0001)
        XCTAssertEqual(GPSCalibration.boardSpeed(at: start, in: board, factor: 1) ?? 0, 10)
        XCTAssertNil(GPSCalibration.boardSpeed(at: start.addingTimeInterval(2.6), in: board, factor: 1), "Earlier reading is 1.6 s old")
        XCTAssertNil(GPSCalibration.boardSpeed(at: start.addingTimeInterval(4.5), in: board, factor: 1), "Reversing")
        XCTAssertNil(GPSCalibration.boardSpeed(at: start.addingTimeInterval(9), in: board, factor: 1), "No later reading")
        XCTAssertNil(GPSCalibration.boardSpeed(at: start.addingTimeInterval(-0.5), in: board, factor: 1), "No earlier reading")
    }

    func testSteadyRequiresLowAcceleration() {
        let cruise = log().board
        XCTAssertTrue(GPSCalibration.steady(at: start.addingTimeInterval(20), in: cruise, factor: 1))
        let ramp = log(mph: { 6 + Double($0) * 3 }).board
        XCTAssertFalse(GPSCalibration.steady(at: start.addingTimeInterval(20), in: ramp, factor: 1))
    }

    func testOnlySteadyStraightAccurateStretchesQualify() {
        XCTAssertGreaterThan(GPSCalibration.pairs(log(), factor: 1).count, 80)
        XCTAssertEqual(GPSCalibration.pairs(log(mph: { _ in 4 }), factor: 1).count, 0, "GPS drifts at low speed")
        XCTAssertEqual(GPSCalibration.pairs(log(speedAccuracy: 1.2), factor: 1).count, 0, "Poor speed accuracy")
        XCTAssertEqual(GPSCalibration.pairs(log(accuracy: 25), factor: 1).count, 0, "Urban canyon")
        XCTAssertEqual(GPSCalibration.pairs(log(course: { _ in nil }), factor: 1).count, 0, "No course")
        XCTAssertEqual(GPSCalibration.pairs(log(course: { Double($0) * 40 }), factor: 1).count, 0, "Turning")
        XCTAssertEqual(GPSCalibration.pairs(log(boardEvery: 4), factor: 1).count, 0, "Stale board speed")
        XCTAssertEqual(GPSCalibration.pairs(log(mph: { 6 + Double($0 % 10) * 2 }), factor: 1).count, 0, "Accelerating")
        XCTAssertEqual(GPSCalibration.pairs(log(boardSign: -1), factor: 1).count, 0, "Reverse")
        XCTAssertEqual(GPSCalibration.pairs(log(ratio: 3), factor: 1).count, 0, "Implausible ratio, such as wheel slip")
    }

    func testCheckIsRobustAndUsesTheRideSetup() throws {
        var ride = RouteFixture.ride(miles: 2)
        ride.gpsReliable = true
        ride.gpsMiles = 2.1
        // A few GPS spikes between steady readings.
        var data = log(seconds: 120, ratio: 1.05, factor: ride.setup.factor)
        for i in stride(from: 5, to: data.gps.count, by: 11) { data.gps[i].speed *= 1.25 }
        let result = try XCTUnwrap(GPSCalibration.check(data, ride: ride))
        XCTAssertEqual(result.ratio, 1.05, accuracy: 0.002)
        XCTAssertLessThan(result.spread, 0.01)
        XCTAssertGreaterThanOrEqual(result.samples, GPSCalibration.minimumSamples)
        XCTAssertEqual(result.miles, 15 * 1.05 * Double(result.samples) / 3600, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(result.distanceRatio), 2.1 / ride.miles, accuracy: 0.001)
        XCTAssertEqual(result.implied, ride.setup.calibration * 1.05, accuracy: 0.002)
        XCTAssertNil(GPSCalibration.check(log(seconds: 15, factor: ride.setup.factor), ride: ride), "Too few samples")
    }

    func testDemoLogShowsItsRatio() throws {
        var ride = RouteFixture.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        ride.mode = 2
        let result = try XCTUnwrap(GPSCalibration.check(DemoRoute.log(for: ride), ride: ride))
        XCTAssertEqual(result.ratio, DemoRoute.gpsRatio, accuracy: 0.01)
    }

    // MARK: Suggestions

    func testSuggestionNeedsEnoughEvidence() throws {
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: [ride(check(implied: 1.07, miles: 1.5))], setup: setup))
        let one = try XCTUnwrap(CalibrationAdvisor.suggestion(rides: [ride(check(implied: 1.07, miles: 2.5))], setup: setup))
        XCTAssertEqual(one.calibration, 1.07, accuracy: 0.0001)
        XCTAssertEqual(one.change, 0.07, accuracy: 0.0001)
        XCTAssertTrue(one.applicable)
        XCTAssertEqual(one.headline, "GPS says you’re 7% faster than the board.")
        let two = [ride(check(implied: 1.07, miles: 0.6)), ride(check(implied: 1.065, miles: 0.6), days: 1)]
        XCTAssertNotNil(CalibrationAdvisor.suggestion(rides: two, setup: setup))
        let short = [ride(check(implied: 1.07, miles: 0.4)), ride(check(implied: 1.07, miles: 0.4), days: 1)]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: short, setup: setup))
    }

    func testSuggestionNeedsStableAgreeingData() {
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        let disagree = [ride(check(implied: 1.04, miles: 1.2)), ride(check(implied: 1.12, miles: 1.2), days: 1)]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: disagree, setup: setup))
        let noisy = [ride(check(implied: 1.07, miles: 3, spread: 0.1))]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: noisy, setup: setup))
        let close = [ride(check(implied: 1.01, miles: 3))]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: close, setup: setup), "Under 2% isn't worth changing")
        let otherWheel = [ride(check(implied: 1.07, miles: 3), setup: Setup())]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: otherWheel, setup: setup))
        var tuned = setup
        tuned.calibration = 1.07
        let applied = [ride(check(implied: 1.07, miles: 3, calibration: 1.07), setup: tuned)]
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: applied, setup: tuned), "Already matches")
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: [ride(check(implied: 1.07, miles: 3))], setup: setup,
                                                    since: start.addingTimeInterval(60)), "Dismissed")
    }

    func testOutOfRangeIsClampedAndNotApplicable() throws {
        var setup = Setup(parts: Parts(mm: 105, teeth: 68))
        setup.calibration = 1.4
        let s = try XCTUnwrap(CalibrationAdvisor.suggestion(
            rides: [ride(check(implied: 1.68, miles: 3, calibration: 1.4), setup: setup)], setup: setup))
        XCTAssertEqual(s.calibration, 1.5)
        XCTAssertFalse(s.applicable)
        XCTAssertNotNil(s.cause)
        var prefs = Preferences()
        prefs.tuningBoard = "A"
        prefs.setup = setup
        prefs.apply(s)
        XCTAssertEqual(prefs.setup.calibration, 1.4, "Never applied")
    }

    func testApplyKeepsHistoryAndUndoRestores() throws {
        var prefs = Preferences()
        prefs.tuningBoard = "A"
        prefs.parts = Parts(mm: 105, teeth: 68)
        prefs.rides = [ride(check(implied: 1.06, miles: 3))]
        let s = try XCTUnwrap(CalibrationAdvisor.suggestion(rides: prefs.rides, setup: prefs.setup, since: prefs.calibrationDismissed(for: "A")))
        let applied = start.addingTimeInterval(86400)
        prefs.apply(s, at: applied)
        XCTAssertEqual(prefs.setup.calibration, 1.06, accuracy: 0.0001)
        XCTAssertTrue(prefs.valid)
        XCTAssertEqual(prefs.calibrationHistory?.count, 1)
        XCTAssertEqual(prefs.lastCalibrationChange?.from, 1)
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: prefs.rides, setup: prefs.setup, since: prefs.calibrationDismissed(for: "A")))
        prefs.parts = nil
        XCTAssertNil(prefs.lastCalibrationChange, "Undo belongs to the other setup")
        XCTAssertFalse(prefs.undoCalibration())
        prefs.parts = Parts(mm: 105, teeth: 68)
        XCTAssertTrue(prefs.undoCalibration())
        XCTAssertEqual(prefs.setup.calibration, 1)
        XCTAssertFalse(prefs.undoCalibration())
        let otherSetup = CalibrationSuggestion(setup: Setup(), calibration: 1.06, measured: 1.06, rides: 1, miles: 3, applicable: true, cause: nil)
        prefs.apply(otherSetup)
        XCTAssertEqual(prefs.setup.calibration, 1, "Suggestion for other parts is ignored")
    }

    /// Two boards on the same wheels with opposite GPS errors. Each board gets its own suggestion, and dismissing one
    /// leaves the other's alone.
    @MainActor
    func testEachBoardGetsItsOwnSuggestionAndDismissal() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let a = UUID(), b = UUID()
        func rides(_ board: UUID, implied: Double) -> [Ride] {
            (1...3).map { day in
                var ride = ride(check(implied: implied, miles: 1.5), days: Double(day))
                ride.source = board.uuidString + "/pack"
                return ride
            }
        }
        store.set(a.uuidString, forKey: "paired")
        let first = BoardSession(defaults: store)
        first.clock = { [start] in start.addingTimeInterval(10 * 86400) }
        first.prefs.parts = Parts(mm: 105, teeth: 68)
        first.prefs.rides = rides(a, implied: 1.06) + rides(b, implied: 0.94)
        XCTAssertEqual(try XCTUnwrap(first.calibrationSuggestion, "Only A's rides").calibration, 1.06, accuracy: 0.0001)
        first.dismissCalibration()
        XCTAssertNil(first.calibrationSuggestion)

        store.set(b.uuidString, forKey: "paired")
        let second = BoardSession(defaults: store)
        XCTAssertEqual(second.prefs.rides.count, 6)
        XCTAssertEqual(try XCTUnwrap(second.calibrationSuggestion, "A's dismissal isn't B's").calibration, 0.94, accuracy: 0.0001)
        second.dismissCalibration()
        second.disconnect(forget: true)
        XCTAssertNil(second.prefs.calibrationDismissals?[b.uuidString], "Forget board drops its dismissal")
        XCTAssertNotNil(second.prefs.calibrationDismissals?[a.uuidString])
    }

    // MARK: Applied calibration per board

    /// An empty garage in its own defaults, removed after the test.
    private func garage() throws -> UserDefaults {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return store
    }

    /// Three days of steady GPS on `board` at `implied` × its board speed, on Boosted 68T wheels.
    private func rides(_ board: UUID, implied: Double) -> [Ride] {
        (1...3).map { day in
            var ride = ride(check(implied: implied, miles: 1.5), days: Double(day))
            ride.source = board.uuidString + "/pack"
            return ride
        }
    }

    /// Opens the garage as a new launch would and connects `board`, reading 10 mph before gearing, as Board,
    /// the widget and the Watch get it.
    @MainActor
    private func connect(_ board: UUID, in store: UserDefaults) -> BoardSession {
        let session = BoardSession(defaults: store)
        session.clock = { [start] in start.addingTimeInterval(10 * 86400) }
        session.simulateConnection(board: moving, id: board)
        return session
    }

    /// A board reading 10 mph before gearing, two seconds before `start`.
    private var moving: Snapshot {
        var snapshot = Snapshot.demo
        snapshot.ingest(.speed, [0x40, 0xf2], at: start.addingTimeInterval(-2))
        return snapshot
    }

    /// `prefs` as a build before F6 saved it: one calibration per parts, under `tuning`, and nothing per board.
    private func savedBeforeF6(_ prefs: Preferences) throws -> Data {
        let data = try JSONEncoder().encode(prefs)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["boardTuning"] = nil
        object["tuningBoard"] = nil
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// 10 stock mph on Boosted 68T wheels, before any calibration.
    private let geared = 10.808823529

    /// Two boards on the same wheels with opposite GPS errors. Applying one board's suggestion changes only that
    /// board's speed, distance and range, and each board undoes only its own change.
    @MainActor
    func testEachBoardKeepsItsOwnAppliedCalibrationAndUndo() throws {
        let store = try garage()
        let a = UUID(), b = UUID()
        let first = connect(a, in: store)
        first.prefs.parts = Parts(mm: 105, teeth: 68)
        first.prefs.rides = rides(a, implied: 1.06) + rides(b, implied: 0.94)
        first.applyCalibration(try XCTUnwrap(first.calibrationSuggestion))
        XCTAssertEqual(first.prefs.setup.calibration, 1.06, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(first.correctedSpeed(at: start)), geared * 1.06, accuracy: 0.0001)
        // Switching boards without relaunching.
        first.disconnect()
        first.simulateConnection(board: moving, id: b)
        XCTAssertEqual(first.prefs.setup.calibration, 1, "A's calibration isn't B's")
        XCTAssertEqual(try XCTUnwrap(first.correctedSpeed(at: start)), geared, accuracy: 0.0001)

        let second = connect(b, in: store)
        XCTAssertEqual(second.prefs.setup.calibration, 1, "A's calibration isn't B's")
        XCTAssertEqual(try XCTUnwrap(second.correctedSpeed(at: start)), geared, accuracy: 0.0001)
        XCTAssertEqual(second.ridingSetup.factor, Setup(parts: Parts(mm: 105, teeth: 68)).factor, accuracy: 0.0001)
        XCTAssertNil(second.prefs.lastCalibrationChange, "A's Undo isn't B's")
        second.applyCalibration(try XCTUnwrap(second.calibrationSuggestion))
        XCTAssertEqual(second.prefs.setup.calibration, 0.94, accuracy: 0.0001)

        let again = connect(a, in: store)
        XCTAssertEqual(again.prefs.setup.calibration, 1.06, accuracy: 0.0001, "B's Apply leaves A alone")
        XCTAssertEqual(try XCTUnwrap(again.correctedSpeed(at: start)), geared * 1.06, accuracy: 0.0001)
        XCTAssertEqual(again.prefs.lastCalibrationChange?.to ?? 0, 1.06, accuracy: 0.0001)
        XCTAssertTrue(again.prefs.undoCalibration())
        XCTAssertEqual(again.prefs.setup.calibration, 1)

        let last = connect(b, in: store)
        XCTAssertEqual(last.prefs.setup.calibration, 0.94, accuracy: 0.0001, "A's Undo leaves B alone")
        XCTAssertEqual(last.prefs.lastCalibrationChange?.from, 1)
        XCTAssertTrue(last.prefs.undoCalibration())
        XCTAssertEqual(last.prefs.setup.calibration, 1)
    }

    /// Settings saved before F6 kept one calibration per parts for every board. Each saved board keeps those numbers,
    /// with its own Undo, and from then on changes only its own. A has a controller record, B is the paired board
    /// without one, and C is a two-mode board, which never gets a record, known by its GPS dismissal.
    @MainActor
    func testSavedCalibrationKeepsEveryBoardsNumbersAfterUpdate() throws {
        let store = try garage()
        let a = UUID(), b = UUID(), c = UUID()
        var old = Preferences()
        old.parts = nil
        old.setup.calibration = 1.02
        old.parts = Parts(mm: 105, teeth: 68)
        old.setup.calibration = 1.07
        old.calibrationHistory = [CalibrationChange(date: start, key: old.setup.key, from: 1, to: 1.07)]
        let record = try XCTUnwrap(ControllerRecord(.demo))
        old.controllerRecords = [a.uuidString: record]
        old.calibrationDismissals = [c.uuidString: start]
        var ride = RouteFixture.ride(start: start, miles: 2)
        ride.setup = old.setup
        ride.source = a.uuidString + "/pack"
        old.rides = [ride]
        let miles = ride.miles
        store.set(try savedBeforeF6(old), forKey: "garage")
        store.set(b.uuidString, forKey: "paired")

        let first = connect(a, in: store)
        XCTAssertEqual(first.prefs.setup.calibration, 1.07, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(first.correctedSpeed(at: start)), geared * 1.07, accuracy: 0.0001)
        XCTAssertEqual(first.prefs.rides.first?.miles ?? 0, miles, accuracy: 0.000001)
        XCTAssertEqual(first.prefs.lastCalibrationChange?.from, 1)
        first.prefs.parts = nil
        XCTAssertEqual(first.prefs.setup.calibration, 1.02, accuracy: 0.0001)
        first.prefs.parts = Parts(mm: 105, teeth: 68)
        XCTAssertTrue(first.prefs.undoCalibration())
        XCTAssertEqual(first.prefs.setup.calibration, 1)

        let second = connect(b, in: store)
        XCTAssertEqual(second.prefs.setup.calibration, 1.07, accuracy: 0.0001, "A's Undo leaves B's saved calibration")
        XCTAssertEqual(try XCTUnwrap(second.correctedSpeed(at: start)), geared * 1.07, accuracy: 0.0001)
        XCTAssertEqual(second.prefs.lastCalibrationChange?.from, 1, "B keeps its own Undo")
        second.prefs.parts = nil
        XCTAssertEqual(second.prefs.setup.calibration, 1.02, accuracy: 0.0001)
        second.prefs.parts = Parts(mm: 105, teeth: 68)

        let third = connect(c, in: store)
        XCTAssertEqual(third.prefs.setup.calibration, 1.07, accuracy: 0.0001, "A two-mode board keeps its number too")
        XCTAssertEqual(third.prefs.lastCalibrationChange?.from, 1)
        // An older build still reads the shared value it saved.
        let saved = try JSONDecoder().decode(Preferences.self, from: try XCTUnwrap(store.data(forKey: "garage")))
        XCTAssertEqual(saved.tuning, old.tuning)
    }

    /// A garage that can't be read is kept for recovery. Opening the app must not save the empty defaults over it.
    @MainActor
    func testAnUnreadableGarageIsNotOverwritten() throws {
        let store = try garage()
        let unreadable = Data("{\"tuning\": 3}".utf8)
        store.set(unreadable, forKey: "garage")
        store.set(UUID().uuidString, forKey: "paired")
        let session = BoardSession(defaults: store)
        XCTAssertEqual(session.prefs.setup.calibration, 1)
        XCTAssertEqual(store.data(forKey: "garage"), unreadable)
    }

    /// The demo keeps its own calibration in memory, and the board's comes back after it.
    @MainActor
    func testTheDemoLeavesTheBoardsCalibrationAlone() throws {
        let store = try garage()
        let a = UUID()
        let session = connect(a, in: store)
        session.prefs.parts = Parts(mm: 105, teeth: 68)
        session.prefs.rides = rides(a, implied: 1.06)
        session.applyCalibration(try XCTUnwrap(session.calibrationSuggestion))
        session.disconnect()
        let saved = store.data(forKey: "garage")
        session.preview()
        XCTAssertEqual(session.prefs.setup.calibration, 1)
        session.prefs.setup.calibration = 0.9
        session.disconnect()
        XCTAssertEqual(session.prefs.tuningBoard, a.uuidString)
        XCTAssertEqual(session.prefs.setup.calibration, 1.06, accuracy: 0.0001)
        XCTAssertEqual(store.data(forKey: "garage"), saved, "Nothing from the demo was saved")
    }

    /// A board this phone hasn't saved starts uncalibrated, after an update and after another board applied one.
    @MainActor
    func testANewBoardStartsUncalibrated() throws {
        let store = try garage()
        var old = Preferences()
        old.parts = Parts(mm: 105, teeth: 68)
        old.setup.calibration = 1.07
        old.controllerRecords = [UUID().uuidString: try XCTUnwrap(ControllerRecord(.demo))]
        store.set(try savedBeforeF6(old), forKey: "garage")

        let fresh = connect(UUID(), in: store)
        XCTAssertEqual(fresh.prefs.setup.calibration, 1, "Not saved before the update")
        XCTAssertNil(fresh.prefs.lastCalibrationChange)
        XCTAssertEqual(try XCTUnwrap(fresh.correctedSpeed(at: start)), geared, accuracy: 0.0001)

        let empty = try garage()
        let a = UUID()
        let first = connect(a, in: empty)
        first.prefs.parts = Parts(mm: 105, teeth: 68)
        first.prefs.rides = rides(a, implied: 1.06)
        first.applyCalibration(try XCTUnwrap(first.calibrationSuggestion))
        XCTAssertEqual(first.prefs.setup.calibration, 1.06, accuracy: 0.0001)
        let next = connect(UUID(), in: empty)
        XCTAssertEqual(next.prefs.setup.calibration, 1, "Saved after A applied its own")
        XCTAssertNil(next.prefs.lastCalibrationChange)
    }

    /// Forget board in Garage removes that board's calibration and Undo. Pairing it again starts at 1.0, and the
    /// other board keeps its own.
    @MainActor
    func testForgettingABoardRemovesItsCalibration() throws {
        let store = try garage()
        let a = UUID(), b = UUID()
        let first = connect(a, in: store)
        first.prefs.parts = Parts(mm: 105, teeth: 68)
        first.prefs.rides = rides(a, implied: 1.06) + rides(b, implied: 0.94)
        first.applyCalibration(try XCTUnwrap(first.calibrationSuggestion))
        let second = connect(b, in: store)
        second.applyCalibration(try XCTUnwrap(second.calibrationSuggestion))

        let forgotten = connect(a, in: store)
        XCTAssertEqual(forgotten.prefs.setup.calibration, 1.06, accuracy: 0.0001)
        forgotten.disconnect(forget: true)
        let returning = connect(a, in: store)
        XCTAssertEqual(returning.prefs.setup.calibration, 1, "Forget removed A's calibration")
        XCTAssertNil(returning.prefs.lastCalibrationChange, "and its Undo")
        XCTAssertEqual(try XCTUnwrap(returning.correctedSpeed(at: start)), geared, accuracy: 0.0001)

        let other = connect(b, in: store)
        XCTAssertEqual(other.prefs.setup.calibration, 0.94, accuracy: 0.0001)
        XCTAssertEqual(other.prefs.lastCalibrationChange?.from, 1)
    }

    func testLikelyCauseNamesCandidatesNotCertainty() throws {
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        XCTAssertEqual(CalibrationAdvisor.likelyCause(ratio: 68.0 / 56, setup: setup), "Possible: 56T pulley (set: 68T).")
        let wheel = try XCTUnwrap(CalibrationAdvisor.likelyCause(ratio: 80.0 / 105, setup: setup))
        XCTAssertTrue(wheel.contains("80 mm wheels (set: 105 mm)"), wheel)
        XCTAssertEqual(CalibrationAdvisor.likelyCause(ratio: 1 / setup.factor, setup: setup), "Possible: stock wheels and pulley.")
        // A Stealth's stock wheels are 85 mm.
        let stealth = Setup(model: .stealth, parts: Parts(mm: 105, teeth: 56))
        let stockWheels = try XCTUnwrap(CalibrationAdvisor.likelyCause(ratio: 85.0 / 105, setup: stealth))
        XCTAssertTrue(stockWheels.contains("85 mm wheels (set: 105 mm)"), stockWheels)
        XCTAssertEqual(CalibrationAdvisor.likelyCause(ratio: 0.97, setup: Setup()), "Possible: worn wheels.")
        XCTAssertEqual(CalibrationAdvisor.likelyCause(ratio: 0.97, setup: setup), "Possible: worn wheels.")
        XCTAssertEqual(CalibrationAdvisor.likelyCause(ratio: 1.5, setup: setup), "Check wheel and pulley selection.")
        XCTAssertEqual(setup.calibrated(byRatio: 1.05)?.calibration ?? 0, 1.05, accuracy: 0.0001)
        XCTAssertNil(setup.calibrated(byRatio: 2), "Outside 0.6–1.5")
    }

    func testFinishedRecordingReturnsCheck() async throws {
        let (store, folder) = RouteFixture.temporaryStore()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await MainActor.run { () -> GPSCheck? in
            let recorder = RouteRecorder(store: store)
            let ride = RouteFixture.ride(start: Date.now.addingTimeInterval(-200))
            recorder.begin(ride.id, at: ride.start, mapping: false)
            return recorder.finish(ride)
        }
        XCTAssertNil(result, "No GPS data, no check")
    }
}
