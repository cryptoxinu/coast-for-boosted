import CoreLocation
import XCTest
@testable import Coast

final class IntegrationPolicyTests: XCTestCase {
    func testFreshChargerAndSpeedCannotAuthorizeStaleCount() {
        var board = Snapshot.demo
        let now = Date.now
        board.ingest(.modeCount, [3], at: now.addingTimeInterval(-36))
        board.ingest(.speed, [0, 0], at: now.addingTimeInterval(-2))
        board.ingest(.speed, [0, 0], at: now)
        XCTAssertFalse(board.canUseBeams(at: now))
    }

    func testOutOfBoundsModeCannotTrainRange() throws {
        var board = Snapshot.demo
        board.ingest(.mode, [4])
        let ride = try XCTUnwrap(Ride(board: board, source: "test", setup: Setup(parts: Parts(mm: 105, teeth: 56)), at: .now))
        XCTAssertNil(ride.mode)
    }
}

extension IntegrationPolicyTests {
    func testRetriesSlowDownAndStayBounded() {
        var ladder = RetryLadder()
        XCTAssertEqual((1...6).map { _ in ladder.next() }, [1, 2, 5, 15, 15, 15])
        ladder.reset()
        XCTAssertEqual(ladder.next(), 1)
    }

    func testRemoteIsNeverABoardOrAnInferredBattery() {
        for id in BoardAdvertisement.remoteServices {
            XCTAssertNotNil(RemoteSighting(services: [id], rssi: -64))
            XCTAssertNil(RemoteSighting(services: [id, Field.vehicle], rssi: -64))
            XCTAssertNil(BoardAdvertisement(name: "Boosted", services: [id]))
            XCTAssertNil(RemoteSighting(services: [id], rssi: 127)?.signal)
        }
        XCTAssertNil(RemoteSighting(services: ["180F"], rssi: -40))
    }

    func testIdleAndBackgroundPolling() {
        let idle = PollPolicy(recording: false, background: true, lowPower: false, inspecting: true)
        XCTAssertTrue(Field.allCases.allSatisfy { idle.interval($0) == nil })
        let riding = PollPolicy(recording: true, background: true, lowPower: false, inspecting: true)
        XCTAssertNil(riding.interval(.lights))
        XCTAssertNil(riding.interval(.power))
        XCTAssertEqual(riding.interval(.odometer), 3)
        let economy = PollPolicy(recording: true, background: false, lowPower: true, inspecting: true)
        XCTAssertNil(economy.interval(.power))
        XCTAssertEqual(economy.interval(.speed), 2)
    }

    /// BT7: Low Power Mode slows parked polling, but never past the limits the dashboard's Beams
    /// switch needs (speed under 3 s, lights under 12 s), and never on a control screen.
    func testLowPowerSlowsParkedPollingWithinBeamsLimits() {
        let parked = PollPolicy(recording: false, background: false, lowPower: false, inspecting: false)
        let saving = PollPolicy(recording: false, background: false, lowPower: true, inspecting: false)
        for field in [Field.mode, .charging, .lights] {
            XCTAssertGreaterThan(saving.interval(field)!, parked.interval(field)!, "\(field)")
        }
        XCTAssertLessThan(saving.interval(.speed)!, 3)
        XCTAssertLessThan(saving.interval(.lights)!, 12)
        var controls = saving
        controls.controlScreen = true
        var normalControls = parked
        normalControls.controlScreen = true
        for field in Field.allCases {
            XCTAssertEqual(controls.interval(field), normalControls.interval(field), "\(field)")
        }
    }

    func testCustomSetupsKeepTheirOwnCalibration() throws {
        var p = Preferences(parts: Parts(mm: 105, teeth: 68))
        p.setup.calibration = 1.01
        p = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p))
        p.parts = Parts(mm: 97, teeth: 68)
        XCTAssertEqual(p.setup.factor, 97.0 / 80 * 56 / 68, accuracy: 1e-8)
        p.setup.calibration = 0.96
        p.parts = Parts(mm: 105, teeth: 68)
        XCTAssertEqual(p.setup.calibration, 1.01)
        p.parts = nil
        XCTAssertEqual(p.setup.calibration, 1)
        p.parts = Parts(mm: 97, teeth: 68)
        XCTAssertEqual(p.setup.calibration, 0.96)
        p.parts = Parts(mm: 0, teeth: 68)
        XCTAssertFalse(p.valid)
    }
}

extension IntegrationPolicyTests {
    @MainActor
    func testCalibrationNeedsBothEndsOfTrack() {
        let start = Date.now
        let end = start.addingTimeInterval(400)
        XCTAssertTrue(RideGPS.covers(start: start, first: start, last: end, end: end))
        XCTAssertFalse(RideGPS.covers(start: start, first: start.addingTimeInterval(20), last: end, end: end))
        XCTAssertFalse(RideGPS.covers(start: start, first: start, last: end.addingTimeInterval(-20), end: end))
        XCTAssertFalse(RideGPS.covers(start: start, first: start.addingTimeInterval(-2), last: end, end: end))
    }

    func testControlScreenPrioritizesFreshSpeed() {
        let policy = PollPolicy(recording: false, background: false, lowPower: true, inspecting: false, controlScreen: true)
        XCTAssertEqual(policy.interval(.speed), 1)
    }

    func testChargeHistoryPreservesRealZeroAndRejectsStaleReadings() {
        var s = Snapshot()
        let now = Date.now
        var history = ChargeHistory()
        history.observe(s, at: now)
        XCTAssertTrue(history.points.isEmpty)
        s.ingest(.battery, [0], at: now)
        history.observe(s, at: now)
        XCTAssertNil(history.points.first?.charging)
        s.ingest(.charging, [1], at: now)
        history.observe(s, at: now.addingTimeInterval(1))
        history.observe(s, at: now.addingTimeInterval(2))
        history.observe(s, at: now.addingTimeInterval(60))
        XCTAssertEqual(history.points.count, 2)
        XCTAssertEqual(history.points.last?.percent, 0)
        XCTAssertEqual(history.points.last?.charging, true)
        s.ingest(.packID, [1,2,3,4])
        XCTAssertEqual(s.packSerial, 0x04030201)
        s.ingest(.packID, [1])
        XCTAssertNil(s.packSerial)
    }
}

extension IntegrationPolicyTests {
    func testPartialControllerReplayIsNeitherAConflictNorAMatch() throws {
        var board = Snapshot.demo
        board.ingest(.motorID, [12, 34])
        let baseline = try XCTUnwrap(ControllerRecord(board))
        var replay = Snapshot()
        for key in [Field.modeCount, .model, .battery, .firmware] {
            replay.ingest(key, try XCTUnwrap(board.values[key]))
            XCTAssertFalse(baseline.conflicts(with: replay))
            XCTAssertNotEqual(ControllerRecord(replay), baseline)
        }
        replay.ingest(.motorID, [12, 34])
        XCTAssertEqual(ControllerRecord(replay), baseline)
        replay.ingest(.modeCount, [2])
        XCTAssertTrue(baseline.conflicts(with: replay))
        replay.ingest(.modeCount, [3])
        replay.ingest(.motorID, [34, 12])
        XCTAssertTrue(baseline.conflicts(with: replay))
    }
}

extension IntegrationPolicyTests {
    @MainActor
    func testOfflineAndSimulatedIdleDoNotRunPollingClock() throws {
        let suite = "Coast-Clock-\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        XCTAssertFalse(session.needsClock)
        session.autoConnect = true
        XCTAssertFalse(session.autoConnect)
        session.becameActive()
        XCTAssertEqual(session.state, .offline)
        session.preview()
        XCTAssertFalse(session.needsClock)
        session.beginRide()
        XCTAssertTrue(session.needsClock)
        session.enteredBackground()
        XCTAssertFalse(session.needsClock)
        session.becameActive()
        XCTAssertTrue(session.needsClock)
        session.endRide()
        XCTAssertFalse(session.needsClock)
        session.disconnect()
        XCTAssertTrue(session.prefs.rides.isEmpty)
    }
}

extension IntegrationPolicyTests {
    func testOlderGarageUsesDashboardDefaultsWithoutLosingSetup() throws {
        let prefs = Preferences(parts: Parts(mm: 85, teeth: 60))
        let data = try JSONEncoder().encode(prefs)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(fields["dashboard"])
        let restored = try JSONDecoder().decode(Preferences.self, from: data)
        XCTAssertEqual(restored.appearance, DashboardOptions())
        XCTAssertEqual(restored.setup, prefs.setup)
    }

    @MainActor
    func testDashboardPersistsLocallyAndDemoNeverChangesIt() throws {
        let name = "CoastTests.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let session = BoardSession(defaults: store)
        var options = DashboardOptions()
        options.title = "  Weekend  "
        options.underneath = true
        options.distance = .trip
        session.prefs.appearance = options
        XCTAssertEqual(session.prefs.boardName, "Weekend")
        session.preview()
        XCTAssertEqual(session.prefs.appearance, options)
        session.prefs.appearance = DashboardOptions()
        session.disconnect()
        XCTAssertEqual(session.prefs.appearance, options)
        let restored = BoardSession(defaults: store)
        XCTAssertEqual(restored.prefs.appearance, options)
        XCTAssertNil(restored.savedID)
        XCTAssertFalse(restored.autoConnect)
        XCTAssertTrue(restored.prefs.rides.isEmpty)
    }

    /// `rangeFirst`, `showModes` and `showLights` lost their screen and their reader. Dashboards saved with
    /// them still decode, and new saves leave them out.
    func testRetiredDashboardSwitchesStillDecodeAndAreNoLongerSaved() throws {
        let saved = Data(#"{"title":"Weekend","underneath":true,"distance":"trip","rangeFirst":true,"showModes":false,"showLights":false}"#.utf8)
        let options = try JSONDecoder().decode(DashboardOptions.self, from: saved)
        var expected = DashboardOptions()
        expected.title = "Weekend"
        expected.underneath = true
        expected.distance = .trip
        XCTAssertEqual(options, expected)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["title", "underneath", "distance"])
    }

    func testDashboardTitleHasAFallbackAndLengthLimit() {
        var options = DashboardOptions()
        options.title = "   "
        XCTAssertEqual(options.displayTitle(model: nil), "Boosted board")
        XCTAssertEqual(options.displayTitle(model: .stealth), "Boosted Stealth")
        options.title = String(repeating: "A", count: 60)
        XCTAssertEqual(options.displayTitle(model: .miniS).count, 32)
    }
}

extension IntegrationPolicyTests {
    private func fix(_ date: Date, speed: Double = 5, uncertainty: Double = 0.25,
                     horizontal: Double = 3, north: Double = 0) -> CLLocation {
        CLLocation(coordinate: .init(latitude: north / 110_574, longitude: 0), altitude: 0,
                   horizontalAccuracy: horizontal, verticalAccuracy: 5, course: 0, courseAccuracy: 1,
                   speed: speed, speedAccuracy: uncertainty, timestamp: date)
    }

    func testGPSReadsFirstFixAndZeroWithoutWaitingForDistance() throws {
        let start = Date(timeIntervalSince1970: 500)
        var track = GPSRideTrack(start: start)
        track.ingest(fix(start), at: start)
        let sample = try XCTUnwrap(track.liveSpeed(at: start))
        XCTAssertEqual(sample.mph, 11.18468, accuracy: 0.00001)
        XCTAssertEqual(sample.accuracyMPH, 0.559234, accuracy: 0.00001)
        XCTAssertEqual(sample.timestamp, start)
        XCTAssertEqual(sample.mph * 1.609344, 18, accuracy: 0.00001)
        let stopped = start.addingTimeInterval(1)
        track.ingest(fix(stopped, speed: 0, uncertainty: 0, north: 1), at: stopped)
        XCTAssertEqual(track.liveSpeed(at: stopped)?.mph, 0)
        XCTAssertEqual(track.miles, 0)
    }

    func testGPSRejectsInvalidOrUncertainSpeedAndNeverRevivesOlderSamples() {
        let start = Date(timeIntervalSince1970: 100)
        let now = start.addingTimeInterval(1)
        for point in [fix(now, speed: -1), fix(now, uncertainty: -1), fix(now, uncertainty: 4),
                      fix(now, speed: 30), fix(now, horizontal: -1), fix(now, horizontal: 11)] {
            var track = GPSRideTrack(start: start)
            track.ingest(fix(start), at: now)
            XCTAssertNotNil(track.liveSpeed(at: now))
            track.ingest(point, at: now)
            track.ingest(fix(start), at: now)
            XCTAssertNil(track.liveSpeed(at: now))
        }
    }

    func testGPSSpeedExpiresFromMeasurementEvenForDeferredDelivery() {
        let start = Date(timeIntervalSince1970: 200)
        var track = GPSRideTrack(start: start)
        track.ingest(fix(start.addingTimeInterval(-1)), at: start)
        track.ingest(fix(start.addingTimeInterval(1)), at: start)
        XCTAssertFalse(track.hasFix)
        track.ingest(fix(start), at: start.addingTimeInterval(2))
        XCTAssertNil(track.liveSpeed(at: start.addingTimeInterval(-1)))
        XCTAssertNotNil(track.liveSpeed(at: start.addingTimeInterval(2.99)))
        XCTAssertNil(track.liveSpeed(at: start.addingTimeInterval(3)))
        let delayed = start.addingTimeInterval(5)
        track.ingest(fix(delayed), at: delayed.addingTimeInterval(4))
        XCTAssertNil(track.sample)
    }

    @MainActor
    func testGPSCoverageDistinguishesAStopFromMissingFixes() {
        let start = Date(timeIntervalSince1970: 100)
        var track = GPSRideTrack(start: start)
        for second in 0...30 {
            let time = start.addingTimeInterval(Double(second))
            track.ingest(fix(time, speed: 0), at: time)
        }
        let moving = start.addingTimeInterval(32)
        track.ingest(fix(moving, north: 10), at: moving)
        XCTAssertTrue(track.coversRide(ending: moving))
        XCTAssertEqual(track.miles * 1609.344, 10, accuracy: 0.1)
        let resumed = moving.addingTimeInterval(22)
        track.ingest(fix(resumed, north: 120), at: resumed)
        XCTAssertFalse(track.coversRide(ending: resumed))
        XCTAssertEqual(track.miles * 1609.344, 10, accuracy: 0.1)
        XCTAssertNotNil(track.liveSpeed(at: resumed))
    }

    func testGPSInterruptionClearsSpeedAndPreventsBridgingDistance() {
        let start = Date(timeIntervalSince1970: 200)
        var track = GPSRideTrack(start: start)
        track.ingest(fix(start), at: start)
        track.interrupt(at: start.addingTimeInterval(2))
        XCTAssertNil(track.sample)
        let resumed = start.addingTimeInterval(3)
        track.ingest(fix(start.addingTimeInterval(1)), at: resumed)
        XCTAssertNil(track.sample)
        track.ingest(fix(resumed, north: 12), at: resumed)
        XCTAssertNotNil(track.liveSpeed(at: resumed))
        XCTAssertFalse(track.reliable)
        XCTAssertEqual(track.miles, 0)
    }

    func testGPSCanRecoverFromBriefLocationUnknownWithoutLosingCoverage() {
        let start = Date(timeIntervalSince1970: 300)
        var track = GPSRideTrack(start: start)
        track.ingest(fix(start), at: start)
        track.waitForFix(at: start.addingTimeInterval(1))
        XCTAssertNil(track.sample)
        let resumed = start.addingTimeInterval(2)
        track.ingest(fix(resumed, north: 10), at: resumed)
        XCTAssertTrue(track.coversRide(ending: resumed))
        XCTAssertNotNil(track.liveSpeed(at: resumed))
    }

    func testGPSRequiresAuthorizationAndPreciseLocation() {
        for status in [CLAuthorizationStatus.denied, .notDetermined, .restricted] {
            XCTAssertNotNil(RideGPS.blockedReason(status, .fullAccuracy))
        }
        for status in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            XCTAssertNotNil(RideGPS.blockedReason(status, .reducedAccuracy))
            XCTAssertNil(RideGPS.blockedReason(status, .fullAccuracy))
        }
    }
}
