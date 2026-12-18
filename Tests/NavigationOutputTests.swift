import XCTest
@testable import Coast

/// The Watch packet, the Maps handoff and the words, through the same code the app runs.
final class NavigationOutputTests: XCTestCase {
    private let trip = UUID()

    private func nav(_ sequence: Int64, sent: Date, tap: String? = nil, ended: Bool = false, trip: UUID? = nil) -> Data {
        try! WatchNav(trip: trip ?? self.trip, sequence: sequence, sentAt: sent, validUntil: sent + 30, ended: ended, leg: .skate,
                      title: "Skate to Kent Ave", symbol: "arrow.turn.up.left", distance: "200 ft", text: "Turn left onto North St",
                      progress: 0.4, tap: tap.map { WatchNav.Tap(id: $0, kind: .turn) }).encoded()
    }

    // MARK: Watch packet

    func testTheWatchTapsOnceForAFreshCue() {
        var inbox = WatchNavInbox()
        let now = Grid.start
        XCTAssertNotNil(inbox.receive(nav(1, sent: now, tap: "1.1.approach"), now: now + 1))
        XCTAssertEqual(inbox.current?.text, "Turn left onto North St")
        XCTAssertNil(inbox.receive(nav(2, sent: now + 1, tap: "1.1.approach"), now: now + 2), "Same cue, no second tap")
        XCTAssertNotNil(inbox.receive(nav(3, sent: now + 3, tap: "1.1.now"), now: now + 3))
    }

    func testStaleOrOutOfOrderPacketsNeverTap() {
        var inbox = WatchNavInbox()
        let now = Grid.start
        XCTAssertNil(inbox.receive(nav(5, sent: now - 10, tap: "1.2.approach"), now: now), "Late: the turn has gone by")
        XCTAssertEqual(inbox.current?.sequence, 5, "Still shown, marked old by its time")
        XCTAssertNil(inbox.receive(nav(4, sent: now - 1, tap: "1.3.approach"), now: now), "Older sequence dropped")
        XCTAssertEqual(inbox.current?.sequence, 5)
        XCTAssertNil(inbox.receive(nav(6, sent: now + 60, tap: "1.4.approach"), now: now), "From the future")
        XCTAssertNil(inbox.receive(Data(repeating: 0x20, count: WatchNav.maximumBytes + 1), now: now))
        XCTAssertNil(inbox.receive(Data("{}".utf8), now: now))
        XCTAssertEqual(inbox.current?.sequence, 5)
    }

    func testAnEndedTripClearsTheWatchAndAnOldTripCantComeBack() {
        var inbox = WatchNavInbox()
        let now = Grid.start
        _ = inbox.receive(nav(1, sent: now), now: now)
        _ = inbox.receive(nav(2, sent: now + 1, ended: true), now: now + 1)
        XCTAssertNil(inbox.current)
        let next = UUID()
        _ = inbox.receive(nav(1, sent: now + 5, trip: next), now: now + 5)
        XCTAssertEqual(inbox.current?.trip, next)
        _ = inbox.receive(nav(9, sent: now + 2), now: now + 6)
        XCTAssertEqual(inbox.current?.trip, next, "A late packet from the earlier trip is ignored")
        XCTAssertNil(inbox.showing(at: now + 5 + WatchNav.forgetAfter), "Forgotten when the phone has gone quiet")
    }

    func testALatePacketCantBringBackAnEndedTrip() {
        var inbox = WatchNavInbox()
        let now = Grid.start
        _ = inbox.receive(nav(1, sent: now), now: now)
        _ = inbox.receive(nav(3, sent: now + 2, ended: true), now: now + 2)
        XCTAssertNil(inbox.receive(nav(2, sent: now + 1, tap: "1.1.now"), now: now + 3), "Delayed in transit, after End")
        XCTAssertNil(inbox.current)
    }

    /// RidesWatch M2: the Watch was out of reach when the trip ended, so the end only reaches it through the
    /// application context, which must say so rather than just drop the trip.
    func testATripEndedOutOfReachClearsTheWatchFromTheContext() throws {
        var inbox = WatchNavInbox()
        let now = Grid.start
        _ = inbox.receive(nav(1, sent: now, tap: "1.1.approach"), now: now)
        let ended = try JSONDecoder().decode(WatchNav.self, from: nav(40, sent: now + 600, ended: true))
        let entry = ended.contextEntry
        XCTAssertTrue(entry.ended, "The end stays in the context")
        XCTAssertNil(entry.tap)
        _ = inbox.receive(try entry.encoded(), now: now + 900)
        XCTAssertNil(inbox.showing(at: now + 900), "Instruments opens on its own pages, not the ended trip")
    }

    func testForgettingTheTripKeepsTheEndedOnes() {
        var inbox = WatchNavInbox()
        let now = Grid.start
        _ = inbox.receive(nav(1, sent: now), now: now)
        _ = inbox.receive(nav(3, sent: now + 2, ended: true), now: now + 2)
        inbox.forget()
        _ = inbox.receive(nav(2, sent: now + 1), now: now + 3)
        XCTAssertNil(inbox.current, "A packet of the ended trip, late in transit, can't bring it back")
    }

    func testANewerPacketVersionIsIgnoredByAnOlderWatch() throws {
        var packet = try JSONDecoder().decode(WatchNav.self, from: nav(1, sent: Grid.start))
        packet.version = WatchNav.version + 1
        var inbox = WatchNavInbox()
        XCTAssertNil(inbox.receive(try packet.encoded(), now: Grid.start))
        XCTAssertNil(inbox.current)
    }

    func testAnOldTurnGivesWayToCheckIPhone() throws {
        let packet = try JSONDecoder().decode(WatchNav.self, from: nav(1, sent: Grid.start))
        let fresh = packet.shown(at: Grid.start + 10)
        XCTAssertEqual(fresh.symbol, "arrow.turn.up.left")
        XCTAssertTrue(fresh.current)
        XCTAssertEqual(fresh.distance, "200 ft")
        XCTAssertEqual(fresh.text, "Turn left onto North St")
        let old = packet.shown(at: packet.validUntil + 1)
        XCTAssertEqual(old.symbol, "location.slash", "As the Live Activity does")
        XCTAssertFalse(old.current, "Drawn in white, not the accent")
        XCTAssertNil(old.distance)
        XCTAssertEqual(old.text, "Check iPhone", "The old instruction is never taken as current")
        XCTAssertNil(old.status, "Said once")
    }

    func testATrainLegKeepsItsWordsWhenOldButNotItsStopCount() throws {
        var packet = try JSONDecoder().decode(WatchNav.self, from: nav(1, sent: Grid.start))
        packet.leg = .transit
        packet.symbol = "tram.fill"
        packet.distance = nil
        packet.text = "Get off at 1 Av"
        packet.transit = .init(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: 2)
        XCTAssertEqual(packet.shown(at: Grid.start + 10).stopsLeft, 2)
        let underground = packet.shown(at: packet.validUntil + 600)
        XCTAssertEqual(underground.text, "Get off at 1 Av", "Nothing in it ages, so no Check iPhone underground")
        XCTAssertEqual(underground.symbol, "tram.fill")
        XCTAssertNil(underground.status)
        XCTAssertNil(underground.stopsLeft, "Counted from stops passed, so an old count is hidden")
    }

    func testALegWithoutADistanceKeepsItsWordsWhenOld() throws {
        var packet = try JSONDecoder().decode(WatchNav.self, from: nav(1, sent: Grid.start))
        packet.distance = nil
        packet.symbol = "map"
        packet.text = "Skate to Kent Ave"
        let old = packet.shown(at: packet.validUntil + 60)
        XCTAssertEqual(old.text, "Skate to Kent Ave")
        XCTAssertEqual(old.symbol, "map")
        XCTAssertNil(old.status)
    }

    func testAFullPacketFitsTheLimit() throws {
        var packet = try JSONDecoder().decode(WatchNav.self, from: nav(1, sent: Grid.start))
        packet.path = (0..<WatchNav.maximumPoints).map { WatchNav.Point(lat: 40.7 + Double($0) / 1e4, lon: -73.9) }
        packet.position = packet.path.first
        packet.transit = .init(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: 2)
        XCTAssertLessThan(try packet.encoded().count, WatchNav.maximumBytes)
    }

    // MARK: Maps handoff

    private func leg(walk: Bool = false) -> TripLeg {
        TripLeg.build(TripOption(id: "s", kind: .skate, draft: Itinerary(steps: [.move(
            TransitMove(from: Grid.spot(0, 0), to: Grid.spot(200, 100), toward: "", miles: 0.2, minutes: 1, walking: walk))],
            extraFares: 0)), destination: "Kent Ave")[0]
    }

    func testAppleMapsGetsStopsJustPastEachTurnInOrder() throws {
        let handoff = DirectionsHandoff(app: .apple, leg: leg(), route: Grid.routeA, along: 0, here: Grid.spot(0, 0), waypoints: true)
        XCTAssertEqual(handoff.mode, .cycling)
        XCTAssertEqual(handoff.via.count, 2)
        XCTAssertEqual(handoff.via[0].meters(to: Grid.spot(100, 25)), 0, accuracy: 1)
        XCTAssertEqual(handoff.via[1].meters(to: Grid.spot(125, 100)), 0, accuracy: 1)
        let items = try XCTUnwrap(URLComponents(url: handoff.appleURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.map(\.name), ["source", "destination", "waypoint", "waypoint", "mode"])
        XCTAssertEqual(items.last?.value, "cycling")
        XCTAssertEqual(handoff.appleURL.host(), "maps.apple.com")
        XCTAssertEqual(handoff.note, "Maps gets 2 stops on your route. Streets between may differ.")
    }

    func testOlderMapsSaysItMayPickOtherStreets() {
        let handoff = DirectionsHandoff(app: .apple, leg: leg(walk: true), route: Grid.routeA, along: 0, here: nil, waypoints: false)
        XCTAssertEqual(handoff.note, "Maps picks its own streets. They may differ from your route.")
        XCTAssertEqual(handoff.mode, .walking)
    }

    func testMidLegOnlyTurnsAheadBecomeStops() {
        let handoff = DirectionsHandoff(app: .apple, leg: leg(), route: Grid.routeA, along: 120, here: Grid.spot(100, 20), waypoints: true)
        XCTAssertEqual(handoff.via.count, 1)
        XCTAssertEqual(handoff.from, Grid.spot(100, 20))
    }

    func testGoogleMapsGetsWaypointsWithBicyclingMode() throws {
        let handoff = DirectionsHandoff(app: .google, leg: leg(), route: Grid.routeA, along: 0, here: nil, waypoints: false)
        let parts = try XCTUnwrap(URLComponents(url: handoff.googleURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.host, "www.google.com")
        XCTAssertEqual(parts.queryItems?.map(\.name), ["api", "destination", "travelmode", "waypoints"])
        XCTAssertEqual(parts.queryItems?.first { $0.name == "travelmode" }?.value, "bicycling")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "waypoints" }?.value?.split(separator: "|").count, 2)
        XCTAssertEqual(handoff.note, "Google Maps gets 2 stops on your route. Streets between may differ.")
    }

    func testATransitLegOpensItsOwnStationsWithoutStops() throws {
        let stop = { (name: String, east: Double) in TransitStop(index: 0, id: name, name: name, spot: Grid.spot(east, 0), accessible: true, bus: false) }
        let ride = TransitRide(route: "L", toward: "8 Av", from: stop("Bedford Av", 0), to: stop("1 Av", 1000), path: [],
                               scheduledWait: 3, scheduled: 6, wait: 3, minutes: 6)
        let option = TripOption(id: "t", kind: .transit, draft: Itinerary(steps: [.ride(ride)], extraFares: 0))
        let handoff = DirectionsHandoff(app: .google, leg: TripLeg.build(option, destination: "Kent Ave")[0], route: nil, along: nil,
                                        here: Grid.spot(5, 5), waypoints: true)
        XCTAssertEqual(handoff.mode, .transit)
        XCTAssertEqual(handoff.from, Grid.spot(0, 0))
        XCTAssertTrue(handoff.via.isEmpty)
        XCTAssertNil(URLComponents(url: handoff.googleURL, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "waypoints" })
        XCTAssertEqual(handoff.note, "Check the line and stops in Maps.")
    }

    // MARK: Words

    func testDistancesRoundTheWayANavigatorSaysThem() {
        XCTAssertEqual(TurnWords.distance(61, metric: false), "200 ft")
        XCTAssertEqual(TurnWords.distance(9, metric: false), "30 ft")
        XCTAssertEqual(TurnWords.distance(483, metric: false), "0.3 mi")
        XCTAssertEqual(TurnWords.distance(1609, metric: false), "1 mi")
        XCTAssertEqual(TurnWords.distance(142, metric: true), "150 m")
        XCTAssertEqual(TurnWords.distance(1234, metric: true), "1.2 km")
        XCTAssertEqual(TurnWords.spoken(1609, metric: false), "1 mile")
        XCTAssertEqual(TurnWords.approach("Turn left onto Kent Ave", meters: 61, metric: false), "In 200 feet, turn left onto Kent Ave")
    }
}
