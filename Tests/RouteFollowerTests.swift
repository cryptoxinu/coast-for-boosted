import XCTest
@testable import Coast

/// Synthetic routes in local meters east and north of a Williamsburg corner.
enum Grid {
    static let origin = Spot(lat: 40.7146, lon: -73.9681)

    static func spot(_ east: Double, _ north: Double) -> Spot {
        Spot(lat: origin.lat + north / 110_540, lon: origin.lon + east / (111_320 * cos(origin.lat * .pi / 180)))
    }

    static func path(_ points: [(Double, Double)]) -> [Spot] { points.map { spot($0.0, $0.1) } }

    /// A: east 100 m, left, north 100 m, right, east 100 m.
    static let routeA = FrozenRoute(
        path: path([(0, 0), (100, 0), (100, 100), (200, 100)]),
        steps: [
            FrozenStep(instructions: "", notice: nil, meters: 100, path: path([(0, 0), (100, 0)])),
            FrozenStep(instructions: "Turn left onto North St", notice: nil, meters: 100, path: path([(100, 0), (100, 100)])),
            FrozenStep(instructions: "Turn right onto Kent Ave", notice: nil, meters: 100, path: path([(100, 100), (200, 100)])),
            FrozenStep(instructions: "Arrive at the destination", notice: nil, meters: 0, path: path([(200, 100)])),
        ],
        mode: .cycling, meters: 300, notices: [])

    /// B: north 100 m, then east 200 m. Faster in the test, never chosen.
    static let routeB = FrozenRoute(
        path: path([(0, 0), (0, 100), (200, 100)]),
        steps: [
            FrozenStep(instructions: "", notice: nil, meters: 100, path: path([(0, 0), (0, 100)])),
            FrozenStep(instructions: "Turn right onto Kent Ave", notice: nil, meters: 200, path: path([(0, 100), (200, 100)])),
        ],
        mode: .cycling, meters: 300, notices: [])

    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Accurate fixes at 5 m/s along the given points, so each fix's time follows the distance covered.
    static func fixes(_ points: [(Double, Double)], from time: Date = start, accuracy: Double = 5) -> [TripFix] {
        var clock = time, last: Spot?
        return points.map { point in
            let here = spot(point.0, point.1)
            if let last { clock += max(1, last.meters(to: here) / 5) }
            last = here
            return TripFix(spot: here, accuracy: accuracy, time: clock)
        }
    }
}

final class RouteFollowerTests: XCTestCase {
    private func feed(_ follower: inout RouteFollower, _ fixes: [TripFix]) -> [FollowEvent] {
        fixes.flatMap { follower.ingest($0, now: $0.time) }
    }

    private func cues(_ events: [FollowEvent]) -> [String] {
        events.compactMap { if case .cue(let cue, let stage) = $0 { "\(cue.turn.rawValue)/\(stage.rawValue)" } else { nil } }
    }

    func testCuesComeFromTheAcceptedStepsWithTurnsFromTheLine() {
        let follower = RouteFollower(route: Grid.routeA)
        XCTAssertEqual(follower.cues.map(\.turn), [.left, .right, .arrive])
        XCTAssertEqual(follower.cues.map(\.text), ["Turn left onto North St", "Turn right onto Kent Ave", "Arrive at the destination"])
        XCTAssertEqual(follower.cues[0].along, 100, accuracy: 1)
        XCTAssertEqual(follower.cues[1].along, 200, accuracy: 1)
        XCTAssertEqual(follower.cues[2].along, 300, accuracy: 1)
    }

    func testARouteWithoutStepsStillArrives() {
        let bare = FrozenRoute(path: Grid.routeA.path, steps: [], mode: .walking, meters: 300, notices: [])
        XCTAssertEqual(RouteFollower(route: bare).cues.map(\.turn), [.arrive])
    }

    func testAStepThatDoesNotLieOnTheLineMakesNoCue() {
        var steps = Grid.routeA.steps
        steps[1] = FrozenStep(instructions: "Turn left onto Elsewhere", notice: nil, meters: 100, path: Grid.path([(500, 500)]))
        let route = FrozenRoute(path: Grid.routeA.path, steps: steps, mode: .cycling, meters: 300, notices: [])
        XCTAssertEqual(RouteFollower(route: route).cues.map(\.text), ["Turn right onto Kent Ave", "Arrive at the destination"])
    }

    /// Route A while B is faster: progress is measured on A, one approach and one turn cue, no repeats on jitter.
    func testFollowsTheAcceptedLineWithOneCueEach() {
        var follower = RouteFollower(route: Grid.routeA)
        var events = feed(&follower, Grid.fixes([(0, 0), (10, 0), (50, 0)]))
        XCTAssertEqual(follower.phase, .following)
        XCTAssertEqual(cues(events), ["left/approach"])
        let late = Grid.start + 18
        events = feed(&follower, [TripFix(spot: Grid.spot(90, 0), accuracy: 5, time: late),
                                  TripFix(spot: Grid.spot(88, 3), accuracy: 5, time: late + 1),
                                  TripFix(spot: Grid.spot(91, -2), accuracy: 5, time: late + 2)])
        XCTAssertEqual(cues(events), ["left/now"], "One turn cue, then jitter repeats nothing")
        events = feed(&follower, Grid.fixes([(100, 10), (100, 30)], from: late + 6))
        XCTAssertEqual(cues(events), [])
        XCTAssertEqual(follower.next?.turn, .right)
        XCTAssertEqual(follower.remaining, 170, accuracy: 2)
        XCTAssertEqual(follower.toNext ?? 0, 70, accuracy: 2)
    }

    func testAWalkCuesCloserToTheTurn() {
        let walk = FrozenRoute(path: Grid.routeA.path, steps: Grid.routeA.steps, mode: .walking, meters: 300, notices: [])
        var follower = RouteFollower(route: walk)
        let events = feed(&follower, Grid.fixes([(0, 0), (10, 0), (50, 0), (70, 0)]))
        XCTAssertEqual(cues(events), ["left/approach"], "Walking approach is at most 35 m out")
    }

    func testADetourAlertsOnceAndRejoiningReplaysNothing() {
        var follower = RouteFollower(route: Grid.routeA)
        var events = feed(&follower, Grid.fixes([(0, 0), (30, 0), (60, 0), (90, 0), (100, 0)]))
        XCTAssertEqual(cues(events), ["left/approach", "left/now"])
        // Carries straight on past the left turn.
        events = feed(&follower, Grid.fixes([(140, 0), (150, 0), (160, 0), (170, 0), (180, 0), (190, 0)], from: Grid.start + 30))
        XCTAssertEqual(events.filter { $0 == .offRoute }.count, 1)
        XCTAssertEqual(follower.phase, .offRoute)
        XCTAssertEqual(cues(events), [])
        XCTAssertFalse(events.contains(.arrived))
        // Comes back the same way and turns.
        events = feed(&follower, Grid.fixes([(150, 0), (110, 0), (100, 0), (100, 10), (100, 20)], from: Grid.start + 60))
        XCTAssertEqual(events.filter { $0 == .backOnRoute }.count, 1)
        XCTAssertEqual(follower.phase, .following)
        XCTAssertEqual(cues(events), [], "The missed left is never spoken again")
        XCTAssertEqual(follower.next?.turn, .right)
    }

    func testOneStrayOrInaccurateFixIsNotADetour() {
        var follower = RouteFollower(route: Grid.routeA)
        _ = feed(&follower, Grid.fixes([(0, 0), (10, 0), (20, 0)]))
        var events = follower.ingest(TripFix(spot: Grid.spot(30, 60), accuracy: 5, time: Grid.start + 6), now: Grid.start + 6)
        events += follower.ingest(TripFix(spot: Grid.spot(40, 80), accuracy: 60, time: Grid.start + 8), now: Grid.start + 8)
        events += feed(&follower, Grid.fixes([(40, 0), (50, 0)], from: Grid.start + 10))
        XCTAssertFalse(events.contains(.offRoute))
        XCTAssertEqual(follower.phase, .following)
    }

    func testGoingTheWrongWayIsOffRoute() {
        var follower = RouteFollower(route: Grid.routeA)
        _ = feed(&follower, Grid.fixes([(0, 0), (20, 0), (50, 0), (80, 0)]))
        let events = feed(&follower, Grid.fixes([(60, 0), (40, 0), (30, 0)], from: Grid.start + 20))
        XCTAssertEqual(events.filter { $0 == .offRoute }.count, 1)
    }

    func testArrivalTakesTwoFixesOnTheLastStretch() {
        var follower = RouteFollower(route: Grid.routeA)
        _ = feed(&follower, Grid.fixes([(100, 80), (100, 100)]))
        var events = feed(&follower, Grid.fixes([(160, 100), (185, 100)], from: Grid.start + 10))
        XCTAssertFalse(events.contains(.arrived))
        events = follower.ingest(TripFix(spot: Grid.spot(195, 100), accuracy: 5, time: Grid.start + 20), now: Grid.start + 20)
        XCTAssertEqual(events.filter { $0 == .arrived }.count, 1)
        XCTAssertEqual(follower.phase, .arrived)
        XCTAssertTrue(follower.ingest(TripFix(spot: Grid.spot(199, 100), accuracy: 5, time: Grid.start + 21), now: Grid.start + 21).isEmpty)
    }

    /// A loop that starts 10 m from where it ends doesn't finish at the start.
    func testPassingNearTheEndEarlyIsNotArrival() {
        let loop = FrozenRoute(path: Grid.path([(0, 0), (100, 0), (100, 100), (0, 100), (0, 10)]), steps: [], mode: .walking,
                               meters: 390, notices: [])
        var follower = RouteFollower(route: loop)
        let events = feed(&follower, Grid.fixes([(0, 0), (3, 0), (8, 0), (5, 2)]))
        XCTAssertFalse(events.contains(.arrived))
        XCTAssertLessThan(follower.along, 20)
    }

    func testAGPSGapPausesTurnsThenFreshFixesPickUpWhereItWas() {
        var follower = RouteFollower(route: Grid.routeA)
        _ = feed(&follower, Grid.fixes([(0, 0), (20, 0), (40, 0)]))
        let lastGood = Grid.start + 8
        XCTAssertTrue(follower.check(now: lastGood + 5).isEmpty)
        XCTAssertEqual(follower.check(now: lastGood + 45), [.uncertain])
        XCTAssertEqual(follower.check(now: lastGood + 50), [], "Said once")
        XCTAssertEqual(follower.phase, .uncertain)
        // A queued batch from before the gap, delivered late, is too old to use.
        var events = follower.ingest(TripFix(spot: Grid.spot(60, 0), accuracy: 5, time: lastGood + 4), now: lastGood + 46)
        XCTAssertEqual(follower.phase, .uncertain)
        XCTAssertTrue(events.isEmpty)
        // Out of a tunnel: two fresh fixes further on, near the turn already passed.
        events = follower.ingest(TripFix(spot: Grid.spot(100, 40), accuracy: 8, time: lastGood + 47), now: lastGood + 47)
        events += follower.ingest(TripFix(spot: Grid.spot(100, 50), accuracy: 8, time: lastGood + 49), now: lastGood + 49)
        XCTAssertEqual(follower.phase, .following)
        XCTAssertFalse(cues(events).contains { $0.hasPrefix("left") }, "No late cue for the left that was passed in the gap")
        XCTAssertEqual(follower.along, 150, accuracy: 3)
    }

    func testFixesOutOfOrderOrFromTheFutureAreIgnored() {
        var follower = RouteFollower(route: Grid.routeA)
        _ = feed(&follower, Grid.fixes([(0, 0), (20, 0), (40, 0)]))
        let along = follower.along
        _ = follower.ingest(TripFix(spot: Grid.spot(80, 0), accuracy: 5, time: Grid.start + 2), now: Grid.start + 10)
        _ = follower.ingest(TripFix(spot: Grid.spot(80, 0), accuracy: 5, time: Grid.start + 60), now: Grid.start + 10)
        XCTAssertEqual(follower.along, along)
    }

    /// Two decks or parallel streets the same distance away: the follower doesn't jump between them.
    func testItDoesNotJumpToAFarPartOfTheLineThatPassesClose() {
        let hairpin = FrozenRoute(path: Grid.path([(0, 0), (200, 0), (200, 6), (0, 6)]), steps: [], mode: .walking, meters: 406, notices: [])
        var follower = RouteFollower(route: hairpin)
        _ = feed(&follower, Grid.fixes([(0, 0), (20, 0), (40, 3)]))
        XCTAssertLessThan(follower.along, 60, "Stays on the first stretch, never the return 6 m away")
    }

    func testProgressAndAcquiringBeforeTheFirstGoodFixes() {
        var follower = RouteFollower(route: Grid.routeA)
        XCTAssertEqual(follower.phase, .acquiring)
        _ = follower.ingest(TripFix(spot: Grid.spot(0, 0), accuracy: 40, time: Grid.start), now: Grid.start)
        XCTAssertEqual(follower.phase, .acquiring, "Too rough to match")
        _ = feed(&follower, Grid.fixes([(100, 40), (100, 50)], from: Grid.start + 2))
        XCTAssertEqual(follower.phase, .following, "Joins mid-route")
        XCTAssertEqual(follower.progress, 0.5, accuracy: 0.02)
    }
}
