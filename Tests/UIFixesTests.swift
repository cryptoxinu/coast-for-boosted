import XCTest
@testable import Coast

/// UI and accessibility fixes: where rider messages go, the post-ride card, the rider's
/// reserve on the Watch, complication age and ride export.
final class UIFixesTests: XCTestCase {
    @MainActor
    private func session() throws -> (BoardSession, () -> Void) {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (BoardSession(defaults: store), { store.removePersistentDomain(forName: suite) })
    }

    private func ride(minutes: Double, spent: Int, interrupted: Bool = false) throws -> Ride {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var ride = try XCTUnwrap(Ride(board: .demo, source: "test", setup: Setup(parts: Parts(mm: 105, teeth: 68)), at: start))
        ride.ticks = ride.startTicks + 4000
        ride.end = start.addingTimeInterval(minutes * 60)
        ride.remaining = ride.initial - spent
        ride.interrupted = interrupted
        return ride
    }

    // MARK: Messages

    @MainActor
    func testRoutineMessagesAreNoticesNotAlerts() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.beginRide()
        XCTAssertNil(session.active)
        XCTAssertNil(session.message, "A start that can't happen yet isn't an alert")
        XCTAssertEqual(session.notice, "Waiting for battery and mileage readings. Try again.")
    }

    @MainActor
    func testPartialRideReasonGoesOnTheCardNotAnAlert() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.simulateConnection(board: .demo, id: UUID())
        session.beginRide()
        let id = try XCTUnwrap(session.active?.id)
        // The simulated link has no odometer characteristic, so the final reading is unavailable.
        session.requestBoundary(.finish)
        XCTAssertNil(session.active)
        XCTAssertNil(session.message)
        XCTAssertEqual(session.finished, FinishedRide(id: id, note: "No final mileage reading."))
        XCTAssertEqual(session.finished?.partialLine, "Partial ride. No final mileage reading.")
        XCTAssertEqual(session.prefs.rides.first?.id, id)
        XCTAssertTrue(try XCTUnwrap(session.prefs.rides.first).interrupted)
        session.beginRide()
        XCTAssertNil(session.finished, "A new ride replaces the card")
    }

    @MainActor
    func testFinishShowsTheRideCardInDemo() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.preview()
        session.beginRide()
        session.endRide()
        let finished = try XCTUnwrap(session.finished)
        XCTAssertEqual(finished.id, session.prefs.rides.first?.id)
        XCTAssertNil(finished.note)
        XCTAssertNil(session.message)
    }

    @MainActor
    func testReserveDuringARideIsABannerNotAnAlert() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.prefs.reserveAlerts = true
        session.prefs.reserve = 20
        var board = Snapshot.demo
        board.ingest(.battery, [12])
        session.simulateConnection(board: board, id: UUID())
        session.beginRide()
        XCTAssertNotNil(session.active)
        XCTAssertEqual(session.reserveWarning, 12)
        XCTAssertNil(session.message)
    }

    func testFinishedRideSummary() throws {
        let prefs = Preferences()
        let done = try ride(minutes: 18, spent: 9)
        XCTAssertEqual(FinishedRide.summary(done, prefs: prefs),
                       "\(prefs.number(done.miles, digits: 1)) mi · 18 min · 9% used")
        let partial = try ride(minutes: 65, spent: 9, interrupted: true)
        XCTAssertEqual(FinishedRide.summary(partial, prefs: prefs),
                       "\(prefs.number(partial.miles, digits: 1)) mi · 1 hr, 5 min", "A partial charge isn't shown")
        XCTAssertEqual(FinishedRide(id: UUID()).partialLine, "Partial ride. The connection ended early.")
    }

    // MARK: Watch reserve

    @MainActor
    func testWatchPacketCarriesTheRidersReserveAndOlderPacketsDecode() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.prefs.reserve = 25
        let packet = session.watchPacket(at: .now)
        XCTAssertEqual(packet.reserve, 25)
        let data = try JSONEncoder().encode(packet)
        XCTAssertEqual(try JSONDecoder().decode(WatchPacket.self, from: data), packet)
        // An iPhone that hasn't updated yet sends no reserve. The Watch falls back to 15%.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["reserve"] = nil
        let older = try JSONDecoder().decode(WatchPacket.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.reserve)
        XCTAssertEqual(WatchPacket.defaultReserve, 15)
    }

    func testComplicationUsesTheRidersReserveAndOldSummariesDecode() throws {
        let now = Date.now
        var packet = WatchPacket(sentAt: now, connected: true, recording: false, dashboard: WatchDashboard(), setup: "",
                                 readings: [.battery: WatchReading(value: "22", unit: "%", validUntil: now.addingTimeInterval(35))])
        packet.reserve = 25
        let summary = try XCTUnwrap(WatchComplication(readings: packet, settings: WatchDashboard()))
        XCTAssertEqual(summary.reserve, 25)
        XCTAssertTrue(summary.isLow, "22% is under the rider's 25% reserve")
        var older = summary
        older.reserve = nil
        XCTAssertFalse(older.isLow, "Without a reserve the fixed 15% applies")

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as? [String: Any])
        object["reserve"] = nil
        let saved = try JSONDecoder().decode(WatchComplication.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(saved.reserve)
        XCTAssertEqual(saved.battery, 22)

        var policy = ComplicationReloadPolicy()
        XCTAssertTrue(policy.shouldReload(older, at: now, foreground: false))
        XCTAssertTrue(policy.shouldReload(summary, at: now.addingTimeInterval(1), foreground: false),
                      "A new reserve changes the color, so it reloads")
    }

    func testComplicationShortAgeAndAgeSteps() {
        let asOf = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = WatchComplication(battery: 82, range: "6.8", odometer: nil, unit: "mi", asOf: asOf, riding: false,
                                        accent: .orange, focus: .battery)
        XCTAssertEqual(summary.shortAge(at: asOf.addingTimeInterval(60)), "now")
        XCTAssertEqual(summary.shortAge(at: asOf.addingTimeInterval(31 * 60)), "30m")
        XCTAssertEqual(summary.shortAge(at: asOf.addingTimeInterval(9 * 3600 + 100)), "9h")
        XCTAssertEqual(summary.shortAge(at: asOf.addingTimeInterval(3 * 86400)), "3d")
        let steps = summary.ageSteps(after: asOf)
        XCTAssertEqual(steps.first, asOf.addingTimeInterval(WatchComplication.staleAfter))
        XCTAssertEqual(steps, steps.sorted())
        XCTAssertEqual(steps.count, 1 + 23 + 7)
        XCTAssertTrue(summary.ageSteps(after: asOf.addingTimeInterval(8 * 86400)).isEmpty)
    }

    // MARK: Export

    func testRideExportCSVHasAHeaderAndOneRowPerRide() throws {
        let rides = [try ride(minutes: 18, spent: 9), try ride(minutes: 30, spent: 12, interrupted: true)]
        let lines = RideDataFile.csv(rides).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("date_utc,"))
        XCTAssertTrue(lines[2].hasSuffix(",true"))
        XCTAssertFalse(RideDataFile.csv(rides).contains("test"), "The board source isn't exported")
    }
}

/// Fixes on Board and in the Beams sheet.
final class RangeAndBeamsUITests: XCTestCase {
    /// Review S4: range stays under the ring and next to Speed, but VoiceOver hears it only from the Range metric.
    func testTheBatteryRingNeverSpeaksTheRange() {
        XCTAssertEqual(BatteryRing.spoken(percent: 82, charging: false, full: nil), "82 percent")
        XCTAssertEqual(BatteryRing.spoken(percent: 82, charging: true, full: "40 min"), "82 percent, charging, full in 40 min")
        XCTAssertEqual(BatteryRing.spoken(percent: nil, charging: false, full: nil), "Unavailable")
    }

    /// Review nit: "Rated" carries the unit like the estimate above it.
    func testRatedRangeHasItsUnit() {
        var prefs = Preferences()
        XCTAssertEqual(RangeMetric.rated(7.9, prefs: prefs), "Rated 7.9 mi")
        prefs.metric = true
        XCTAssertTrue(RangeMetric.rated(7.9, prefs: prefs).hasSuffix(" km"))
    }

    /// N2: "Automatic" only for lights and startup. Any byte a toggle can't show is shown as reported.
    func testBrakeBlinkNeverShowsAnUnsupportedValueAsAState() {
        XCTAssertTrue(Field.pattern.toggleShows(0) && Field.pattern.toggleShows(1))
        XCTAssertFalse(Field.pattern.toggleShows(2), "Blink has no automatic state")
        XCTAssertFalse(Field.pattern.toggleShows(3), "Not shown as off")
        XCTAssertTrue(Field.startup.toggleShows(2) && Field.lights.toggleShows(2))
        XCTAssertFalse(Field.startup.toggleShows(3))
        var board = Snapshot.demo
        board.ingest(.pattern, [2])
        XCTAssertEqual(board.display(.pattern), "Unknown (2)")
        board.ingest(.pattern, [3])
        XCTAssertEqual(board.display(.pattern), "Unknown (3)")
    }
}
