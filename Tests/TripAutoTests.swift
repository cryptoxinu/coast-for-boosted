import XCTest
@testable import Coast

/// Haptics and notifications a trip end gives, in order.
@MainActor
final class FakeAlerts: TripAlerting {
    private(set) var haptics: [Bool] = []
    private(set) var notes: [String] = []
    func haptic(success: Bool) { haptics.append(success) }
    func notify(_ body: String) { notes.append(body) }
}

/// What the plan's promise is told.
@MainActor
final class FakePromises: TripPromising {
    private(set) var closed: [Bool] = []
    private(set) var reroutes = 0
    /// Each reroute's skate leg and new way, nil for a walk.
    private(set) var ways: [(leg: Int, way: LegReroute)?] = []
    func bind(ride: UUID, option: String, leg: Int, trip: UUID) {}
    func switched(trip: UUID) {}
    func closed(trip: UUID, arrived: Bool) { closed.append(arrived) }
    func rerouted(trip: UUID, skating: (leg: Int, way: LegReroute)?) {
        reroutes += 1
        ways.append(skating)
    }
    func arrival(riding ride: Ride) -> Arrival? { nil }
}

/// Apple Maps for reroutes: from where the rider is, straight along their street to the destination's latitude, then
/// a left onto Kent Ave to the end. Counts requests; fails while `failure` is set.
final class FakeReroutes: FollowRouteSource, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [Spot] = []
    private var failing: PlanFailure?
    private var longer = 0.0
    private var drawn: (@Sendable (Spot, Spot) -> [[Spot]])?
    /// Apple's alternates from here, when a test draws them: each a path, first is Apple's first.
    var answers: (@Sendable (Spot, Spot) -> [[Spot]])? {
        get { lock.withLock { drawn } }
        set { lock.withLock { drawn = newValue } }
    }
    /// Meters the new route adds over the straight way.
    var extra: Double {
        get { lock.withLock { longer } }
        set { lock.withLock { longer = newValue } }
    }
    var requests: [Spot] { lock.withLock { asked } }
    var failure: PlanFailure? {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute] {
        let (failure, extra, drawn): (PlanFailure?, Double, (@Sendable (Spot, Spot) -> [[Spot]])?) = lock.withLock {
            asked.append(from)
            return (failing, longer, self.drawn)
        }
        if let failure { throw failure }
        if let drawn {
            return drawn(from, to).map { path in
                let meters = zip(path, path.dropFirst()).reduce(0) { $0 + $1.0.meters(to: $1.1) }
                return FrozenRoute(path: path, steps: [FrozenStep(instructions: "", notice: nil, meters: meters, path: path),
                                                       FrozenStep(instructions: "Arrive at North St", notice: nil, meters: 0, path: [to])],
                                   mode: walking ? .walking : .cycling, meters: meters, notices: [])
            }
        }
        let corner = Spot(lat: to.lat, lon: from.lon)
        return [FrozenRoute(
            path: [from, corner, to],
            steps: [FrozenStep(instructions: "", notice: nil, meters: from.meters(to: corner), path: [from, corner]),
                    FrozenStep(instructions: "Turn left onto Kent Ave", notice: nil, meters: corner.meters(to: to), path: [corner, to]),
                    FrozenStep(instructions: "Arrive at Kent Ave", notice: nil, meters: 0, path: [to])],
            mode: walking ? .walking : .cycling, meters: from.meters(to: corner) + corner.meters(to: to) + extra, notices: [])]
    }
}

/// S22: the trip reroutes and ends on its own. The design's 15 edge cases, each
/// through `TripSession` with fake fixes, a fake clock and a fake Apple Maps. The timer is the session's own; tests
/// move the clock to `wakeAt` and call `wakeUp`, as the timer would.
@MainActor
final class TripAutoTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var folder: URL!
    private let clock = TestClock()
    private var rides: FollowRides!
    private var location: FakeLocation!
    private var speech: FakeSpeech!
    private var host: FakeTripHost!
    private var watch: FakeWatch!
    private var alerts: FakeAlerts!
    private var promises: FakePromises!
    private var reroutes: FakeReroutes!
    /// This test's own Apple Maps pause, so one test's throttle never holds another's requests.
    private var maps: MapsPause!
    private var rideActivity: RideActivity!
    private var trips: TripSession!

    override func setUp() async throws {
        suite = "trip-auto-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        folder = FileManager.default.temporaryDirectory.appending(path: suite)
        clock.now = Grid.start
        rides = FollowRides()
        reroutes = FakeReroutes()
        promises = FakePromises()
        maps = MapsPause()
        rideActivity = RideActivity(host: FakeRideHost())
        trips = makeSession()
    }

    override func tearDown() async throws {
        trips.close()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeSession() -> TripSession {
        location = FakeLocation()
        speech = FakeSpeech()
        host = FakeTripHost()
        watch = FakeWatch()
        alerts = FakeAlerts()
        let clock = clock
        let session = TripSession(location: location, voice: TurnVoice(output: speech, defaults: defaults),
                                  activity: TripActivity(host: host, ride: rideActivity), watch: watch,
                                  store: TripStore(url: folder.appending(path: "trip.json")), routes: reroutes, defaults: defaults,
                                  alerts: alerts, clock: { clock.now })
        session.promises = promises
        session.maps = maps
        return session
    }

    // MARK: Trips

    /// East 1000 m, left onto North St, north 1000 m. 1000 m out, the corner is the nearest the route gets.
    private let corner = FrozenRoute(
        path: Grid.path([(0, 0), (1000, 0), (1000, 1000)]),
        steps: [FrozenStep(instructions: "", notice: nil, meters: 1000, path: Grid.path([(0, 0), (1000, 0)])),
                FrozenStep(instructions: "Turn left onto North St", notice: nil, meters: 1000, path: Grid.path([(1000, 0), (1000, 1000)])),
                FrozenStep(instructions: "Arrive at North St", notice: nil, meters: 0, path: Grid.path([(1000, 1000)]))],
        mode: .cycling, meters: 2000, notices: [])

    private func skate(to end: (Double, Double), meters: Double, minutes: Double) -> TripOption {
        let move = TransitMove(from: Grid.spot(0, 0), to: Grid.spot(end.0, end.1), toward: "", miles: meters / 1609.344, minutes: minutes)
        return TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
    }

    private func guide(_ option: TripOption, live: LiveTransit = LiveTransit()) -> TripGuide {
        let clock = clock
        return TripGuide(option: option, alternatives: [], destination: "North St", live: live, control: rides,
                         source: NoLiveTimes(), clock: { clock.now })
    }

    /// The corner trip, 8 min planned, followed.
    @discardableResult
    private func startCorner(minutes: Double = 8) -> TripGuide {
        let trip = guide(skate(to: (1000, 1000), meters: 2000, minutes: minutes))
        trips.start(trip, routes: [0: corner], navigator: .coast)
        return trip
    }

    /// An accurate fix `t` seconds after the start.
    private func at(_ x: Double, _ y: Double, _ t: Double, accuracy: Double = 5, speed: Double = -1) -> TripFix {
        TripFix(spot: Grid.spot(x, y), accuracy: accuracy, time: Grid.start + t, speed: speed)
    }

    private func feed(_ fixes: [TripFix]) {
        for fix in fixes {
            clock.now = fix.time
            location.onFixes?([fix])
        }
    }

    /// Feeds fixes until Coast asks Apple Maps for a route. Returns the fix it asked from.
    @discardableResult
    private func feedUntilAsked(_ fixes: [TripFix]) -> TripFix? {
        for fix in fixes {
            feed([fix])
            if trips.recovery.state == .loading { return fix }
        }
        return nil
    }

    /// A spot `east` and `north` meters from `spot`.
    private func moved(_ spot: Spot, east: Double, north: Double) -> Spot {
        Spot(lat: spot.lat + north / 110_540, lon: spot.lon + east / (111_320 * cos(spot.lat * .pi / 180)))
    }

    /// Fixes every `every` seconds from `t`, along a straight line.
    private func line(from a: (Double, Double), to b: (Double, Double), t: Double, every: Double = 1, steps: Int,
                      accuracy: Double = 5) -> [TripFix] {
        (0...steps).map { i in
            let k = Double(i) / Double(steps)
            return at(a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k, t + Double(i) * every, accuracy: accuracy)
        }
    }

    /// Skates the corner route's first street to the corner and carries straight on, past the left turn, at 10 m/s,
    /// until Coast asks for a new route: 40 m past the turn is a stray, and 8 s of strays is off route, at 1120 m.
    @discardableResult
    private func missTheLeft() -> TripFix? {
        feed(line(from: (0, 0), to: (1000, 0), t: 0, steps: 100))
        return feedUntilAsked(line(from: (1010, 0), to: (1300, 0), t: 101, steps: 29))
    }

    /// The fake Apple Maps answers at once; this lets its task hop back to the main actor.
    private func settle() async {
        for _ in 0..<200 where trips.recovery.state == .loading { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Runs the session's timer until the trip ends or `limit` passes.
    private func wake(until limit: Date) {
        for _ in 0..<50 {
            guard trips.ending == nil, trips.guide?.state == .active, let next = trips.wakeAt, next <= limit else { return }
            clock.now = max(clock.now, next)
            trips.wakeUp()
        }
        XCTFail("The timer kept waking without ending the trip")
    }

    // MARK: 1–5, 15 · Reroute

    /// 1. A wrong turn fetches a new route on its own and follows it. A second wrong turn 10 s later waits for 20 s.
    func testAWrongTurnReroutesOnceAndASecondWaitsTwentySeconds() async throws {
        reroutes.extra = 250
        let trip = startCorner()
        let asked = try XCTUnwrap(missTheLeft(), "Asked on its own")
        XCTAssertEqual(asked.time, Grid.start + 112)
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1, "Asked once")
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.first).meters(to: Grid.spot(1120, 0)), 0, accuracy: 1, "From where the rider is")
        XCTAssertNotEqual(trips.routes[0], corner, "Swapped in place, no tap")
        XCTAssertEqual(trips.follower?.phase, .acquiring)
        XCTAssertEqual(rides.boundaries, [.start], "The recording carries on")
        XCTAssertEqual(trip.index, 0)
        XCTAssertTrue(speech.said.contains("Rerouting."))
        XCTAssertTrue(speech.said.contains("Next, turn left onto Kent Ave"))
        XCTAssertEqual(trips.status, "New route · 1 min longer")
        XCTAssertEqual(host.updates.last?.note, "New route · 1 min longer", "On the Lock Screen")
        XCTAssertEqual(watch.sent.last?.status, "New route · 1 min longer", "On the Watch")
        XCTAssertEqual(promises.reroutes, 1, "Learning notes it")

        // Joins the new route north, then a second wrong turn, east, about 10 s after the first reroute.
        feed([at(1120, 10, 113), at(1120, 20, 114)])
        XCTAssertEqual(trips.follower?.phase, .following)
        feed(line(from: (1140, 30), to: (1320, 30), t: 115, steps: 9))
        XCTAssertEqual(trips.follower?.phase, .offRoute)
        XCTAssertEqual(trips.recovery.state, .back, "Within 20 s of the last: a pointer")
        XCTAssertNil(feedUntilAsked(line(from: (1340, 30), to: (1400, 30), t: 125, steps: 3)), "Still within 20 s at 128 s")
        let again = feedUntilAsked(line(from: (1420, 30), to: (1600, 30), t: 129, steps: 9))
        XCTAssertEqual(again?.time, Grid.start + 132, "Once 20 s have passed")
        await settle()
        XCTAssertEqual(reroutes.requests.count, 2)
    }

    /// 2. Drift beside the route with 80 m accuracy says nothing about the street. Good fixes on the same detour do.
    func testDriftAtEightyMetersAccuracyIsNotOffRoute() async {
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 90), to: (800, 90), t: 51, steps: 29, accuracy: 80))
        XCTAssertNotEqual(trips.follower?.phase, .offRoute)
        XCTAssertEqual(trips.recovery.state, .idle)
        await settle()
        XCTAssertTrue(reroutes.requests.isEmpty)

        trips.close()
        // A second trip, started before its own fixes: the first trip's clock would make them pre-start.
        clock.now = Grid.start
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        XCTAssertNotNil(feedUntilAsked(line(from: (510, 90), to: (800, 90), t: 51, steps: 29)), "The same detour with good fixes reroutes")
    }

    /// 3. Stopped at a red light 20 m off the line: no reroute, however long the light.
    func testStoppedAtARedLightIsNotOffRoute() {
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed((0...60).map { at(505, 20, 51 + Double($0), speed: 0) })
        XCTAssertEqual(trips.follower?.phase, .following)
        // Even a stop 45 m off, with the light red for a minute, is not a detour.
        feed((0...60).map { at(505, 45, 112 + Double($0), speed: 0) })
        XCTAssertEqual(trips.follower?.phase, .following)
        XCTAssertTrue(reroutes.requests.isEmpty)
        XCTAssertNil(trips.ending)
        XCTAssertEqual(trips.recovery.state, .idle)
        XCTAssertNotNil(feedUntilAsked(line(from: (520, 45), to: (520, 300), t: 173, steps: 12)), "Riding away from the line is")
    }

    /// 4. Off route by 40 m, and Apple's way from here steps straight back onto the route: the same route, with a
    /// pointer back. The 60 m distance alone no longer decides it: Apple is asked, spaced and
    /// capped as before, and its way shows whether the route is reachable.
    func testASmallDriftWithAStepBackKeepsTheRoute() async {
        reroutes.answers = { here, end in
            let back = Spot(lat: Grid.origin.lat, lon: here.lon)
            return [[here, back, Grid.spot(1000, 0), end]]
        }
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 40), to: (700, 40), t: 51, steps: 19))
        XCTAssertEqual(trips.follower?.phase, .offRoute)
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1, "Asked once")
        XCTAssertEqual(trips.routes[0], corner, "Rejoining is as quick: the same route")
        XCTAssertEqual(trips.recovery.state, .back)
        XCTAssertEqual(trips.rejoin?.heading, "south")
        feed([at(700, 10, 71), at(710, 5, 72), at(720, 0, 73)])
        XCTAssertEqual(trips.follower?.phase, .following, "Back on the same route")
        XCTAssertEqual(trips.routes[0], corner)
    }

    /// With the old route kept, "Back to route" aims where Apple's way joins it while the rider is
    /// still on Apple's way there, not at the nearest point. Gone past it, the nearest point, as before.
    func testBackToRouteAimsWhereApplesWayJoins() async throws {
        reroutes.answers = { here, end in
            let east = (here.lon - Grid.origin.lon) * 111_320 * cos(Grid.origin.lat * .pi / 180)
            return [[here, Grid.spot(east + 15, 40), Grid.spot(east + 15, 0), Grid.spot(1000, 0), end]]
        }
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 40), to: (700, 40), t: 51, steps: 19))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        XCTAssertEqual(trips.routes[0], corner, "Apple's way steps back onto the route: kept")
        let asked = try XCTUnwrap(reroutes.requests.first)
        let east = (asked.lon - Grid.origin.lon) * 111_320 * cos(Grid.origin.lat * .pi / 180)
        XCTAssertLessThan(try XCTUnwrap(trips.rejoin).spot.meters(to: Grid.spot(700, 0)), 3, "Past the join: the nearest point")

        feed([TripFix(spot: asked, accuracy: 5, time: Grid.start + 71)])
        let back = try XCTUnwrap(trips.rejoin)
        XCTAssertLessThan(back.spot.meters(to: Grid.spot(east + 15, 0)), 3, "Where Apple's way joins")
        XCTAssertGreaterThan(back.spot.meters(to: Grid.spot(east, 0)), 10, "Not the nearest point")
        // Along Apple's way to where it is on the route (within `RerouteRanking.onRoute`), not the 40 m straight down.
        XCTAssertGreaterThan(back.meters, 45, "As far as Apple's way to it")
        XCTAssertLessThanOrEqual(back.meters, 55)
    }

    /// 4b. 40 m off, on a parallel street behind a barrier: Apple's way runs on beside the route and meets it only
    /// at the corner, so the pointer south would cross the barrier. Apple's way is taken.
    func testAParallelStreetBehindABarrierTakesApplesWay() async {
        reroutes.answers = { here, end in [[here, Grid.spot(1000, 40), end]] }
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 40), to: (700, 40), t: 51, steps: 19))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        XCTAssertNotEqual(trips.routes[0], corner, "No pointer across the barrier")
        XCTAssertEqual(trips.routes[0]?.path[1], Grid.spot(1000, 40))
    }

    /// 4b'. A parallel street only 15 m away, with no crossing: Apple puts the rider on it and it runs on beside the
    /// route to the corner. Near isn't joined, so Apple's way is taken, not a pointer across.
    func testAParallelStreetFifteenMetresAwayWithNoCrossingTakesApplesWay() async {
        reroutes.answers = { here, end in
            let parallel = Spot(lat: Grid.spot(0, 15).lat, lon: here.lon)
            return [[parallel, Grid.spot(1000, 15), end]]
        }
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 40), to: (700, 40), t: 51, steps: 19))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        XCTAssertNotEqual(trips.routes[0], corner, "No routed connection back, so no pointer across")
        XCTAssertEqual(trips.routes[0]?.path[1], Grid.spot(1000, 15))
        XCTAssertNotEqual(trips.recovery.state, .back)
    }

    /// 4c. A step back is possible, but Apple's way from here is over 30 s quicker: it's taken.
    func testAFasterWayFromHereBeatsRejoining() async {
        reroutes.answers = { here, end in
            let back = Spot(lat: Grid.spot(0, 20).lat, lon: here.lon)
            return [[here, back, end]]
        }
        startCorner()
        feed(line(from: (0, 0), to: (500, 0), t: 0, steps: 50))
        feed(line(from: (510, 40), to: (700, 40), t: 51, steps: 19))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        XCTAssertNotEqual(trips.routes[0], corner, "The diagonal saves about 270 m")
    }

    /// A reroute on a skate leg tells the plan the leg's new way, timed on the same clock it was ranked on, and how much
    /// of the old route was still ahead, so the trip is compared with the way it took.
    func testARerouteGivesThePlanTheSkateLegsNewWay() async throws {
        trips.ranking = { RerouteRanking(pace: SkatePace(scale: 0.8)) }
        startCorner()
        let asked = try XCTUnwrap(missTheLeft())
        await settle()
        let taken = try XCTUnwrap(trips.routes[0])
        XCTAssertNotEqual(taken, corner)
        let skating = try XCTUnwrap(promises.ways.last ?? nil)
        XCTAssertEqual(skating.leg, 0)
        XCTAssertEqual(skating.way.meters, taken.meters)
        XCTAssertEqual(skating.way.left, 1000, accuracy: 15, "Missed the left at the corner: North St was still ahead")
        let leg = RerouteRanking(pace: SkatePace(scale: 0.8)).leg(taken, start: asked.time)
        XCTAssertEqual(skating.way.predicted, leg.total, accuracy: 1e-9)
        XCTAssertEqual(skating.way.base, leg.base / 0.8 + leg.hill, accuracy: 1e-9, "Before the rider's scale, as Plan predicts")
    }

    // MARK: Apple Maps pause, shared with Plan

    /// Apple documents no wait. Coast pauses a minute after a throttle, doubling while Apple keeps throttling up to
    /// ten minutes. Requests already out count once, and an answer or a long quiet starts over.
    func testTheMapsPauseIsAMinuteThenDoublesToTenMinutes() {
        let pause = MapsPause(), t0 = Grid.start
        XCTAssertTrue(pause.allows(at: t0))
        var now = t0
        for wait in [60.0, 120, 240, 480, 600, 600] {
            XCTAssertEqual(pause.throttled(at: now), now + wait)
            XCTAssertEqual(pause.throttled(at: now + 1), now + wait, "Already out when the pause began: the same throttle")
            XCTAssertFalse(pause.allows(at: now + wait - 1))
            now += wait
            XCTAssertTrue(pause.allows(at: now))
        }
        pause.answered(asked: now - 1)
        XCTAssertEqual(pause.throttled(at: now), now + 600, "An answer to a request sent before the pause ended says nothing")
        now += 600
        pause.answered(asked: now)
        XCTAssertEqual(pause.throttled(at: now), now + 60, "An answer starts over")
        pause.answered(asked: now)
        XCTAssertEqual(pause.throttled(at: now + 60), now + 60 + 120, "A sibling's answer from inside the pause doesn't")
        now += 60 + 120 + MapsPause.longest
        XCTAssertEqual(pause.throttled(at: now), now + 60, "Ten quiet minutes past the pause start over too")
    }

    /// Plan's throttle holds a trip's reroutes: the app has one Apple Maps allowance. A pointer meanwhile, then the
    /// request once the pause ends.
    func testAPlanThrottleHoldsReroutesUntilThePauseEnds() async throws {
        maps.throttled(at: Grid.start + 100)
        startCorner()
        XCTAssertNil(missTheLeft(), "Not during Plan's pause")
        XCTAssertTrue(reroutes.requests.isEmpty)
        XCTAssertEqual(trips.recovery.state, .back, "A pointer meanwhile")
        XCTAssertEqual(trips.gate.asked, 0, "Nothing asked, nothing counted")
        XCTAssertNil(feedUntilAsked(line(from: (1310, 0), to: (1590, 0), t: 131, steps: 28)))
        XCTAssertNotNil(feedUntilAsked([at(1600, 0, 160)]), "Asked when the pause ends")
        await settle()
        XCTAssertNotEqual(trips.routes[0], corner)
    }

    /// A reroute's throttle holds Plan's requests too, for the same pause.
    func testARerouteThrottleHoldsPlansRequests() async throws {
        reroutes.failure = .busy
        startCorner()
        XCTAssertNotNil(missTheLeft())
        await settle()
        let landed = clock.now
        XCTAssertFalse(maps.allows(at: landed + 59), "Plan asks nothing either")
        XCTAssertTrue(maps.allows(at: landed + 60))
        XCTAssertEqual(trips.gate.decide(now: landed + 59), .pointer, "The trip saves the same wait")
    }

    /// Apple throttles a reroute after the rider is already back on route: the trip no longer wants the answer, but
    /// the pause still starts, so Plan doesn't go on asking.
    func testAThrottleThatLandsAfterTheRiderIsBackStillPausesMaps() async throws {
        reroutes.failure = .busy
        startCorner()
        let asked = try XCTUnwrap(missTheLeft())
        feed(line(from: (1000, 10), to: (1000, 100), t: asked.time.timeIntervalSince(Grid.start) + 15, steps: 9))
        XCTAssertEqual(trips.follower?.phase, .following)
        XCTAssertNotEqual(trips.recovery.state, .loading, "The trip stopped waiting")
        for _ in 0..<200 where maps.allows(at: asked.time) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(maps.allows(at: asked.time + 59), "Plan asks nothing either")
        XCTAssertTrue(maps.allows(at: asked.time + 60))
    }

    /// The new way is timed in the leg's planned mode, the one its check holds the ride to.
    func testARerouteTimesTheNewWayInTheLegsMode() {
        let way = FrozenRoute(path: Grid.path([(0, 0), (1600, 0)]), steps: [], mode: .cycling, meters: 1600, notices: [])
        let ranking = RerouteRanking(mode: 2)
        XCTAssertEqual(ranking.way(way, left: 0, mode: 4, start: Grid.start).predicted, ranking.leg(way, start: Grid.start, mode: 4).total)
        XCTAssertNotEqual(ranking.way(way, left: 0, mode: 4, start: Grid.start).predicted, ranking.leg(way, start: Grid.start).total)
        XCTAssertEqual(ranking.way(way, left: 0, mode: nil, start: Grid.start).predicted, ranking.leg(way, start: Grid.start).total,
                       "No planned mode: the rider's")
    }

    /// The reroute asks Apple for alternates, as Plan does, so there is something to rank.
    func testTheRerouteRequestAsksForAlternates() {
        XCTAssertTrue(AppleFollowRoutes.request(Grid.spot(0, 0), Grid.spot(100, 0), .cycling).requestsAlternateRoutes)
        XCTAssertFalse(AppleFollowRoutes.request(Grid.spot(0, 0), Grid.spot(100, 0), .walking).requestsAlternateRoutes)
    }

    /// Each request and failure is saved at once, so a kill can't hand back requests or skip a backoff.
    func testEveryRequestAndFailureIsSavedAtOnce() async throws {
        reroutes.failure = .offline
        startCorner()
        let asked = try XCTUnwrap(missTheLeft())
        let store = TripStore(url: folder.appending(path: "trip.json"))
        XCTAssertEqual(store.load(at: clock.now)?.gate?.asked, 1, "Saved on the request")
        await settle()
        let gate = try XCTUnwrap(store.load(at: clock.now)?.gate)
        XCTAssertEqual(gate.decide(now: asked.time + 19), .pointer, "The backoff is saved with the failure")
    }

    /// Ended past its deadline while Coast was closed, then Resume: the trip's requests so far still count.
    func testResumeAfterAnExpiredTripKeepsItsRequestCount() async throws {
        startCorner()
        XCTAssertNotNil(missTheLeft())
        await settle()
        clock.now += 3600
        let reopened = makeSession()
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertEqual(reopened.gate.asked, 1)
        reopened.resumeEnded()
        XCTAssertEqual(reopened.gate.asked, 1, "Resume doesn't reset the 12")
        reopened.close()
    }

    /// 5. Offline or throttled: a pointer, then a retry with backoff, then the route.
    func testOfflineReroutesPointThenRetryWithBackoff() async {
        reroutes.failure = .offline
        startCorner()
        XCTAssertNotNil(missTheLeft())
        // The answer lands at 112 s. The first retry waits 20 s from then.
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        XCTAssertEqual(trips.recovery.state, .failed(RouteRecovery.offline))
        XCTAssertNotNil(trips.rejoin, "The pointer stays")
        XCTAssertNil(feedUntilAsked(line(from: (1130, 0), to: (1310, 0), t: 113, steps: 18)), "Not before 132 s")
        XCTAssertNotNil(feedUntilAsked([at(1320, 0, 132)]), "Retried after 20 s")
        await settle()
        XCTAssertEqual(reroutes.requests.count, 2)
        reroutes.failure = .busy
        // The second failure, offline, waits 40 s: until 172 s.
        XCTAssertNil(feedUntilAsked([at(1330, 0, 150), at(1340, 0, 171)]), "Backing off: 40 s")
        XCTAssertNotNil(feedUntilAsked([at(1350, 0, 172)]))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 3)
        XCTAssertEqual(trips.recovery.state, .failed(PlanFailure.busy.message))
        // Busy: Apple Maps asked for a minute, until 232 s.
        reroutes.failure = nil
        XCTAssertNil(feedUntilAsked([at(1360, 0, 200), at(1370, 0, 231)]), "Apple Maps asked for a minute")
        XCTAssertNotNil(feedUntilAsked([at(1380, 0, 232)]))
        await settle()
        XCTAssertEqual(reroutes.requests.count, 4)
        XCTAssertNotEqual(trips.routes[0], corner, "The route lands once Apple Maps answers")
    }

    /// 15. Twelve reroutes use up the trip's allowance. After that, a pointer only, and no more requests.
    func testTwelveReroutesReachTheCap() async {
        // East 20 km, so each detour northeast still closes on the destination.
        let trip = guide(skate(to: (20000, 0), meters: 20000, minutes: 60))
        let straight = FrozenRoute(path: Grid.path([(0, 0), (20000, 0)]),
                                   steps: [FrozenStep(instructions: "", notice: nil, meters: 20000, path: Grid.path([(0, 0), (20000, 0)]))],
                                   mode: .cycling, meters: 20000, notices: [])
        trips.start(trip, routes: [0: straight], navigator: .coast)
        feed(line(from: (0, 0), to: (100, 0), t: 0, steps: 10))
        var here = Grid.spot(100, 0), t = 11.0
        for _ in 0..<15 {
            // Joins the new route, which starts where Coast asked and heads south, then leaves it northeast for 25 s.
            if trips.follower?.phase == .acquiring, let from = reroutes.requests.last {
                here = moved(from, east: 0, north: -20)
                feed([TripFix(spot: moved(from, east: 0, north: -10), accuracy: 5, time: Grid.start + t),
                      TripFix(spot: here, accuracy: 5, time: Grid.start + t + 1)])
                XCTAssertEqual(trips.follower?.phase, .following)
                t += 2
            }
            let start = here
            feed((1...25).map { i in
                here = moved(start, east: 20 * Double(i), north: 10 * Double(i))
                return TripFix(spot: here, accuracy: 5, time: Grid.start + t + Double(i - 1))
            })
            t += 25
            await settle()
        }
        XCTAssertEqual(reroutes.requests.count, RerouteGate.cap)
        XCTAssertEqual(trips.follower?.phase, .offRoute)
        XCTAssertEqual(trips.recovery.state, .back, "Pointer only")
        XCTAssertNotNil(trips.rejoin)
        XCTAssertNil(trips.ending)
    }

    // MARK: 6–12 · Automatic end

    /// 6. 8 min planned, two minutes out the rider turns back home. Ended as headed away about
    /// 3 min after turning; and, with no fixes at all, as overdue by 15 min.
    func testTurningBackHomeEndsTheTrip() {
        let trip = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(trip, routes: [:], navigator: .coast)
        feed(line(from: (0, 0), to: (600, 0), t: 0, every: 2, steps: 60))
        let turned = 120.0
        feed(line(from: (590, 0), to: (-1000, 0), t: turned + 2, every: 2, steps: 159))
        XCTAssertEqual(trips.ending?.reason, .headedAway)
        let after = try? XCTUnwrap(trips.ending).at.timeIntervalSince(Grid.start) - turned
        XCTAssertEqual(after ?? 0, 180, accuracy: 15, "About 3 min after turning")
        XCTAssertEqual(trip.state, .ended)
        XCTAssertTrue(speech.said.contains("Trip ended. You headed away."))
        XCTAssertEqual(host.ended.last??.phase, .ended)
        XCTAssertEqual(host.ended.last??.text, "Trip ended · You headed away")
        XCTAssertEqual(watch.sent.last?.ended, true, "The Watch is cleared")
        XCTAssertEqual(alerts.haptics, [false], "A notice haptic")
        XCTAssertTrue(trips.canResume)

        trips.close()
        clock.now = Grid.start
        let quiet = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(quiet, routes: [:], navigator: .coast)
        wake(until: Grid.start + 3600)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, Grid.start + 15 * 60, "8 min + 7 min")
    }

    /// 7. Creeping closer in traffic keeps the trip; too-long still caps it, at max(3 × 8, 8 + 60) = 68 min.
    func testCreepingCloserIsNotEndedButTooLongCapsIt() {
        trips.start(guide(skate(to: (5000, 0), meters: 5000, minutes: 8)), routes: [:], navigator: .coast)
        // 0.6 m/s: 180 m every 5 min.
        var t = 0.0
        while t <= 16 * 60 {
            feed([at(t * 0.6, 0, t)])
            t += 10
        }
        XCTAssertNil(trips.ending, "Still getting closer at 16 min")
        while trips.ending == nil, t <= 70 * 60 {
            feed([at(t * 0.6, 0, t)])
            t += 10
        }
        XCTAssertEqual(trips.ending?.reason, .tooLong)
        XCTAssertEqual(trips.ending?.at.timeIntervalSince(Grid.start) ?? 0, 68 * 60, accuracy: 10)
    }

    /// 8. GPS dies 150 m from the door, so arrival is never seen: overdue at 15 min, and nothing is learned.
    func testArrivalNeverSeenEndsOverdueAndTeachesNothing() {
        let trip = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(trip, routes: [:], navigator: .coast)
        feed(line(from: (0, 0), to: (2250, 0), t: 0, every: 2, steps: 225))
        XCTAssertNil(trips.ending)
        XCTAssertEqual(trips.wakeAt, Grid.start + 15 * 60, "The deadline, with no fix to wake on")
        wake(until: Grid.start + 3600)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trip.state, .ended)
        XCTAssertTrue(promises.closed.isEmpty, "Kept while Resume is offered")
        trips.close()
        XCTAssertEqual(promises.closed, [false], "Closed unarrived: not compared")
    }

    /// Walk to Bedford Av, the L three stops to 1 Av, skate on. Scheduled: 3 min wait, 6 min ride.
    private func trainTrip(wait: Double = 3, live: LiveTransit = LiveTransit()) -> TripGuide {
        let stops = (0...3).map { Grid.spot(Double($0) * 400, 1000) }
        let from = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: stops[0], accessible: true, bus: false)
        let to = TransitStop(index: 3, id: "L06", name: "1 Av", spot: stops[3], accessible: true, bus: false)
        let ride = TransitRide(route: "L", toward: "8 Av", from: from, to: to, path: stops, scheduledWait: wait, scheduled: 6, wait: wait, minutes: 6)
        let walk = TransitMove(from: Grid.spot(0, 900), to: stops[0], toward: "Bedford Av", miles: 0.06, minutes: 1, walking: true)
        let skate = TransitMove(from: stops[3], to: Grid.spot(1500, 1000), toward: "", miles: 300 / 1609.344, minutes: 1)
        return guide(TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride), .move(skate)], extraFares: 0)),
                     live: live)
    }

    /// 9. A train 20 min late with live data showing it: not ended. Without live data, scheduled arrival + 15 min.
    func testADelayedTrainExtendsTheTripOnlyWhenLiveDataShowsIt() {
        var live = LiveTransit()
        let train = LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: Grid.start + 180, departs: Grid.start + 180),
                                                  .init(stop: "L06", arrives: Grid.start + 29 * 60, departs: Grid.start + 29 * 60)],
                              trip: "T1")
        live.set(SubwayFeed(updated: Grid.start, trains: [train]), for: "gtfs-l")
        trips.start(trainTrip(live: live), routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        XCTAssertEqual(trips.guide?.leg.kind, .ride)
        wake(until: Grid.start + 40 * 60)
        XCTAssertNil(trips.ending, "Due 29 min + 15, not 10 min + 15")
        wake(until: Grid.start + 50 * 60)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, Grid.start + 44 * 60)

        trips.close()
        clock.now = Grid.start
        trips.start(trainTrip(), routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        wake(until: Grid.start + 50 * 60)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, Grid.start + (1 + 9 + 15) * 60, "Reached the platform at 1 min, scheduled 9 min more, + 15")
    }

    /// 10. Waiting 18 min at the station for a late-night train is not idle. Standing still that long on the street is.
    func testWaitingForALateTrainIsNotIdle() {
        trips.start(trainTrip(wait: 20), routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        feed((0...110).map { at(0, 1000 + Double($0 % 3), 61 + Double($0) * 10) })
        XCTAssertNil(trips.ending, "Still waiting at 19 min")

        trips.close()
        clock.now = Grid.start
        trips.start(guide(skate(to: (3000, 0), meters: 3000, minutes: 30)), routes: [:], navigator: .coast)
        feed((0...130).map { at(Double($0 % 3), 0, Double($0) * 10) })
        XCTAssertEqual(trips.ending?.reason, .idle)
        XCTAssertEqual(trips.ending?.at.timeIntervalSince(Grid.start) ?? 0, 20 * 60, accuracy: 10)
    }

    /// 11. Killed mid-trip and opened after the deadline: the trip ends on resume, no ride starts, the Watch is cleared.
    func testAResumeAfterTheDeadlineEndsTheTripFirst() throws {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        rides.recording = nil
        clock.now = Grid.start + 40 * 60
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable)
        let starts = rides.boundaries
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.guide?.id, trip.id)
        XCTAssertEqual(reopened.guide?.state, .ended)
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertEqual(rides.boundaries, starts, "No ride starts")
        XCTAssertTrue(host.started.isEmpty, "No Live Activity for a trip that's over")
        let last = try XCTUnwrap(watch.sent.last)
        XCTAssertTrue(last.ended, "Stale Watch turns are cleared")
        XCTAssertEqual(last.trip, trip.id)
        XCTAssertFalse(reopened.canResume, "The deadline passed 25 min ago")
        XCTAssertEqual(promises.closed, [false])
        reopened.close()
    }

    /// 12. No fixes for 30 min, as in a pocket: the deadline still fires, and the Lock Screen goes stale with it.
    func testNoFixesForHalfAnHourStillEndsTheTrip() {
        startCorner()
        feed(line(from: (0, 0), to: (100, 0), t: 0, steps: 10))
        wake(until: Grid.start + 30 * 60)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, Grid.start + 15 * 60)
        XCTAssertEqual(host.ended.last??.phase, .ended)
    }

    // MARK: 13–14 · Resume and the ride

    /// 13. Resume after heading away: follows again from here on a new route, the same trip, and no ride starts.
    func testResumeAfterHeadingAwayReroutesFromHereWithoutARide() async {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (600, 0), t: 0, steps: 60))
        feed(line(from: (590, 0), to: (-1300, 0), t: 61, steps: 189))
        XCTAssertEqual(trips.ending?.reason, .headedAway)
        let left = try? XCTUnwrap(trip.fix).spot
        trips.endRide()
        XCTAssertEqual(rides.boundaries, [.start, .finish])
        await settle()
        try? await Task.sleep(for: .milliseconds(20))
        let asked = reroutes.requests.count

        clock.now += 60
        trips.resumeEnded()
        XCTAssertEqual(trips.guide?.id, trip.id, "The same trip")
        XCTAssertEqual(trip.state, .active)
        XCTAssertNil(trips.ending)
        XCTAssertEqual(trips.recovery.state, .loading, "A route from here")
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1)
        XCTAssertEqual(trips.routes[0]?.path.first.map { $0.meters(to: left ?? Grid.origin) } ?? .infinity, 0, accuracy: 1)
        XCTAssertEqual(rides.boundaries, [.start, .finish], "No ride starts")
        XCTAssertTrue(trip.offersSkate, "One tap away")
        XCTAssertTrue(promises.closed.isEmpty, "The same promise")
        XCTAssertEqual(location.starts.last, .street)
        XCTAssertEqual(host.started.count, 2)
    }

    /// A new session and board, on screen or locked, with the clock back at the start.
    private func restart(locked: Bool) {
        trips.close()
        clock.now = Grid.start
        rides = FollowRides()
        trips = makeSession()
        if locked { trips.resignedActive() }
    }

    /// Manager shutdown: the trip's location is off, nothing delivers its fixes, and
    /// it hasn't started again since `starts`. Ride continuity: the ride wasn't finished and still records, on its own
    /// GPS if the rider turned that on and on the board's Bluetooth otherwise.
    private func assertTripLocationOffRideRecording(_ why: String, starts: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(location.running, "The trip's location stops: \(why)", file: file, line: line)
        XCTAssertNil(location.onFixes, "Nothing takes its fixes: \(why)", file: file, line: line)
        XCTAssertEqual(location.starts.count, starts, "Nor starts again: \(why)", file: file, line: line)
        XCTAssertEqual(rides.boundaries, [.start], "The ride isn't finished: \(why)", file: file, line: line)
        XCTAssertNotNil(rides.recording, "It records on: \(why)", file: file, line: line)
    }

    /// 14. A ride still recording when the trip ends on its own is left alone, and End ride? is offered. The trip's
    /// location stops at once and stays off through Resume's expiry and Done, on screen and locked.
    func testARideStillRecordingAtTheEndIsUntouched() {
        for locked in [false, true] {
            restart(locked: locked)
            let trip = startCorner()
            feed(line(from: (0, 0), to: (100, 0), t: 0, steps: 10))
            wake(until: Grid.start + 3600)
            let ending = trips.ending
            XCTAssertEqual(ending?.reason, .overdue)
            XCTAssertTrue(trip.recording)
            XCTAssertTrue(trip.offersFinish, "End ride? is offered")
            let starts = location.starts.count
            assertTripLocationOffRideRecording("automatic end, locked \(locked)", starts: starts)
            clock.now = ending?.until ?? clock.now
            trips.wakeUp()
            XCTAssertFalse(trips.canResume)
            assertTripLocationOffRideRecording("Resume expired, locked \(locked)", starts: starts)
            trips.close()
            assertTripLocationOffRideRecording("Done, locked \(locked)", starts: starts)
        }
    }

    /// R4: an automatic arrival with the ride still recording stops the trip's location at once, and the arrived
    /// screen's own close starts nothing again. On screen and locked.
    func testArrivalStopsTheTripsLocationAndLeavesTheRide() {
        for locked in [false, true] {
            restart(locked: locked)
            let trip = startCorner()
            skateTheCorner()
            XCTAssertEqual(trip.state, .arrived)
            let starts = location.starts.count
            assertTripLocationOffRideRecording("arrival, locked \(locked)", starts: starts)
            clock.now += TripSession.arrivedFor + 1
            trips.wakeUp()
            XCTAssertNil(trips.guide, "The arrived screen closed")
            assertTripLocationOffRideRecording("arrival's close, locked \(locked)", starts: starts)
        }
    }

    /// R4 through Core Location: the manager itself stops when a trip ends on its own with a ride recording, and the
    /// board session is told, so its Bluetooth reads keep the background ride going (Release20-Bluetooth L4).
    func testTheLocationManagerStopsWhenATripEndsWithARideRecording() {
        trips.close()
        let manager = StubManager()
        let core = TripLocation(makeManager: { manager })
        var running: [Bool] = []
        core.onRunning = { running.append($0) }
        let clock = clock
        trips = TripSession(location: core, voice: TurnVoice(output: FakeSpeech(), defaults: defaults),
                            activity: TripActivity(host: FakeTripHost(), ride: rideActivity), watch: nil,
                            store: TripStore(url: folder.appending(path: "trip.json")), routes: reroutes, defaults: defaults,
                            alerts: FakeAlerts(), clock: { clock.now })
        trips.resignedActive()
        let trip = startCorner()
        core.locationManagerDidChangeAuthorization(manager)
        XCTAssertTrue(manager.updating)
        XCTAssertEqual(running, [true])
        wake(until: Grid.start + 3600)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertTrue(trip.recording, "The ride records on")
        XCTAssertFalse(manager.updating, "The trip's updates stop")
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        XCTAssertEqual(core.state, .off)
        XCTAssertEqual(running, [true, false], "The board session's Bluetooth reads take over")
    }

    /// The arrival end: the trip's own radius, a success haptic, and the screen closes itself after 60 s.
    func testArrivingEndsWithSuccessAndClosesAfterAMinute() {
        trips.resignedActive()
        let trip = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(trip, routes: [:], navigator: .coast)
        feed(line(from: (0, 0), to: (2370, 0), t: 0, every: 2, steps: 237))
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(alerts.haptics, [true])
        XCTAssertTrue(alerts.notes.isEmpty, "Only an end that offers Resume is notified")
        XCTAssertEqual(promises.closed, [true])
        clock.now += 61
        trips.wakeUp()
        XCTAssertNil(trips.guide)
        XCTAssertEqual(rides.boundaries, [.start], "A locked radius arrival leaves the ride recording")
        XCTAssertNotNil(rides.recording)
    }

    /// In the background, a trip that ends on its own posts a notification. The haptic can't play off screen, so the
    /// notification is what the rider feels. It promises only what holds: Resume, within 10 min.
    func testAnEndInTheBackgroundIsNotified() {
        trips.resignedActive()
        startCorner()
        wake(until: Grid.start + 3600)
        XCTAssertEqual(alerts.notes, ["Trip ended · Took much longer than planned. Open Coast within 10 min to resume."])
        clock.now += TripSession.resumeWindow
        trips.wakeUp()
        XCTAssertFalse(trips.canResume, "Resume lapses after 10 min")
        XCTAssertEqual(promises.closed, [false])
    }

    /// Request audit finding 7: the trip ends on its own in a pocket and Coast is then killed. Within 10 min the
    /// relaunch still offers Resume, and one tap follows the same trip again. After the window nothing is offered and
    /// the promise closes.
    func testAnEndedTripCanStillBeResumedAfterCoastIsKilled() throws {
        trips.resignedActive()
        let trip = startCorner()
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        wake(until: Grid.start + 3600)
        let ended = try XCTUnwrap(trips.ending)
        XCTAssertEqual(ended.reason, .overdue)
        XCTAssertTrue(promises.closed.isEmpty, "Open while Resume is offered")

        // Killed five minutes later; the rider opens Coast and says Resume.
        clock.now = ended.at + 300
        rides.recording = nil
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        let saved = try XCTUnwrap(reopened.resumable, "The end kept what Resume needs")
        XCTAssertEqual(saved.ended?.reason, .overdue)
        let starts = rides.boundaries
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.guide?.id, trip.id, "The same trip")
        XCTAssertEqual(reopened.guide?.state, .active, "One tap follows it again")
        XCTAssertNil(reopened.ending)
        XCTAssertEqual(rides.boundaries, starts, "No ride starts")
        XCTAssertTrue(promises.closed.isEmpty, "The same promise")
        reopened.close()
    }

    func testAnEndedTripIsNotOfferedAfterTheResumeWindow() throws {
        trips.resignedActive()
        startCorner()
        wake(until: Grid.start + 3600)
        let ended = try XCTUnwrap(trips.ending)
        clock.now = ended.at + TripSession.resumeWindow + 1
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        XCTAssertNil(reopened.resumable, "Too late to resume")
        XCTAssertEqual(promises.closed, [false], "The promise closes, unchecked")
        XCTAssertNil(TripStore(url: folder.appending(path: "trip.json")).load(at: clock.now), "And the file goes")
    }

    /// The design ignores fixes worse than 50 m. A 60 m fix 55 m from the door is no arrival;
    /// an accurate one is.
    func testAFixWorseThanFiftyMetersSaysNothing() {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (1000, 0), t: 0, every: 2, steps: 100))
        feed(line(from: (1000, 0), to: (1000, 800), t: 202, every: 2, steps: 80))
        feed((0...15).map { at(1000, 945, 364 + Double($0) * 2, accuracy: 60, speed: 0) })
        XCTAssertEqual(trip.state, .active, "Rough fixes neither arrive nor stall the trip")
        XCTAssertNil(trips.ending)
        feed([at(1000, 990, 400, accuracy: 8)])
        XCTAssertEqual(trip.state, .arrived)
    }

    // MARK: Arrival keeps the ride

    /// Every automatic final arrival leaves a recording ride to the rider: the trip arrives, offers End ride, closes
    /// after a minute, and the ride keeps recording with its own Live Activity back. Only a tap ends it.
    private func assertArrivedAndStillRecording(_ trip: TripGuide, boundaries: [MileageBoundary],
                                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(trip.state, .arrived, file: file, line: line)
        XCTAssertEqual(rides.boundaries, boundaries, "No finish on an automatic arrival", file: file, line: line)
        XCTAssertTrue(trip.recording, file: file, line: line)
        XCTAssertTrue(trip.offersFinish, "End ride is the decision", file: file, line: line)
        XCTAssertEqual(trips.state.recording, true, "The arrived Lock Screen still shows the recording", file: file, line: line)
        clock.now += 61
        trips.wakeUp()
        XCTAssertNil(trips.guide, "The arrived screen closes after a minute", file: file, line: line)
        XCTAssertEqual(rides.boundaries, boundaries, "Still no finish after the close", file: file, line: line)
        XCTAssertNotNil(rides.recording, "The ride is still recording", file: file, line: line)
        XCTAssertFalse(rideActivity.yielding, "The ride's own Live Activity returns", file: file, line: line)
    }

    /// The corner trip skated to its end at 10 m/s.
    private func skateTheCorner() {
        feed(line(from: (0, 0), to: (1000, 0), t: 0, steps: 100))
        feed(line(from: (1000, 10), to: (1000, 1000), t: 101, steps: 99))
    }

    func testAFollowedArrivalOnScreenLeavesTheRideRecording() {
        let trip = startCorner()
        XCTAssertTrue(rideActivity.yielding, "The trip's activity shows while guiding")
        skateTheCorner()
        assertArrivedAndStillRecording(trip, boundaries: [.start])
    }

    func testAFollowedArrivalWhenLockedLeavesTheRideRecording() {
        trips.resignedActive()
        let trip = startCorner()
        skateTheCorner()
        assertArrivedAndStillRecording(trip, boundaries: [.start])
    }

    /// A ride already recording when the trip started is claimed by it; arrival doesn't finish it either.
    func testAClaimedRideIsNotFinishedByArrival() {
        rides.recording = (UUID(), nil)
        let trip = startCorner()
        XCTAssertTrue(trip.recording, "Claimed at start")
        skateTheCorner()
        assertArrivedAndStillRecording(trip, boundaries: [])
    }

    /// A start still waiting for its reading lands after an automatic arrival: it records, and End ride is offered.
    func testAStartThatLandsAfterAnAutomaticArrivalKeepsRecording() async {
        rides.startWaits = true
        let trip = startCorner()
        skateTheCorner()
        XCTAssertEqual(trip.state, .arrived)
        rides.land()
        for _ in 0..<200 where !trip.offersFinish { try? await Task.sleep(for: .milliseconds(5)) }
        assertArrivedAndStillRecording(trip, boundaries: [.start])
    }

    /// The destination radius, with Coast on screen and no followed street.
    func testARadiusArrivalOnScreenLeavesTheRideRecording() {
        let trip = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(trip, routes: [:], navigator: .coast)
        feed(line(from: (0, 0), to: (2370, 0), t: 0, every: 2, steps: 237))
        assertArrivedAndStillRecording(trip, boundaries: [.start])
    }

    /// End ride, tapped on the arrived screen, is what finishes it.
    func testEndRideAfterAnAutomaticArrivalFinishesTheRide() {
        let trip = startCorner()
        skateTheCorner()
        XCTAssertEqual(trip.state, .arrived)
        trips.endRide()
        XCTAssertEqual(rides.boundaries, [.start, .finish])
        XCTAssertFalse(trip.offersFinish)
    }

    // MARK: Fresh fixes and one arrival rule

    /// Hands Core Location's batch to the trip without moving the clock, as a late, cached or skewed fix arrives.
    private func deliver(_ fix: TripFix) { location.onFixes?([fix]) }

    /// A cached fix at the door from before Start is no arrival, and isn't where the rider is.
    func testAFixFromBeforeStartIsIgnored() {
        clock.now = Grid.start + 60
        let trip = startCorner()
        deliver(at(1000, 1000, 40))
        XCTAssertEqual(trip.state, .active, "Cached before Start")
        XCTAssertNil(trip.fix)
    }

    /// The first fixes after Start are often a second or two old: location services hand over their latest at once.
    /// Those count; a cached fix from 20 s before Start doesn't (above).
    func testAFixFromJustBeforeStartCounts() {
        clock.now = Grid.start + 60
        let trip = startCorner()
        deliver(at(0, 15, 57))
        XCTAssertEqual(trip.fix?.time, Grid.start + 57)
    }

    func testAFixFromTheFutureIsIgnored() {
        let trip = startCorner()
        deliver(at(1000, 1000, 120))
        XCTAssertEqual(trip.state, .active)
        XCTAssertNil(trip.fix)
    }

    /// Queued while Coast was suspended: older than 30 s says nothing about now.
    func testAStaleFixIsIgnored() {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (100, 0), t: 0, steps: 10))
        clock.now = Grid.start + 400
        deliver(at(1000, 1000, 200))
        XCTAssertEqual(trip.state, .active)
        XCTAssertEqual(trip.fix?.time, Grid.start + 10)
    }

    func testAnOutOfOrderFixIsIgnored() {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (100, 0), t: 0, steps: 10))
        deliver(at(50, 0, 5))
        XCTAssertEqual(trip.fix?.time, Grid.start + 10, "The latest fix stays the latest")
    }

    /// Riding past 100 m from the door at speed, with city accuracy, is no arrival.
    func testADriveByAtAHundredMetersIsNotAnArrival() {
        let trip = guide(skate(to: (2400, 0), meters: 2400, minutes: 8))
        trips.start(trip, routes: [:], navigator: .coast)
        feed(line(from: (0, 100), to: (2700, 100), t: 0, every: 1, steps: 270, accuracy: 30))
        XCTAssertEqual(trip.state, .active)
        XCTAssertEqual(rides.boundaries, [.start])
    }

    /// Stopped 120 m short of the door at the end of a followed street: 20 s near and slow is there.
    func testStoppingNearTheDoorForTwentySecondsArrivesWhileFollowing() {
        let trip = startCorner()
        feed(line(from: (0, 0), to: (1000, 0), t: 0, steps: 100))
        feed(line(from: (1000, 10), to: (1000, 880), t: 101, steps: 87))
        XCTAssertEqual(trips.follower?.phase, .following)
        feed((1...10).map { at(1000, 880, 188 + Double($0), speed: 0) })
        XCTAssertEqual(trip.state, .active, "Ten seconds isn't yet")
        feed((11...21).map { at(1000, 880, 188 + Double($0), speed: 0) })
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(rides.boundaries, [.start], "And the ride keeps recording")
    }

    // MARK: Resume asks once it can

    /// Resumed 5 min after an automatic end, with no recent fix to ask from: the first fresh fix, far from the old
    /// path, asks Apple for a route from there. No ride starts.
    /// Resume after relaunch: Coast is killed mid-trip and reopened 5 min later, far off the route. The
    /// first fresh fix asks for a route from there, once, and no ride starts.
    func testAResumeAfterCoastWasKilledReroutesFromTheNextFix() async throws {
        let trip = startCorner(minutes: 30)
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        let asked = reroutes.requests.count, boundaries = rides.boundaries

        // Killed; reopened 5 min later.
        clock.now = Grid.start + 300
        trips = makeSession()
        trips.loadResumable()
        XCTAssertNotNil(trips.resumable)
        trips.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(trips.guide?.id, trip.id)
        XCTAssertEqual(trips.guide?.state, .active)
        XCTAssertEqual(reroutes.requests.count, asked, "Nothing to ask from yet")

        feed([at(-1400, 200, 301)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Asked on the first fresh fix")
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.last).meters(to: Grid.spot(-1400, 200)), 0, accuracy: 1)
        XCTAssertNil(trips.ending, "Far from where it was before Coast closed is not headed away: progress counts from here")
        feed([at(-1400, 210, 302)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Once")
        XCTAssertEqual(rides.boundaries, boundaries, "No ride starts")
        XCTAssertEqual(promises.reroutes, 1)
        XCTAssertNil(promises.ways.last ?? nil, "The follower never joined, so the leg's progress is unknown: only noted as rerouted")
    }

    func testAResumeFiveMinutesLaterReroutesFromTheNextFix() async throws {
        startCorner()
        feed(line(from: (0, 0), to: (600, 0), t: 0, steps: 60))
        feed(line(from: (590, 0), to: (-1300, 0), t: 61, steps: 189))
        XCTAssertEqual(trips.ending?.reason, .headedAway)
        // Requests from the way back past the start land first.
        await settle()
        try? await Task.sleep(for: .milliseconds(20))
        let boundaries = rides.boundaries, asked = reroutes.requests.count
        clock.now += 300
        trips.resumeEnded()
        XCTAssertEqual(trips.guide?.state, .active)
        XCTAssertEqual(reroutes.requests.count, asked, "Nothing to ask from yet")
        feed([at(-1400, 200, clock.now.timeIntervalSince(Grid.start) + 1)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Asked on the first fresh fix")
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.last).meters(to: Grid.spot(-1400, 200)), 0, accuracy: 1)
        XCTAssertEqual(trips.routes[0]?.path.first.map { $0.meters(to: Grid.spot(-1400, 200)) } ?? .infinity, 0, accuracy: 1)
        feed([at(-1400, 210, clock.now.timeIntervalSince(Grid.start) + 1)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Once")
        XCTAssertEqual(rides.boundaries, boundaries, "No ride starts")
    }

    // MARK: Resume times the leg again, and its reroute waits for a fix that can decide

    /// The current ride leg's deadline: its live or scheduled arrival plus 15 min.
    private func rideDeadline(_ trip: TripGuide) throws -> Date {
        try XCTUnwrap(trip.moment(at: clock.now).rideArrival) + TripMonitor.rideGrace
    }

    /// Overdue on a train whose live arrival was seen, then Resume: the ride is timed again from the Resume, without
    /// the old train or its arrival, so the next wake doesn't end the trip again. Its own new deadline still does.
    func testResumingAnOverdueTrainTimesTheRideAgainThroughTheNextWake() throws {
        var live = LiveTransit()
        let train = LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: Grid.start + 180, departs: Grid.start + 180),
                                                  .init(stop: "L06", arrives: Grid.start + 29 * 60, departs: Grid.start + 29 * 60)],
                              trip: "T1")
        live.set(SubwayFeed(updated: Grid.start, trains: [train]), for: "gtfs-l")
        let trip = trainTrip(live: live)
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        wake(until: Grid.start + 50 * 60)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, Grid.start + 44 * 60, "The live arrival plus 15 min")

        clock.now = Grid.start + 46 * 60
        let resumed = clock.now
        trips.resumeEnded()
        XCTAssertEqual(trip.state, .active)
        XCTAssertEqual(trip.legStarted, resumed, "The ride is timed from the Resume")
        let due = try rideDeadline(trip)
        XCTAssertEqual(due, resumed + (3 + 6) * 60 + TripMonitor.rideGrace, "Scheduled from here, not the old train's arrival")
        XCTAssertEqual(trips.wakeAt, due)
        clock.now += 1
        trips.wakeUp()
        XCTAssertNil(trips.ending, "The next wake leaves it running")
        XCTAssertEqual(trip.state, .active)
        wake(until: due)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, due, "Its own deadline still ends it")
    }

    /// Killed on the train and reopened after its deadline: the relaunch check keeps the original deadline and ends
    /// the trip there. Resume then times the ride from here, through the next wake and another kill.
    func testResumingAnOverdueTrainAfterCoastWasKilledStaysActiveThroughTheNextWake() throws {
        let trip = trainTrip()
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        let original = try rideDeadline(trip)
        clock.now = original + 120
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertEqual(reopened.ending?.at, original, "The first relaunch check keeps the original deadline")
        XCTAssertTrue(reopened.canResume)

        reopened.resumeEnded()
        let resumed = try XCTUnwrap(reopened.guide)
        XCTAssertEqual(resumed.state, .active)
        XCTAssertEqual(resumed.legStarted, clock.now, "The ride is timed from the Resume")
        clock.now += 1
        reopened.wakeUp()
        XCTAssertNil(reopened.ending, "The next wake leaves it running")
        XCTAssertEqual(resumed.state, .active)

        // Killed again a minute later: the file holds the new leg start, so the relaunch check doesn't end it.
        clock.now += 60
        let again = makeSession()
        again.loadResumable()
        again.resume(control: rides, source: NoLiveTimes())
        XCTAssertNil(again.ending)
        XCTAssertEqual(again.guide?.state, .active)
        again.close()
        reopened.close()
    }

    /// Ended overdue in memory, then killed: the relaunched Resume times the ride from here too.
    func testAnOverdueTrainEndedBeforeCoastWasKilledResumesThroughTheNextWake() throws {
        trips.start(trainTrip(), routes: [:], navigator: .coast)
        clock.now = Grid.start + 60
        trips.next()
        wake(until: Grid.start + 3600)
        let ended = try XCTUnwrap(trips.ending)
        XCTAssertEqual(ended.reason, .overdue)
        clock.now = ended.at + 120
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        let resumed = try XCTUnwrap(reopened.guide)
        XCTAssertEqual(resumed.state, .active)
        XCTAssertEqual(resumed.legStarted, clock.now)
        clock.now += 1
        reopened.wakeUp()
        XCTAssertNil(reopened.ending, "The next wake leaves it running")
        XCTAssertEqual(resumed.state, .active)
        reopened.close()
    }

    // MARK: Resume with the timetable's own runs

    private typealias F = TransitFixtures
    private let sunday: Int32 = 20261220

    /// Lane A's compiled L timetable: from Bedford Av at 01:09:30, 01:21:30, 01:33:30, 01:45:30 and 01:57:30 on Sunday
    /// 20 December 2026, each 9 min to 14 St-Union Sq. A 2 min walk to Bedford Av at 01:05 catches the 01:09:30.
    private func timetableTrip() throws -> (trip: TripGuide, map: TransitMap) {
        clock.now = F.at(sunday, "01:05")
        let map = try F.laneA(["l-supplement"], at: F.at(sunday, "01:05"))
        var query = TransitQuery(from: F.bedford, to: try F.spot(map, "L03"), date: F.at(sunday, "01:05"), skating: false, hops: false,
                                 mph: 3, reach: 0.4)
        query.maxRides = 1
        let ride = try XCTUnwrap(map.find(query)?.rides.first)
        XCTAssertEqual(ride.scheduledDeparts, F.at(sunday, "01:09:30"))
        XCTAssertNotNil(ride.run)
        let walk = TransitMove(from: F.bedford, to: ride.from.spot, toward: "Bedford Av", miles: 0.05, minutes: 2, walking: true)
        let skate = TransitMove(from: ride.to.spot, to: moved(ride.to.spot, east: 300, north: 0), toward: "", miles: 300 / 1609.344, minutes: 1)
        let option = TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride), .move(skate)], extraFares: 0))
        return (guide(option, live: LiveTransit(schedule: map)), map)
    }

    /// Ends overdue on the 01:09:30, which was due at 01:18:30, so at 01:33:30.
    private func overdueOnTheTimetable(_ trip: TripGuide) throws {
        clock.now = F.at(sunday, "01:05")
        trips.start(trip, routes: [:], navigator: .coast)
        clock.now = F.at(sunday, "01:08")
        trips.next()
        XCTAssertEqual(trip.boardedRun?.departs, F.at(sunday, "01:09:30"))
        XCTAssertEqual(try rideDeadline(trip), F.at(sunday, "01:18:30") + TripMonitor.rideGrace)
        wake(until: F.at(sunday, "02:00"))
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, F.at(sunday, "01:33:30"))
    }

    /// In memory: Resume a minute after the end drops the 01:09:30 and waits for the next run it can catch, the 01:45:30,
    /// through the next wake and the timetable being adopted again. Its own deadline still ends it.
    func testResumingAnOverdueTimetableRideWaitsForTheNextRun() throws {
        let (trip, map) = try timetableTrip()
        try overdueOnTheTimetable(trip)
        clock.now = F.at(sunday, "01:34:30")
        trips.resumeEnded()
        XCTAssertEqual(trip.state, .active)
        XCTAssertEqual(trip.boardedRun?.departs, F.at(sunday, "01:45:30"), "The next run catchable from here")
        let due = try rideDeadline(trip)
        XCTAssertEqual(due, F.at(sunday, "01:54:30") + TripMonitor.rideGrace)
        clock.now += 1
        trips.wakeUp()
        XCTAssertNil(trips.ending, "The next wake leaves it running")
        trip.adopt(map)
        XCTAssertEqual(try rideDeadline(trip), due, "Adopting the timetable again doesn't bring the old run back")
        trips.wakeUp()
        XCTAssertNil(trips.ending)
        wake(until: due + 60)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.ending?.at, due, "Its own deadline still ends it")
    }

    /// Killed after the end, then relaunched: the Resume runs before the timetable loads, and the load that follows
    /// doesn't restore the 01:09:30. A relaunch found overdue keeps the original deadline for its first check, then
    /// Resume and the load behave the same.
    func testResumingAnOverdueTimetableRideAfterAKillWaitsForTheNextRun() async throws {
        let (trip, map) = try timetableTrip()
        try overdueOnTheTimetable(trip)
        clock.now = F.at(sunday, "01:36")
        var reopened = makeSession()
        reopened.loadSchedule = { map }
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        await reopened.loading?.value
        var resumed = try XCTUnwrap(reopened.guide)
        XCTAssertEqual(resumed.state, .active)
        XCTAssertEqual(resumed.boardedRun?.departs, F.at(sunday, "01:45:30"))
        XCTAssertEqual(resumed.moment(at: clock.now).rideArrival, F.at(sunday, "01:54:30"))
        clock.now += 1
        reopened.wakeUp()
        XCTAssertNil(reopened.ending, "The next wake leaves it running")
        reopened.close()

        // Killed on the platform before the end: the relaunch finds it overdue at the original deadline.
        let (other, _) = try timetableTrip()
        trips.close()
        trips = makeSession()
        clock.now = F.at(sunday, "01:05")
        trips.start(other, routes: [:], navigator: .coast)
        clock.now = F.at(sunday, "01:08")
        trips.next()
        clock.now = F.at(sunday, "01:35")
        reopened = makeSession()
        reopened.loadSchedule = { map }
        reopened.loadResumable()
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(reopened.ending?.reason, .overdue)
        XCTAssertEqual(reopened.ending?.at, F.at(sunday, "01:33:30"), "The first relaunch check keeps the original deadline")
        reopened.resumeEnded()
        await reopened.loading?.value
        resumed = try XCTUnwrap(reopened.guide)
        XCTAssertEqual(resumed.state, .active)
        XCTAssertEqual(resumed.boardedRun?.departs, F.at(sunday, "01:45:30"))
        clock.now += 1
        reopened.wakeUp()
        XCTAssertNil(reopened.ending, "The next wake leaves it running")
        reopened.close()
    }

    /// O7: the launch offer itself lapses at the end of the window. Shown at minute nine, it goes at minute ten: the
    /// promise closes unchecked and the file goes. A tap after that resumes nothing.
    func testTheLaunchOfferToResumeGoesAtTheEndOfTheWindow() throws {
        trips.resignedActive()
        startCorner()
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        wake(until: Grid.start + 3600)
        let ended = try XCTUnwrap(trips.ending)
        clock.now = ended.at + 540
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable, "Offered at minute nine")
        XCTAssertEqual(reopened.wakeAt, ended.until, "Until minute ten")
        clock.now = ended.until
        reopened.wakeUp()
        XCTAssertNil(reopened.resumable, "The offer goes with the window")
        XCTAssertEqual(promises.closed, [false], "The promise closes, unchecked")
        XCTAssertNil(TripStore(url: folder.appending(path: "trip.json")).load(at: clock.now), "And the file goes")
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertNil(reopened.guide, "A late tap resumes nothing")
    }

    /// O7, when Coast slept through its timer: a tap on the offer after the window settles it instead of resuming.
    func testATapOnAResumeOfferPastItsWindowResumesNothing() throws {
        trips.resignedActive()
        startCorner()
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        wake(until: Grid.start + 3600)
        let ended = try XCTUnwrap(trips.ending)
        clock.now = ended.at + 540
        let reopened = makeSession()
        reopened.promises = promises
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable)
        clock.now = ended.until + 5
        reopened.resume(control: rides, source: NoLiveTimes())
        XCTAssertNil(reopened.guide, "Nothing resumes")
        XCTAssertNil(reopened.resumable)
        XCTAssertFalse(reopened.canResume)
        XCTAssertEqual(promises.closed, [false])
        XCTAssertNil(TripStore(url: folder.appending(path: "trip.json")).load(at: clock.now))
    }

    /// Coast killed 5 min into the corner trip, then reopened and resumed at `t`: a reroute is owed from the next
    /// fix that can decide it.
    private func resumeAfterAKill(at t: Double) {
        startCorner(minutes: 30)
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        clock.now = Grid.start + t
        trips = makeSession()
        trips.promises = promises
        trips.loadResumable()
        trips.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(trips.guide?.state, .active)
    }

    /// A 500 m fix centred on the line says nothing about the street, so the owed reroute waits for one that does.
    func testARoughFixOnTheLineDoesntUseUpTheResumesReroute() async throws {
        resumeAfterAKill(at: 300)
        let asked = reroutes.requests.count
        feed([at(300, 0, 301, accuracy: 500)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked, "500 m can't tell one street from the next")
        feed([at(-1400, 200, 302)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "The first fix that can tell asks")
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.last).meters(to: Grid.spot(-1400, 200)), 0, accuracy: 1)
    }

    /// A good fix 40 m off the line: too far to join it at 20 m, so Apple is asked from there. Apple's answer decides
    /// whether stepping back onto the old route is the way.
    func testAGoodFixFortyMetersOffTheLineAsksForARoute() async throws {
        resumeAfterAKill(at: 300)
        let asked = reroutes.requests.count
        feed([at(300, 40, 301)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Between joining and the 60 m rejoin, still asked")
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.last).meters(to: Grid.spot(300, 40)), 0, accuracy: 1)
        feed([at(300, 50, 302)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1, "Once")
    }

    /// Joining the line settles what the resume owed: nothing is asked.
    func testJoiningTheLineSettlesTheResumesReroute() async throws {
        resumeAfterAKill(at: 300)
        feed(line(from: (300, 0), to: (320, 0), t: 301, steps: 2))
        XCTAssertEqual(trips.follower?.phase, .following)
        feed(line(from: (330, 0), to: (400, 0), t: 304, steps: 7))
        await settle()
        XCTAssertTrue(reroutes.requests.isEmpty)
    }

    /// Resumed inside a saved backoff: the reroute stays owed while the gate says wait, with a pointer meanwhile. It
    /// asks once the gate allows, and a failed request is owed again and retried after its own backoff.
    func testAThrottledResumeKeepsItsRerouteAndRetriesWithBackoff() async throws {
        reroutes.failure = .offline
        startCorner(minutes: 30)
        let first = try XCTUnwrap(missTheLeft())
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1)
        let t = first.time.timeIntervalSince(Grid.start)

        // Killed, and resumed 5 s later: the saved backoff runs until 20 s after the failure.
        clock.now = first.time + 5
        trips = makeSession()
        trips.loadResumable()
        trips.resume(control: rides, source: NoLiveTimes())
        feed([at(1300, 300, t + 6), at(1300, 310, t + 19)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, 1, "Still backing off")
        XCTAssertEqual(trips.recovery.state, .back, "A pointer meanwhile")
        feed([at(1300, 320, t + 20)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, 2, "Asked once the gate allows")
        XCTAssertEqual(trips.recovery.state, .failed(RouteRecovery.offline))

        // The second failure waits 40 s from when it landed.
        reroutes.failure = nil
        feed([at(1300, 330, t + 21), at(1300, 340, t + 59)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, 2, "Backing off: 40 s")
        feed([at(1300, 350, t + 60)])
        await settle()
        XCTAssertEqual(reroutes.requests.count, 3, "Retried after the backoff")
        XCTAssertNotEqual(trips.routes[0], corner, "The new route lands")
        XCTAssertEqual(trips.gate.asked, 3, "Every request counts toward the trip's 12")
    }

    /// Resumed on screen inside the backoff of a failed request: the recent fix can't ask yet, so the reroute stays
    /// owed with a pointer meanwhile, and is asked once the gate allows.
    func testAnInMemoryResumeInsideABackoffStillOwesItsReroute() async throws {
        reroutes.failure = .offline
        startCorner()
        XCTAssertNotNil(missTheLeft())
        await settle()
        // Straight on east, offline, until the trip ends as headed away. Each retry fails and backs off longer.
        var t = 113.0
        while trips.ending == nil, t < 600 {
            feed([at(1130 + (t - 113) * 10, 0, t)])
            if trips.recovery.state == .loading { await settle() }
            t += 1
        }
        XCTAssertEqual(trips.ending?.reason, .headedAway)
        let asked = reroutes.requests.count
        XCTAssertGreaterThan(asked, 1)
        reroutes.failure = nil
        clock.now += 5
        XCTAssertEqual(trips.gate.decide(now: clock.now), .pointer, "Set up inside the saved backoff")
        trips.resumeEnded()
        await settle()
        XCTAssertEqual(trips.guide?.state, .active)
        XCTAssertEqual(reroutes.requests.count, asked, "Not yet")
        XCTAssertEqual(trips.recovery.state, .back, "A pointer meanwhile")
        let x = try XCTUnwrap(trips.guide?.fix).spot, now = clock.now.timeIntervalSince(Grid.start)
        XCTAssertNotNil(feedUntilAsked((1...200).map { TripFix(spot: moved(x, east: 0, north: Double($0)), accuracy: 5,
                                                                  time: Grid.start + now + Double($0)) }), "Asked once the gate allows")
        await settle()
        XCTAssertEqual(reroutes.requests.count, asked + 1)
        XCTAssertNotEqual(trips.routes[0], corner)
    }

    /// Resumed on screen with only a rough recent fix: it can't tell the street, so it isn't where Apple is asked from.
    /// The next good fix is.
    func testAnInMemoryResumeDoesntAskFromARoughFix() async throws {
        startCorner()
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        // Then only 400 m fixes, the last 10 s before the deadline: the trip keeps the latest as where the rider is.
        feed((4...89).map { at(300, 300, Double($0) * 10, accuracy: 400) })
        wake(until: Grid.start + 3600)
        XCTAssertEqual(trips.ending?.reason, .overdue)
        XCTAssertEqual(trips.guide?.fix?.accuracy, 400)
        clock.now += 5
        trips.resumeEnded()
        await settle()
        XCTAssertEqual(trips.guide?.state, .active)
        XCTAssertTrue(reroutes.requests.isEmpty, "Not from a 400 m fix")
        XCTAssertNotEqual(trips.recovery.state, .loading)
        let t = clock.now.timeIntervalSince(Grid.start)
        XCTAssertNotNil(feedUntilAsked([at(300, 320, t + 1)]))
        await settle()
        XCTAssertEqual(try XCTUnwrap(reroutes.requests.last).meters(to: Grid.spot(300, 320)), 0, accuracy: 1)
    }

    /// A reroute a resume owed belongs to its leg. Next onto another street leg doesn't carry it over, so a first fix
    /// off that leg's line spends none of the trip's 12.
    func testANewLegDoesntInheritTheResumesOwedReroute() async {
        func route(_ points: [(Double, Double)], walking: Bool) -> FrozenRoute {
            let path = Grid.path(points), meters = Spot.length(path)
            return FrozenRoute(path: path, steps: [FrozenStep(instructions: "", notice: nil, meters: meters, path: path)],
                               mode: walking ? .walking : .cycling, meters: meters, notices: [])
        }
        trips.start(trainTrip(), routes: [0: route([(0, 900), (0, 1000)], walking: true), 2: route([(1200, 1000), (1500, 1000)], walking: false)],
                    navigator: .coast)
        clock.now = Grid.start + 30
        trips = makeSession()
        trips.loadResumable()
        trips.resume(control: rides, source: NoLiveTimes())
        XCTAssertEqual(trips.guide?.index, 0, "The walk, with its reroute owed")
        trips.next()
        trips.next()
        XCTAssertEqual(trips.guide?.index, 2)
        XCTAssertEqual(trips.follower?.phase, .acquiring)
        feed([at(1300, 1100, 31)])
        await settle()
        XCTAssertTrue(reroutes.requests.isEmpty, "The new leg owes nothing")
    }

    /// The trip's 12 are used before Coast was killed: the resumed trip points back and asks nothing.
    func testAResumeAtTheCapOnlyPoints() async throws {
        var gate = RerouteGate()
        for i in 0..<RerouteGate.cap { gate.request(at: Grid.start - 3600 + Double(i) * 60) }
        trips.start(guide(skate(to: (1000, 1000), meters: 2000, minutes: 30)), routes: [0: corner], navigator: .coast, gate: gate)
        feed(line(from: (0, 0), to: (300, 0), t: 0, steps: 30))
        clock.now = Grid.start + 300
        trips = makeSession()
        trips.loadResumable()
        trips.resume(control: rides, source: NoLiveTimes())
        feed((1...20).map { at(-1400, 200 + Double($0) * 10, 300 + Double($0)) })
        await settle()
        XCTAssertTrue(reroutes.requests.isEmpty, "The trip's 12 are used")
        XCTAssertEqual(trips.recovery.state, .back)
    }

    /// A2: a fix from just before Resume, at the door, helps find the route but never arrives: arrival can't be
    /// undone. The first fix after Resume at the door does arrive.
    func testAFixFromJustBeforeAResumeAtTheDoorIsNoArrival() {
        resumeAfterAKill(at: 300)
        deliver(at(1000, 1000, 297))
        XCTAssertEqual(trips.guide?.state, .active, "Three seconds before Resume: not where the rider is now")
        XCTAssertEqual(trips.guide?.fix?.time, Grid.start + 297, "It still counts toward finding the route")
        feed([at(1000, 1000, 301)])
        XCTAssertEqual(trips.guide?.state, .arrived)
    }

    /// A2 at Start too: a cached fix at the door from just before Start doesn't end the trip.
    func testAFixFromJustBeforeStartAtTheDoorIsNoArrival() {
        clock.now = Grid.start + 60
        let trip = startCorner()
        deliver(at(1000, 1000, 57))
        XCTAssertEqual(trip.state, .active)
        XCTAssertEqual(trip.fix?.time, Grid.start + 57)
    }
}
