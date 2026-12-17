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
        prefs.setup = setup
        prefs.apply(s)
        XCTAssertEqual(prefs.setup.calibration, 1.4, "Never applied")
    }

    func testApplyKeepsHistoryAndUndoRestores() throws {
        var prefs = Preferences()
        prefs.parts = Parts(mm: 105, teeth: 68)
        prefs.rides = [ride(check(implied: 1.06, miles: 3))]
        let s = try XCTUnwrap(CalibrationAdvisor.suggestion(rides: prefs.rides, setup: prefs.setup, since: prefs.calibrationDismissed))
        let applied = start.addingTimeInterval(86400)
        prefs.apply(s, at: applied)
        XCTAssertEqual(prefs.setup.calibration, 1.06, accuracy: 0.0001)
        XCTAssertTrue(prefs.valid)
        XCTAssertEqual(prefs.calibrationHistory?.count, 1)
        XCTAssertEqual(prefs.lastCalibrationChange?.from, 1)
        XCTAssertNil(CalibrationAdvisor.suggestion(rides: prefs.rides, setup: prefs.setup, since: prefs.calibrationDismissed))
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
