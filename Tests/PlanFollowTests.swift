import XCTest
@testable import Coast

/// Apple's answers with their turns, as `AppleRoutes` hands them over. Between `start` and `end` cycling gets the set
/// routes in order; every other leg gets a straight route of its own. Records each request's walking flag.
private final class TurnRoutes: RouteSource, @unchecked Sendable {
    private let lock = NSLock()
    private var cycling: [PlannedRoute]
    /// Apple's pedestrian answer between `start` and `end`. Nil fails, as a throttled or unreachable MapKit does.
    private let walk: PlannedRoute?
    private var asked: [Bool] = []
    private let start: Spot, end: Spot

    init(_ cycling: [PlannedRoute] = [], walk: PlannedRoute? = planned(footRoute), start: Spot = Grid.spot(0, 0), end: Spot = Grid.spot(200, 100)) {
        self.cycling = cycling
        self.walk = walk
        self.start = start
        self.end = end
    }

    var requests: [Bool] { lock.withLock { asked } }
    func answer(_ routes: [PlannedRoute]) { lock.withLock { cycling = routes } }

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
        let set = lock.withLock {
            asked.append(walking)
            return cycling
        }
        if !walking, from == start, to == end, !set.isEmpty { return set }
        if walking, from == start, to == end {
            guard let walk else { throw PlanFailure.noRoute }
            return [walk]
        }
        let route = FrozenRoute(path: [from, to],
                                steps: [FrozenStep(instructions: "", notice: nil, meters: from.meters(to: to), path: [from, to]),
                                        FrozenStep(instructions: "Arrive at the destination", notice: nil, meters: 0, path: [to])],
                                mode: walking ? .walking : .cycling, meters: from.meters(to: to), notices: [])
        return [planned(route)]
    }

    func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.noRoute }
}

/// Apple on foot between the Grid's start and end: north on a footpath, then along Wythe Ave. Not a street either
/// cycling route uses, so a walk that spoke a cycling turn would show here.
private let footRoute = FrozenRoute(
    path: Grid.path([(0, 0), (0, 100), (200, 100)]),
    steps: [
        FrozenStep(instructions: "", notice: nil, meters: 100, path: Grid.path([(0, 0), (0, 100)])),
        FrozenStep(instructions: "Turn right onto Wythe Ave", notice: nil, meters: 200, path: Grid.path([(0, 100), (200, 100)])),
        FrozenStep(instructions: "Arrive at the destination", notice: nil, meters: 0, path: Grid.path([(200, 100)])),
    ],
    mode: .walking, meters: 300, notices: [])

private func planned(_ route: FrozenRoute, miles: Double? = nil) -> PlannedRoute {
    PlannedRoute(path: route.path, miles: miles ?? route.miles, notices: route.notices, walking: route.walking, frozen: route)
}

private struct NoWeather: ForecastSource {
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) { throw URLError(.notConnectedToInternet) }
}

/// The route the rider accepts in Plan is the one Coast follows: Apple's turns are kept from the plan's own
/// request, for the route the rider picked, through ranking and new plans.
@MainActor
final class PlanFollowTests: XCTestCase {
    private let start = Grid.spot(0, 0), end = Grid.spot(200, 100)
    private let noData = PlanData(streets: nil, terrain: nil, transit: nil, subwayExpired: false, busExpired: false)

    private func planner(_ routes: TurnRoutes) -> TripPlanner {
        TripPlanner(routes: routes, forecast: NoWeather(), live: NoLiveTimes(), now: { Grid.start })
    }

    private func session() throws -> (TripSession, FollowRides) {
        let (trips, rides, _) = try watched()
        return (trips, rides)
    }

    private func watched() throws -> (TripSession, FollowRides, FakeWatch) {
        let watch = FakeWatch()
        let suite = "plan-follow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: defaults),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: watch,
                                store: TripStore(url: folder.appending(path: "trip.json")), defaults: defaults, clock: { Grid.start })
        return (trips, FollowRides(), watch)
    }

    /// Apple's first route is the long way round. Coast picks the second, and that is the route followed; the first
    /// stays one tap away and is followed when picked. Walk follows Apple's own walking route, from a second request:
    /// a cycling route's turns are never spoken on foot.
    func testThePickedRouteIsFollowedNotApplesFirst() async throws {
        let long = planned(Grid.routeB, miles: 2), short = planned(Grid.routeA)
        let routes = TurnRoutes([long, short])
        let plan = try await planner(routes).plan(from: start, to: end, rider: PlanRider(), data: noData, at: Grid.start)

        let skate = try XCTUnwrap(plan.options.first { $0.id == "skate" })
        let other = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
        let walk = try XCTUnwrap(plan.options.first { $0.kind == .walk })
        XCTAssertEqual(skate.followRoutes, [0: Grid.routeA], "Coast's pick, Apple's second route")
        XCTAssertEqual(other.followRoutes, [0: Grid.routeB])
        XCTAssertEqual(walk.followRoutes[0], footRoute, "Walk follows Apple's walking route, not the skate's streets")
        XCTAssertEqual(walk.paths.map(\.spots), [footRoute.path], "The map draws the walking route")
        XCTAssertEqual(walk.walkMiles, footRoute.miles, accuracy: 0.0001)
        XCTAssertEqual(routes.requests, [false, true], "One cycling request and one walking request")

        for (option, route) in [(skate, Grid.routeA), (other, Grid.routeB)] {
            let (trips, rides) = try session()
            let guide = TripGuide(option: option, alternatives: [], destination: "Kent Ave", live: LiveTransit(), control: rides,
                                  source: NoLiveTimes(), clock: { Grid.start })
            trips.start(guide, routes: option.followRoutes, navigator: .coast)
            XCTAssertEqual(trips.followed, route)
            XCTAssertNotNil(trips.follower)
            XCTAssertNotEqual(trips.status, "Street directions unavailable")
            XCTAssertEqual(rides.boundaries, [.start], "A skate-only trip records through the ride boundary")
        }

        let (trips, rides, watch) = try watched()
        let guide = TripGuide(option: walk, alternatives: [], destination: "Kent Ave", live: LiveTransit(), control: rides,
                              source: NoLiveTimes(), clock: { Grid.start })
        XCTAssertEqual(trips.choices(guide, routes: walk.followRoutes, opener: FakeOpener()).maps.mode, .walking, "Maps on foot too")
        trips.start(guide, routes: walk.followRoutes, navigator: .coast)
        XCTAssertEqual(trips.followed, footRoute)
        XCTAssertEqual(trips.follower?.cues.map(\.turn), [.right, .arrive], "Apple's walking turns")
        let spoken = (trips.follower?.cues ?? []).map(\.text).joined(separator: " ")
        XCTAssertFalse(spoken.contains("North St"), "No cycling turn on foot: \(spoken)")
        // Two fixes on the footpath north of the start join the line: the Watch draws it around the rider.
        trips.ingest([TripFix(spot: Grid.spot(0, 15), accuracy: 5, time: Grid.start.addingTimeInterval(-4)),
                      TripFix(spot: Grid.spot(0, 25), accuracy: 5, time: Grid.start.addingTimeInterval(-1))])
        let shown = watch.sent.last.map { nav in nav.path.map { Spot(lat: $0.lat, lon: $0.lon) } } ?? []
        XCTAssertFalse(shown.isEmpty, "The Watch has the line")
        XCTAssertTrue(shown.allSatisfy { $0.meters(toPath: footRoute.path) < 5 },
                      "The Watch draws the walking route")
        XCTAssertTrue(rides.boundaries.isEmpty, "A walk records nothing")
    }

    /// When Apple's only answer for the skate was already its walking fallback, Walk reuses it: no second request.
    func testWalkReusesAVerifiedWalkingFallback() async throws {
        let fallback = FrozenRoute(path: footRoute.path, steps: footRoute.steps, mode: .walkingFallback, meters: 300, notices: [])
        let routes = TurnRoutes([planned(fallback)])
        let plan = try await planner(routes).plan(from: start, to: end, rider: PlanRider(), data: noData, at: Grid.start)
        let walk = try XCTUnwrap(plan.options.first { $0.kind == .walk })
        XCTAssertEqual(walk.followRoutes[0]?.steps, footRoute.steps)
        XCTAssertEqual(walk.followRoutes[0]?.mode, .walking)
        XCTAssertEqual(routes.requests, [false], "Apple already walked it")
    }

    /// No walking route (Apple throttling, offline or none): Walk stays, as an estimate, with no turns to speak.
    func testWalkWithoutAWalkingRouteIsAnEstimateWithoutTurns() async throws {
        let routes = TurnRoutes([planned(Grid.routeA)], walk: nil)
        let plan = try await planner(routes).plan(from: start, to: end, rider: PlanRider(), data: noData, at: Grid.start)
        let walk = try XCTUnwrap(plan.options.first { $0.kind == .walk })
        XCTAssertTrue(walk.followRoutes.isEmpty, "No cycling turns stand in for walking ones")
        XCTAssertEqual(walk.routeNote, TripPlanner.walkEstimate)
        XCTAssertEqual(walk.paths.first?.spots, [start, end], "A straight line, not the skate's streets drawn as the walk")
        XCTAssertGreaterThan(walk.minutes, 0)
        XCTAssertEqual(walk.itinerary.moves.first?.unverified, true)
    }

    /// The same streets planned again from a few meters on: a new first point, the same turns.
    private func moved(_ route: FrozenRoute) -> FrozenRoute {
        let first = Spot(lat: route.path[0].lat - 0.0001, lon: route.path[0].lon)
        var steps = route.steps
        steps[0] = FrozenStep(instructions: steps[0].instructions, notice: nil, meters: steps[0].meters + 11, path: [first] + steps[0].path.dropFirst())
        return FrozenRoute(path: [first] + route.path.dropFirst(), steps: steps, mode: route.mode, meters: route.meters + 11, notices: [])
    }

    /// The rider picks the other route; a new plan from a few steps on swaps which one Coast prefers. The pick stays
    /// on the same streets.
    func testThePickedRouteHoldsThroughANewPlan() async throws {
        let routes = TurnRoutes([planned(Grid.routeA, miles: 2), planned(Grid.routeB)])
        let suite = "plan-follow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = PlanModel(planner: planner(routes), defaults: defaults)
        model.start(from: PlanPlace(name: "Bedford Av", spot: start))
        model.go(to: PlanPlace(name: "Kent Ave", spot: end))
        XCTAssertEqual(model.phase, .planning)
        model.replan(model.rider)
        try await settle { model.phase == .ready }

        model.selected = TripOption.alternateSkate
        XCTAssertEqual(model.option?.followRoutes, [0: Grid.routeA])

        // Apple's answer changes: now route A is the quicker one, and Coast's pick.
        routes.answer([planned(moved(Grid.routeB), miles: 2), planned(moved(Grid.routeA))])
        model.replan(model.rider)
        try await settle { model.plan?.options.first { $0.id == "skate" }?.followRoutes == [0: moved(Grid.routeA)] }
        XCTAssertEqual(model.option?.followRoutes, [0: moved(Grid.routeA)], "Still the streets the rider picked")
        XCTAssertEqual(model.selected, "skate")
    }

    /// A mixed trip: every street leg Apple routed carries its turns, walks as walking and skates as cycling.
    func testEveryStreetLegOfATransitTripHasItsTurns() async throws {
        let bedford = Spot(lat: 40.7177, lon: -73.9571), unionSquare = Spot(lat: 40.7359, lon: -73.9911)
        let routes = TurnRoutes()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12)))
        let plan = try await planner(routes).plan(from: bedford, to: unionSquare, rider: PlanRider(), data: await PlanData.load(), at: noon)
        let transit = plan.options.filter { $0.kind == .transit }
        XCTAssertFalse(transit.isEmpty, "The bundled timetable has trains between them")
        for option in transit {
            let routes = option.followRoutes
            for leg in TripLeg.build(option, destination: "Union Sq") where leg.needsStreetRoute {
                let route = try XCTUnwrap(routes[leg.id], "\(option.id) leg \(leg.id)")
                XCTAssertEqual(route.mode, leg.kind == .walk ? .walking : .cycling)
            }
        }
    }

    private func settle(_ done: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(20)
        while !done(), Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "Timed out")
    }
}
