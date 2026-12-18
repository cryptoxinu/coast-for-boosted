import XCTest
@testable import Coast

/// UI and accessibility fixes: where rider messages go, the post-ride card, the rider's
/// reserve on the Watch, complication age and ride export.
final class UIFixesTests: XCTestCase {
    /// Release 20 lifecycle L1: following a trip keeps location on, also in the background, so Garage's note names it.
    func testGarageLocationNoteNamesTripFollowing() {
        for use in ["during rides", "while you follow a trip", "when you plan one", "Routes stay on this iPhone"] {
            XCTAssertTrue(Garage.locationNote.contains(use), use)
        }
    }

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

    // MARK: Trip promises (delta audit R1)

    private func move(walking: Bool, routed: Bool, east: Double = 1000) -> TransitStep {
        var move = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(east, 0), toward: "Bedford Av", miles: east / 1400, minutes: 5,
                               walking: walking)
        move.route = routed ? Grid.routeA : nil
        return .move(move)
    }
    private func lTrain() -> TransitStep {
        let stop = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: Grid.spot(1000, 0), accessible: true, bus: false)
        return .ride(TransitRide(route: "L", toward: "8 Av", from: stop, to: stop, path: [], scheduledWait: 3, scheduled: 6, wait: 3, minutes: 6))
    }
    private func option(_ kind: TripOption.Kind, _ steps: [TransitStep]) -> TripOption {
        TripOption(id: "x", kind: kind, draft: Itinerary(steps: steps, extraFares: 0))
    }

    /// Start promises turns only when every street stretch has a route, and recording only when the board can record.
    /// Otherwise it is a trip overview that says how many stretches are estimates.
    func testStartPromisesTurnsAndRecordingOnlyWhenTheTripHasThem() {
        let routed = option(.transit, [move(walking: false, routed: true), lTrain(), move(walking: true, routed: true)])
        XCTAssertEqual(PlanView.startHint(routed, recording: true), "Shows each step, with turns on the streets. Records the skating.")
        XCTAssertEqual(PlanView.startHint(routed, recording: false),
                       "Shows each step, with turns on the streets. The board isn’t connected, so the skating won’t record.")
        let guessed = option(.transit, [move(walking: false, routed: false), lTrain(), move(walking: true, routed: false)])
        XCTAssertEqual(PlanView.startHint(guessed, recording: true), "Opens a trip overview. 2 stretches are estimated, without turns. Records the skating.")
        let shortWalks = option(.transit, [move(walking: true, routed: false, east: 40), lTrain(), move(walking: true, routed: false, east: 40)])
        XCTAssertEqual(PlanView.startHint(shortWalks, recording: false), "Shows each step.", "A few steps to the station need no turns")
        XCTAssertEqual(PlanView.startHint(option(.walk, [move(walking: true, routed: false)]), recording: true),
                       "Opens a trip overview. One stretch is estimated, without turns.")
        XCTAssertEqual(PlanView.startHint(option(.skate, [move(walking: false, routed: true)]), recording: true), "Shows each turn. Records the skating.")

        guard case .move(let estimate) = move(walking: true, routed: false), case .move(let street) = move(walking: true, routed: true),
              case .move(let short) = move(walking: true, routed: false, east: 40) else { return XCTFail() }
        XCTAssertTrue(estimate.straightGuess, "Marked as estimated in the card's steps")
        XCTAssertFalse(street.straightGuess)
        XCTAssertFalse(short.straightGuess)
    }

    /// The guide's MTA line is for trips with a train or bus, and names the timetable, not averages.
    func testTheMTAFooterIsOnlyForTransitTrips() {
        guard case .ride(let train) = lTrain() else { return XCTFail() }
        let bus = TransitRide(route: "B62", toward: "Downtown", from: TransitStop(index: 0, id: "1", name: "A", spot: Grid.spot(0, 0), accessible: true, bus: true),
                          to: train.to, path: [], scheduledWait: 3, scheduled: 6, wait: 3, minutes: 6)
        XCTAssertNil(TripGuideView.timesFooter([], live: true), "A skate-only trip has no MTA times")
        XCTAssertEqual(TripGuideView.timesFooter([train], live: false), "Times are from the MTA timetable, not live.")
        XCTAssertEqual(TripGuideView.timesFooter([bus], live: true), "Bus times are MTA data passed on by Coast’s server and can lag behind.")
        XCTAssertEqual(TripGuideView.timesFooter([train, bus], live: true), "Times are MTA data passed on by Coast’s server and can lag behind.")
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

/// Release 20 screen fixes, lane F2: Plan copy, icons and the Apple Maps handoff.
@MainActor
final class Release20ScreenTests: XCTestCase {
    private let here = PlanPlace(name: "My location", spot: Spot(lat: 40.7146, lon: -73.9681), isHere: true)
    private let typed = PlanPlace(name: "Domino Park", spot: Spot(lat: 40.7146, lon: -73.9681))
    private let park = PlanPlace(name: "Bryant Park", spot: Spot(lat: 40.7536, lon: -73.9832))

    private func apple(_ minutes: Double) -> TripOption { TripOption(id: "apple", kind: .apple, fixedMinutes: minutes) }
    private func skate(_ minutes: Double) -> TripOption {
        TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(TransitMove(
            from: typed.spot, to: park.spot, toward: "", miles: 2, minutes: minutes))], extraFares: 0))
    }

    // MARK: H2, one icon per meaning

    func testCoastStartsAndMapsHandoffsEachHaveOneIcon() {
        XCTAssertEqual(PlanView.actionIcon(maps: false), "location.north.fill")
        XCTAssertEqual(PlanView.actionIcon(maps: true), "map.fill")
        XCTAssertTrue(PlanMaps.opens(apple(32), blocked: false))
        XCTAssertTrue(PlanMaps.opens(skate(38), blocked: true))
        XCTAssertFalse(PlanMaps.opens(skate(38), blocked: false))
        XCTAssertEqual(PlanMaps.button, "Open Maps")
        // VoiceOver hears where the tap goes, and which card it belongs to.
        XCTAssertEqual(PlanMaps.label(apple(32)), "Open Apple Maps, transit 32 min")
        XCTAssertEqual(PlanMaps.label(skate(38)), "Open Apple Maps, cycling \(Int(skate(38).minutes.rounded())) min")
    }

    // MARK: H4 / S20, Apple's transit card

    func testAppleCardCopySaysWhatTheTapDoes() {
        let card = apple(32)
        XCTAssertEqual(PlanMaps.footnote(card), "Opens Apple Maps with transit directions.")
        XCTAssertEqual(PlanMaps.summary, "Opens in Apple Maps")
        XCTAssertEqual(PlanMaps.label(card), "Open Apple Maps, transit 32 min")
        XCTAssertEqual(PlanMaps.hint(card), "Opens Apple Maps with transit directions.")
        let blocked = skate(38)
        XCTAssertEqual(PlanMaps.footnote(blocked), "Opens Apple Maps with cycling directions.")
        XCTAssertEqual(PlanMaps.label(blocked), "Open Apple Maps, cycling \(Int(blocked.minutes.rounded())) min")
        XCTAssertEqual(PlanMaps.hint(blocked), "Opens Apple Maps with cycling directions.")
        XCTAssertEqual(PlanMaps.failure, "Couldn’t open Apple Maps. Check that Maps is installed.")
        // One name for the failure everywhere (request audit, blocker 9).
        XCTAssertEqual(TripMaps.openFailure, "Couldn’t open Apple Maps.")
        XCTAssertTrue(PlanMaps.failure.hasPrefix(TripMaps.openFailure))
    }

    func testAppleCardOpensFromWhereTheRiderIsOrTheTypedStart() {
        let maps = FakePlanMaps(), handoff = PlanHandoff(opener: maps)
        handoff.open(apple(32), from: here, to: park)
        handoff.open(apple(32), from: typed, to: park)
        handoff.open(skate(38), from: typed, to: park)
        XCTAssertEqual(maps.opened, [PlanMapsRequest(from: nil, to: park, mode: .transit),
                                     PlanMapsRequest(from: typed, to: park, mode: .transit),
                                     PlanMapsRequest(from: typed, to: park, mode: .cycling)])
        XCTAssertNil(handoff.problem, "Maps opened every time")
    }

    func testMapsThatDoesNotOpenIsSaidUntilTheSelectionChanges() {
        let maps = FakePlanMaps(), handoff = PlanHandoff(opener: maps)
        maps.succeeds = false
        handoff.open(apple(32), from: here, to: park)
        XCTAssertEqual(handoff.problem, "apple")
        XCTAssertEqual(handoff.failures, 1, "One error haptic")
        handoff.selected("apple")
        XCTAssertEqual(handoff.problem, "apple", "The same card keeps its note")
        handoff.selected("skate")
        XCTAssertNil(handoff.problem)
        maps.succeeds = true
        handoff.open(apple(32), from: here, to: park)
        XCTAssertNil(handoff.problem)
        XCTAssertEqual(handoff.failures, 1)
    }

    /// The card stays when Apple's time is unknown, named and tappable, without minutes.
    func testAppleCardWithoutATimeIsStillNamedAndTappable() {
        let unknown = apple(0)
        XCTAssertFalse(unknown.timeKnown)
        XCTAssertEqual(PlanMaps.name(unknown), "Transit in Apple Maps")
        XCTAssertEqual(PlanMaps.label(unknown), "Open Apple Maps, transit")
        XCTAssertNil(PlanMaps.arrival(unknown, from: .now))
        XCTAssertTrue(PlanMaps.opens(unknown, blocked: false))
        // Apple's arrival counts from when MapKit was asked (delta audit R1).
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var known = apple(32)
        known.fixedAt = now
        XCTAssertTrue(known.timeKnown)
        XCTAssertEqual(PlanMaps.name(known), "Transit")
        XCTAssertEqual(PlanMaps.arrival(known, from: now),
                       "Arrive \(now.addingTimeInterval(32 * 60).formatted(date: .omitted, time: .shortened))")
    }

    // MARK: H3, range kept, not battery health

    func testRangeKeptIsNotCalledBatteryHealth() {
        XCTAssertEqual(BatteryView.keptTitle, "Range kept")
        XCTAssertEqual(BatteryLog.footer, "Coast can’t read cell voltages. Enter them from another tool.")
        XCTAssertFalse(BatteryLog.footer.contains("health"))
    }

    // MARK: M4 and M5, range setup on Battery & range

    func testBatteryAndRangeCopy() {
        XCTAssertEqual(BatteryView.footer(reserve: 15),
                       "Learns from your rides. Rated is Boosted’s original figure for stock wheels. Both stop at your 15% reserve.")
        let estimate = RangeEstimate(miles: 8, low: 7, high: 9, full: 12, rated: 12, ratedLeft: 8, rides: 4, trips: 11,
                                     confidence: .precise, learned: nil)
        XCTAssertEqual(BatteryView.learnedTitle, "Learned from")
        XCTAssertEqual(BatteryView.calibration(estimate), "4 rides, 11 trips · Precise")
        let none = RangeEstimate(miles: 8, low: 7, high: 9, full: 12, rated: 12, ratedLeft: 8, rides: 0, trips: 0,
                                 confidence: .learning, learned: nil)
        XCTAssertEqual(BatteryView.calibration(none), "Not yet")
        XCTAssertEqual(BatteryView.startingRange("12.5", unit: "mi", mode: "Expert", automatic: true), "≈12.5 mi in Expert (automatic)")
        XCTAssertEqual(BatteryView.startingRange("11", unit: "mi", mode: "Pro", automatic: false), "11 mi in Pro")
        XCTAssertEqual(BatteryView.reserveTitle(15), "Reserve, 15%")
    }

    // MARK: M3 and the Plan LOWs, copy

    func testPlanCopyNamesWhatItMeans() {
        let road = RoadScore(RouteQuality(painted: 1), miles: 2)
        XCTAssertEqual(RoadBadge.text(road), "Pavement \(road.value) \(road.grade.rawValue)", "Named, beside “Safety 61 Mixed”")
        XCTAssertEqual(PlanView.paused, "Arrival battery paused after a mode change or signal gap.")
        // Live times cover buses too.
        XCTAssertEqual(PlanView.liveCredit, "Subway and bus times from the MTA, via Coast. May lag.")
        XCTAssertEqual(PlanView.wayBack("from 6 PM"), "Rain from 6 PM. The way back may be wet.")
        XCTAssertEqual(PlanView.legendFooter, "Street data from NYC DOT and USGS. Subway and bus times from the MTA.")
        XCTAssertEqual(PlanView.settingsTitle, "Open Settings")
    }

    // MARK: M2, arrival in words

    /// One wording per state, each with a word, so tight and short never rest on colour alone.
    func testArrivalStatesHaveOneWordingAndAWord() {
        let fine = Arrival(charge: 80, usage: TripUsage(percent: 30, spread: 0.05), reserve: 15)
        let tight = Arrival(charge: 50, usage: TripUsage(percent: 30, spread: 0.3), reserve: 15)
        let short = Arrival(charge: 20, usage: TripUsage(percent: 10, spread: 0), reserve: 15)
        XCTAssertEqual([fine.reach, tight.reach, short.reach], [.ok, .tight, .short])
        XCTAssertEqual(fine.label, "\(fine.middle)%")
        XCTAssertEqual(tight.label, "\(tight.middle)% · tight")
        XCTAssertEqual(short.label, "Below reserve")
        XCTAssertEqual(fine.caption, "on arrival, ±\(fine.margin)")
        XCTAssertEqual(tight.caption, "on arrival, tight")
        XCTAssertEqual(short.caption, "below reserve")
        XCTAssertEqual(fine.spoken, "arrive with \(fine.middle) percent")
        XCTAssertEqual(tight.spoken, "arrive with \(tight.middle) percent, tight")
        XCTAssertEqual(short.spoken, "below reserve")
    }

    /// Rides L2: the widget and the complication name the controller's count as Board and the Watch do.
    func testTheStockOdometerHasOneName() {
        XCTAssertEqual(WatchMetric.odometer.title, "Stock odometer")
        XCTAssertEqual(WidgetMetric.odometer.title, WatchMetric.odometer.title)
        XCTAssertEqual(WatchComplicationFocus.odometer.title, WatchMetric.odometer.title)
    }

    /// Rides L3: the typical miss is in points of battery, and only planned trips are checked.
    func testTripAccuracySaysBatteryPointsFromPlannedTrips() {
        func check(_ used: Int) -> TripCheck { TripCheck(expected: 10, used: used, board: "B") }
        XCTAssertNil(PlanView.tripAccuracy([check(12), check(11)]), "Too few trips")
        XCTAssertEqual(PlanView.tripAccuracy([check(12), check(11), check(13)]),
                       "Your last 3 planned trips usually arrived within 2% battery of the estimate.")
        XCTAssertEqual(PlanView.tripAccuracy(Array(repeating: check(11), count: 14)),
                       "Your last 10 planned trips usually arrived within 1% battery of the estimate.")
    }

    /// A Coast transit card's Maps button opens the same
    /// door-to-door transit handoff as Apple's card, with no chooser. It replaces F2's station-to-station part, which
    /// left the rider to find their own way to the first station in Maps.
    func testTheTransitButtonOpensDoorToDoor() throws {
        let bedford = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: typed.spot, accessible: true, bus: false)
        let union = TransitStop(index: 1, id: "L03", name: "14 St-Union Sq", spot: park.spot, accessible: true, bus: false)
        let ride = TransitRide(route: "L", toward: "8 Av", from: bedford, to: union, path: [typed.spot, park.spot],
                               scheduledWait: 3, scheduled: 9, wait: 3, minutes: 9)
        let option = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(ride)], extraFares: 0))
        let maps = FakePlanMaps(), handoff = PlanHandoff(opener: maps)
        handoff.openTransit(option, from: here, to: park)
        handoff.openTransit(option, from: typed, to: park)
        XCTAssertEqual(maps.opened, [PlanMapsRequest(from: nil, to: park, mode: .transit), PlanMapsRequest(from: typed, to: park, mode: .transit)])
        maps.succeeds = false
        handoff.openTransit(option, from: here, to: park)
        XCTAssertEqual(handoff.problem, "L", "Said on the card that asked")
        XCTAssertEqual(PlanView.transitHint, PlanMaps.footnote(TripOption(id: "apple", kind: .apple)))
    }
}

@MainActor
final class FakePlanMaps: PlanMapsOpening {
    var succeeds = true
    private(set) var opened: [PlanMapsRequest] = []
    func open(_ request: PlanMapsRequest) -> Bool {
        opened.append(request)
        return succeeds
    }
}
