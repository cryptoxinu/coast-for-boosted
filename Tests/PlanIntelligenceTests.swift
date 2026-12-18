import MapKit
import XCTest
@testable import Coast

private let newYork = TimeZone(identifier: "America/New_York")!

/// Apple's answer for every cycling request: the set paths in order, or the straight line. Counts the requests.
private final class CountedRoutes: RouteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let cycling: [PlannedRoute]?
    private let transit: Double?
    private var asked: [Bool] = []
    /// `transit` nil fails Apple's transit time, as an unreachable MapKit does.
    init(cycling: [PlannedRoute]? = nil, transit: Double? = 30) {
        self.cycling = cycling
        self.transit = transit
    }

    /// The walking flag of each route request, in order.
    var requests: [Bool] { lock.withLock { asked } }

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
        lock.withLock { asked.append(walking) }
        if !walking, let cycling { return cycling }
        let miles = from.miles(to: to) * 1.3
        // Apple's answer always carries its route; a walking request gets a walking one.
        let frozen = walking ? FrozenRoute(path: [from, to], steps: [], mode: .walking, meters: miles * 1609.344, notices: []) : nil
        return [PlannedRoute(path: [from, to], miles: miles, notices: [], frozen: frozen)]
    }
    func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date {
        guard let transit else { throw URLError(.notConnectedToInternet) }
        return leaving.addingTimeInterval(transit * 60)
    }
}

/// Thirteen hours around the trip, each changed by `change`. Nil fails like an unreachable weather service.
private struct Forecast: ForecastSource {
    var change: (@Sendable (inout WeatherHour) -> Void)?
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
        guard let change else { throw URLError(.notConnectedToInternet) }
        let hours = (-6...6).map { offset in
            var hour = WeatherHour(date: date.addingTimeInterval(Double(offset) * 3600 - 60), celsius: 18)
            change(&hour)
            return hour
        }
        return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com/w")!))
    }
}

/// The relay, answered from memory: a status and body per path, or a timeout. Records every path asked for.
private final class RelayAnswers: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var paths: [String] = []
    nonisolated(unsafe) static var answers: [String: (status: Int, body: Data)] = [:]
    nonisolated(unsafe) static var timeouts: Set<String> = []
    private static let lock = NSLock()

    static func reset(_ answers: [String: (status: Int, body: Data)] = [:], timeouts: Set<String> = []) {
        lock.withLock {
            paths = []
            self.answers = answers
            self.timeouts = timeouts
        }
    }
    static var asked: [String] { lock.withLock { paths } }
    static func relay() -> RelayTransit {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RelayAnswers.self]
        return RelayTransit(base: URL(string: "https://relay.example")!, session: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path() ?? ""
        let (answer, timesOut) = Self.lock.withLock {
            Self.paths.append(path)
            return (Self.answers[path], Self.timeouts.contains(path))
        }
        if timesOut {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer?.status ?? 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer?.body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class PlanIntelligenceTests: XCTestCase {
    private let bedford = Spot(lat: 40.7177, lon: -73.9571), unionSquare = Spot(lat: 40.7359, lon: -73.9911)
    private let bryantPark = Spot(lat: 40.7536, lon: -73.9832)

    override func tearDown() {
        RelayAnswers.reset()
        super.tearDown()
    }

    private func date(_ day: Int, _ hour: Int, minute: Int = 0) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
    }
    private func bundled() async throws -> PlanData {
        let data = await PlanData.load()
        XCTAssertNotNil(data.streets)
        XCTAssertNotNil(data.terrain)
        return data
    }
    private func rider(_ percent: Int?) -> PlanRider {
        PlanRider(charge: percent.map { ChargeReading(percent: $0, date: .now) }, reserve: 15, mode: 4,
                  energy: RangeModel(history: [], source: "", setup: Setup(parts: Parts(mm: 105, teeth: 68)), modes: 5, current: 4, model: .miniX))
    }
    private func plan(_ percent: Int? = 95, from: Spot, to: Spot, routes: CountedRoutes = CountedRoutes(), data: PlanData? = nil,
                      weather: (@Sendable (inout WeatherHour) -> Void)? = { _ in }, live: any LiveSource = NoLiveTimes(),
                      at time: Date? = nil) async throws -> TripPlan {
        let planner = TripPlanner(routes: routes, forecast: Forecast(change: weather), live: live)
        let loaded = if let data { data } else { try await bundled() }
        return try await planner.plan(from: from, to: to, rider: rider(percent), data: loaded, at: time ?? date(16, 12))
    }
    private func stop(_ id: String, _ spot: Spot) -> TransitStop { TransitStop(index: 0, id: id, name: id, spot: spot, accessible: true, bus: false) }
    private func ride(_ route: String, _ from: String, _ to: String, wait: Double = 3, minutes: Double) -> TransitStep {
        .ride(TransitRide(route: route, toward: "", from: stop(from, bedford), to: stop(to, unionSquare), path: [bedford, unionSquare],
                          scheduledWait: wait, scheduled: minutes, wait: wait, minutes: minutes))
    }
    private func skate(_ id: String, miles: Double, safety: RoadSafety? = RoadSafety(), quality: RouteQuality = RouteQuality(painted: 1)) -> TripOption {
        TripOption(id: id, kind: .skate, draft: Itinerary(steps: [.move(TransitMove(from: bedford, to: unionSquare, toward: "", miles: miles,
                                                                                     minutes: 0, quality: quality, safety: safety))], extraFares: 0))
    }
    /// A plan from options that already have their street routes, judged with no weather at `now`.
    private func plan(_ options: [TripOption], rider: PlanRider = PlanRider(mode: 2), live: LiveTransit = LiveTransit(),
                      hours: [WeatherHour] = [], at now: Date) -> TripPlan {
        var plan = TripPlan(detailed: options, compared: [], window: TripWindow(hours: hours, start: bedford, end: unionSquare, estimate: 600),
                            credit: nil, created: now, subwayExpired: false, busExpired: false)
        plan.update(rider, mode: nil, live: live, at: now)
        return plan
    }

    // MARK: Road safety from street data

    /// Half a mile of avenue running north, and the same avenue sampled.
    private let south = Spot(lat: 40.700, lon: -74.0), north = Spot(lat: 40.708, lon: -74.0)
    private var avenue: [Spot] { [south, north] }

    func testABusyStreetWithAPaintedLaneReadsBusy() throws {
        let map = StreetMap(lines: [.painted: [avenue]], busy: [avenue])
        let (quality, roads) = try XCTUnwrap(map.profile(of: avenue))
        XCTAssertEqual(quality.painted, 1, accuracy: 0.01, "Busy traffic doesn't change the surface")
        XCTAssertEqual(roads.busyLane, 1, accuracy: 0.01)
        let score = SafetyScore(roads)
        XCTAssertEqual(score.value, 50)
        XCTAssertEqual(score.grade, .busy)
        XCTAssertNil(score.note, "It has a lane, so no line about bare busy roads")
    }

    func testAQuietLaneIsCalmAndABareBusyStreetIsNot() throws {
        let quiet = SafetyScore(try XCTUnwrap(StreetMap(lines: [.painted: [avenue]]).profile(of: avenue)).safety)
        XCTAssertEqual(quiet.value, 88)
        XCTAssertEqual(quiet.grade, .calm)

        let bare = SafetyScore(try XCTUnwrap(StreetMap(lines: [:], busy: [avenue]).profile(of: avenue)).safety)
        XCTAssertEqual(bare.value, 15)
        XCTAssertEqual(bare.grade, .busy)
        XCTAssertEqual(bare.spoken, "Road safety 15, Busy. Mostly busy roads without bike lanes.")
    }

    /// S11: a protected lane or greenway is separated from the traffic beside it.
    func testAProtectedLaneOnABusyStreetIsNotBusy() throws {
        for kind in [StreetKind.protected, .greenway] {
            let roads = try XCTUnwrap(StreetMap(lines: [kind: [avenue]], busy: [avenue]).profile(of: avenue)).safety
            XCTAssertEqual(roads.separated, 1, accuracy: 0.01)
            XCTAssertEqual(roads.busy, 0, accuracy: 0.01)
            let score = SafetyScore(roads)
            XCTAssertEqual(score.value, 100)
            XCTAssertEqual(score.grade, .calm)
            XCTAssertEqual(score.note, "Mostly protected lanes.")
        }
    }

    func testCrossingABusyStreetDoesNotCount() throws {
        let crossing = [Spot(lat: 40.704, lon: -74.003), Spot(lat: 40.704, lon: -73.997)]
        let roads = try XCTUnwrap(StreetMap(lines: [:], busy: [crossing]).profile(of: avenue)).safety
        XCTAssertEqual(roads.busy, 0)
        XCTAssertEqual(SafetyScore(roads).grade, .calm)
    }

    /// Lane T reads each stretch's lane and traffic.
    func testEachStretchKeepsItsLaneAndTraffic() {
        let middle = Spot(lat: 40.704, lon: -74.0)
        let map = StreetMap(lines: [.protected: [[south, middle]], .painted: [[middle, north]]], busy: [[middle, north]])
        let stretches = map.stretches(of: avenue)
        XCTAssertGreaterThan(stretches.count, 15)
        XCTAssertEqual(stretches.reduce(0) { $0 + $1.meters }, south.meters(to: north), accuracy: 5)
        XCTAssertEqual(stretches.first?.lane, .separated)
        XCTAssertEqual(stretches.first?.busy, false)
        XCTAssertEqual(stretches.last?.lane, .painted)
        XCTAssertEqual(stretches.last?.busy, true)
        XCTAssertEqual(stretches.last?.surface, .painted)
    }

    /// S11: without street data there's no score at all, rather than a safe-looking one.
    func testNoStreetDataGivesNoSafetyScore() async throws {
        let gap = skate("gap", miles: 2, safety: nil)
        XCTAssertNil(gap.roads)
        XCTAssertNil(gap.safety)
        // Half known isn't enough either.
        let half = TripOption(id: "half", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: bedford, to: unionSquare, toward: "", miles: 1, minutes: 0, quality: RouteQuality(), safety: RoadSafety())),
            .move(TransitMove(from: bedford, to: unionSquare, toward: "", miles: 1.5, minutes: 0))
        ], extraFares: 0))
        XCTAssertNotNil(half.roads)
        XCTAssertNil(half.safety)

        // Outside the bundled city data, through the planner.
        let away = try await plan(from: Spot(lat: 41.30, lon: -72.92), to: Spot(lat: 41.32, lon: -72.93))
        let skate = try XCTUnwrap(away.options.first { $0.kind == .skate })
        XCTAssertNil(skate.safety)
        XCTAssertNil(skate.road)
    }

    /// S11: the same surface, so only traffic tells them apart.
    func testEqualQualityRanksTheCalmerStreetFirst() {
        let busy = skate("a", miles: 2, safety: RoadSafety(busyNoLane: 1)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: .now)
        let calm = skate("b", miles: 2, safety: RoadSafety(quietLane: 1)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: .now)
        XCTAssertEqual(busy.road, calm.road)
        XCTAssertEqual(busy.minutes, calm.minutes)
        XCTAssertEqual(TripScore.ranked([busy, calm], .init()).map(\.id), ["b", "a"])
        XCTAssertEqual(busy.safety?.grade, .busy)
        XCTAssertEqual(calm.safety?.grade, .calm)
    }

    /// The five spot checks, on the bundled data.
    func testBundledStreetsReadBusyWhereTheyShould() async throws {
        let loaded = try await bundled()
        let streets = try XCTUnwrap(loaded.streets)
        XCTAssertGreaterThan(streets.busy.count, 1000)
        func score(_ path: [Spot]) throws -> SafetyScore { SafetyScore(try XCTUnwrap(streets.profile(of: path)).safety) }
        // Atlantic Ave, Vanderbilt Av to Bedford Av: a truck route without a lane.
        let atlantic = try score([Spot(lat: 40.68348, lon: -73.96689), Spot(lat: 40.68064, lon: -73.95337)])
        XCTAssertEqual(atlantic.grade, .busy)
        // A block south, along Pacific St: a quiet street.
        let pacific = try score([Spot(lat: 40.68268, lon: -73.96689), Spot(lat: 40.67984, lon: -73.95337)])
        XCTAssertNotEqual(pacific.grade, .busy)
        XCTAssertGreaterThan(pacific.value, atlantic.value + 30)
        // The Hudson River Greenway, right beside 12th Ave's traffic, and the Williamsburg Bridge path.
        XCTAssertEqual(try score([Spot(lat: 40.75415, lon: -74.00726), Spot(lat: 40.76144, lon: -74.00204)]).grade, .calm)
        XCTAssertEqual(try score([Spot(lat: 40.7138, lon: -73.9727), Spot(lat: 40.7158, lon: -73.9790)]).grade, .calm)
        // 1st Ave's protected lane, on a busy avenue.
        XCTAssertNotEqual(try score([Spot(lat: 40.7316, lon: -73.9822), Spot(lat: 40.7444, lon: -73.9729)]).grade, .busy)
    }

    // MARK: Choosing the skate route (S14)

    /// Apple's first route runs up a busy avenue without a lane; its second takes a protected lane a block over.
    private let start = Spot(lat: 40.680, lon: -73.950), end = Spot(lat: 40.708, lon: -73.950)
    private var busyAvenue: [Spot] { [start, end] }
    private var laneAvenue: [Spot] { [Spot(lat: 40.680, lon: -73.952), Spot(lat: 40.708, lon: -73.952)] }
    private func choiceData() async throws -> PlanData {
        let loaded = try await bundled()
        return PlanData(streets: StreetMap(lines: [.protected: [laneAvenue]], busy: [busyAvenue]), terrain: loaded.terrain,
                        transit: nil, subwayExpired: false, busExpired: false)
    }

    func testTheSkateRouteIsChosenForItsStreetsAndTheQuickerOneStays() async throws {
        let quick = PlannedRoute(path: busyAvenue, miles: 1.95, notices: [])
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.2, notices: [])
        let routes = CountedRoutes(cycling: [quick, calm])
        let plan = try await plan(from: start, to: end, routes: routes, data: try await choiceData())

        let chosen = try XCTUnwrap(plan.options.first { $0.id == "skate" })
        let faster = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
        XCTAssertEqual(plan.best, "skate")
        XCTAssertEqual(chosen.skateMiles, 2.2, accuracy: 0.001, "Apple's second route")
        XCTAssertEqual(chosen.safety?.grade, .calm)
        XCTAssertEqual(faster.safety?.grade, .busy)
        XCTAssertLessThan(faster.minutes, chosen.minutes)
        let extra = Int(chosen.minutes.rounded()) - Int(faster.minutes.rounded())
        XCTAssertEqual(chosen.routeNote, "\(extra) min longer · protected lanes most of the way")
        XCTAssertEqual(faster.routeNote, "\(extra) min quicker · mostly busy roads without bike lanes")
        XCTAssertNil(plan.notes[TripOption.alternateSkate], "The route note already says how it compares and why")
        assertEachCardSaysItOnce(plan)
        XCTAssertEqual(routes.requests, [false], "One cycling request, with alternates. Nothing more")
    }

    func testACalmerRouteStaysWhenTheQuickestIsChosen() async throws {
        // A long way round on the protected lane: the busy avenue wins, and the calm route is still offered.
        let quick = PlannedRoute(path: busyAvenue, miles: 1.95, notices: [])
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 3.2, notices: [])
        let plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [quick, calm]), data: try await choiceData())
        let chosen = try XCTUnwrap(plan.options.first { $0.id == "skate" })
        let other = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
        XCTAssertEqual(chosen.skateMiles, 1.95, accuracy: 0.001)
        XCTAssertEqual(other.skateMiles, 3.2, accuracy: 0.001)
        let extra = Int(other.minutes.rounded()) - Int(chosen.minutes.rounded())
        XCTAssertEqual(chosen.routeNote, "\(extra) min quicker · mostly busy roads without bike lanes")
        XCTAssertEqual(other.routeNote, "\(extra) min longer · protected lanes most of the way")
        XCTAssertEqual(plan.best, "skate")
        XCTAssertNil(plan.notes[TripOption.alternateSkate], "No “N min slower” beside “N min longer”")
        assertEachCardSaysItOnce(plan)
    }

    /// Apple lists three routes; its last is the quickest by Coast's own timing, on busy roads. Coast picks a calm one
    /// and the quickest stays one tap away, whatever Apple's order.
    func testTheQuickestOfThreeStaysWhateverAppleOrder() async throws {
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.2, notices: [])
        let longer = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.6, notices: [])
        let quick = PlannedRoute(path: busyAvenue, miles: 1.9, notices: [])
        let plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [calm, longer, quick]), data: try await choiceData())
        let chosen = try XCTUnwrap(plan.options.first { $0.id == "skate" })
        let other = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate }, "The quickest route is offered")
        XCTAssertEqual(chosen.skateMiles, 2.2, accuracy: 0.001)
        XCTAssertEqual(other.skateMiles, 1.9, accuracy: 0.001, "Apple's third route, the quickest")
        XCTAssertLessThan(other.minutes, chosen.minutes)
        XCTAssertEqual(other.safety?.grade, .busy)
    }

    /// Apple's first route isn't always quicker by Coast's own timing. Then it isn't called faster.
    func testASlowerAppleRouteIsNotCalledFaster() async throws {
        let busy = PlannedRoute(path: busyAvenue, miles: 2.3, notices: [])
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.2, notices: [])
        let plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [busy, calm]), data: try await choiceData())
        let chosen = try XCTUnwrap(plan.options.first { $0.id == "skate" })
        let other = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
        XCTAssertEqual(chosen.skateMiles, 2.2, accuracy: 0.001)
        XCTAssertLessThanOrEqual(chosen.minutes, other.minutes)
        let extra = Int(other.minutes.rounded()) - Int(chosen.minutes.rounded())
        XCTAssertEqual(other.routeNote, (extra == 0 ? "Same time" : "\(extra) min longer") + " · mostly busy roads without bike lanes")
        assertEachCardSaysItOnce(plan)
        XCTAssertFalse(chosen.routeNote?.contains("longer") ?? true, chosen.routeNote ?? "")
        XCTAssertTrue(chosen.routeNote?.hasSuffix("protected lanes most of the way") ?? false, chosen.routeNote ?? "")
    }

    /// Previewing a slower mode changes the minutes, so the route lines are worked out again.
    func testRouteLinesFollowAPreviewedMode() async throws {
        let quick = PlannedRoute(path: busyAvenue, miles: 1.95, notices: [])
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.4, notices: [])
        var plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [quick, calm]), data: try await choiceData())
        func extra() throws -> Int {
            let chosen = try XCTUnwrap(plan.options.first { $0.id == "skate" }), other = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
            return abs(Int(chosen.minutes.rounded()) - Int(other.minutes.rounded()))
        }
        let before = try extra()
        plan.update(rider(95), mode: 0, live: LiveTransit(), at: plan.updated)
        let after = try extra()
        XCTAssertNotEqual(before, after, "Beginner mode widens the gap")
        let longer = try XCTUnwrap(plan.options.first { $0.skateMiles > 2.3 })
        XCTAssertEqual(longer.routeNote, "\(after) min longer · protected lanes most of the way")
    }

    /// Screens H1: a card's lines never contradict each other or repeat themselves.
    private func assertEachCardSaysItOnce(_ plan: TripPlan, file: StaticString = #filePath, line: UInt = #line) {
        for option in plan.options {
            let text = [option.routeNote, plan.notes[option.id]].compactMap { $0 }.joined(separator: " | ")
            XCTAssertFalse(text.contains("quicker") && text.contains("slower"), text, file: file, line: line)
            XCTAssertFalse(text.contains("faster") && text.contains("quicker"), text, file: file, line: line)
            XCTAssertFalse(text.contains("Faster route") || text.contains("Busier route"), text, file: file, line: line)
            XCTAssertFalse(text.hasPrefix("Fastest"), "The tag already says it: \(text)", file: file, line: line)
            XCTAssertLessThanOrEqual(text.components(separatedBy: "busier").count, 2, text, file: file, line: line)
            if let route = option.routeNote, let cause = route.components(separatedBy: " · ").last, let note = plan.notes[option.id] {
                XCTAssertFalse(note.lowercased().contains(cause.lowercased()), "Said twice: \(text)", file: file, line: line)
            }
        }
    }

    /// Plan LOW 9: Apple's quicker route was tagged Fastest and said its cause in both lines.
    func testTheQuickerSkateRouteSaysItsCauseOnce() throws {
        let now = try date(16, 12)
        let calm = skate("skate", miles: 2.6, safety: RoadSafety(separated: 1))
        let busy = skate(TripOption.alternateSkate, miles: 2.0, safety: RoadSafety(busyNoLane: 1))
        let plan = plan([calm, busy], at: now)
        XCTAssertEqual(plan.best, "skate")
        let faster = try XCTUnwrap(plan.options.first { $0.id == TripOption.alternateSkate })
        XCTAssertEqual(plan.fastest, faster.id, "Two or more minutes quicker")
        XCTAssertTrue(faster.routeNote?.hasSuffix(" min quicker · mostly busy roads without bike lanes") ?? false, faster.routeNote ?? "")
        XCTAssertNil(plan.notes[faster.id])
        assertEachCardSaysItOnce(plan)
    }

    /// The Fastest tag with nothing against it needs no line at all; never "Fastest." beside "Fastest".
    func testFastestWithNothingAgainstItHasNoLine() throws {
        let now = try date(16, 12)
        let board = skate("skate", miles: 2).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: 30)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        XCTAssertNil(TripScore.note(board, .init(), best: subway, .init(), fastest: true, now: now))
        XCTAssertEqual(TripScore.note(board, .init(), best: subway, .init(), fastest: false, now: now),
                       "\(Int(subway.minutes.rounded()) - Int(board.minutes.rounded())) min faster.")
    }

    /// Plan LOW 3: without street data on both routes, Coast makes no claim about their streets (S11).
    func testRouteNotesNeedStreetDataOnBothRoutes() throws {
        let now = try date(16, 12)
        let quick = skate("skate", miles: 1.8, safety: nil), other = skate(TripOption.alternateSkate, miles: 2.2, safety: nil)
        let plan = plan([quick, other], at: now)
        XCTAssertEqual(plan.options.filter { $0.kind == .skate }.count, 2)
        for option in plan.options { XCTAssertNil(option.routeNote, option.id) }
        let lanes = skate("skate", miles: 2.2, safety: RoadSafety(separated: 1))
        let unknown = TripOption(id: TripOption.alternateSkate, kind: .skate, draft: Itinerary(steps: [.move(TransitMove(
            from: bedford, to: unionSquare, toward: "", miles: 1.8, minutes: 0))], extraFares: 0))
        let notes = TripScore.routes(calm: lanes.timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now),
                                     busy: unknown.timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now), TripContext(), now: now)
        XCTAssertNil(notes.calm)
        XCTAssertNil(notes.busy)
    }

    /// Both directions name the minutes against the other skate route; the fallback cost never reads "busier … busier".
    func testRouteNotesAlwaysGiveTheMinutesBetweenThem() throws {
        let now = try date(16, 12)
        func timed(_ option: TripOption) -> TripOption { option.timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now) }
        let lanes = timed(skate("skate", miles: 2.4, safety: RoadSafety(separated: 1)))
        let busy = timed(skate(TripOption.alternateSkate, miles: 2.0, safety: RoadSafety(busyLane: 0.1)))
        let gap = Int(lanes.minutes.rounded()) - Int(busy.minutes.rounded())
        XCTAssertGreaterThan(gap, 0)
        let longer = TripScore.routes(calm: lanes, busy: busy, TripContext(), now: now)
        XCTAssertEqual(longer.calm, "\(gap) min longer · protected lanes most of the way")
        XCTAssertEqual(longer.busy, "\(gap) min quicker · busy roads")
        let shorter = TripScore.routes(calm: busy, busy: lanes, TripContext(), now: now)
        XCTAssertEqual(shorter.calm, "\(gap) min quicker · better streets")
        XCTAssertEqual(shorter.busy, "\(gap) min longer · busy roads")
        let same = TripScore.routes(calm: lanes, busy: lanes, TripContext(), now: now)
        XCTAssertEqual(same.calm, "Same time · protected lanes most of the way")
        XCTAssertEqual(same.busy, "Same time · busy roads")
    }

    func testApplesFirstRouteStaysWhenItIsAlsoTheBest() async throws {
        let calm = PlannedRoute(path: [start] + laneAvenue + [end], miles: 2.2, notices: [])
        let slow = PlannedRoute(path: busyAvenue, miles: 2.4, notices: [])
        let plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [calm, slow]), data: try await choiceData())
        XCTAssertFalse(plan.options.contains { $0.id == TripOption.alternateSkate }, "The busier route has nothing to offer")
        XCTAssertNil(plan.options.first { $0.id == "skate" }?.routeNote)
    }

    func testAWalkingFallbackIsLabelledAndNotScoredAsALane() async throws {
        var path = PlannedRoute(path: laneAvenue, miles: 2, notices: [])
        path.walking = true
        let plan = try await plan(from: laneAvenue[0], to: laneAvenue[1], routes: CountedRoutes(cycling: [path]), data: try await choiceData())
        let skate = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertEqual(skate.routeNote, "No bike route here; using a walking path.")
        XCTAssertNil(skate.quality, "The protected lane beside the path isn't the rider's")
        XCTAssertNil(skate.safety)
    }

    // MARK: Walking

    func testAShortTripRecommendsWalking() async throws {
        let mccarren = Spot(lat: 40.7190, lon: -73.9560)
        let routes = CountedRoutes()
        let plan = try await plan(from: bedford, to: mccarren, routes: routes)
        let walk = try XCTUnwrap(plan.options.first { $0.kind == .walk })
        let skate = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertEqual(walk.followRoutes[0]?.mode, .walking, "Apple's walking route, not the skate's")
        XCTAssertNil(walk.routeNote, "A real walking route is no estimate")
        XCTAssertEqual(walk.walkMiles, bedford.miles(to: mccarren) * 1.3, accuracy: 0.0001)
        XCTAssertEqual(walk.minutes, walk.walkMiles / TransitOptions.walkingMPH * 60, accuracy: 0.001)
        XCTAssertNil(walk.battery)
        XCTAssertEqual(plan.best, "walk")
        XCTAssertEqual(plan.reason, "Short walk · leave the board.")
        XCTAssertEqual(plan.headline, "Short walk · leave the board.")
        XCTAssertTrue(plan.options.contains { $0.id == "skate" }, "Skating is still offered")
        XCTAssertEqual(plan.fastest, "skate")
        XCTAssertNil(plan.notes["skate"], "Its Fastest tag says it, with nothing against it")
        // Walk follows Apple's own walking route, so it asks once more.
        XCTAssertEqual(routes.requests, [false, true], "One cycling and one walking request")
    }

    func testALongerWalkIsOfferedButNotRecommended() async throws {
        // About a mile in a straight line: a 25 minute walk.
        let near = try await plan(from: bedford, to: Spot(lat: 40.7310, lon: -73.9545))
        let walk = try XCTUnwrap(near.options.first { $0.kind == .walk })
        let best = try XCTUnwrap(near.recommended)
        XCTAssertEqual(best.id, "skate")
        XCTAssertGreaterThan(walk.minutes, 12)
        XCTAssertEqual(near.notes["walk"], "\(Int(walk.minutes.rounded()) - Int(best.minutes.rounded())) min slower.")

        let far = try await plan(from: bedford, to: unionSquare)
        XCTAssertGreaterThan(bedford.miles(to: unionSquare), TripPlanner.farthestWalk)
        XCTAssertFalse(far.options.contains { $0.kind == .walk })
    }

    func testIceOrRainOnAShortTripWalks() async throws {
        let mccarren = Spot(lat: 40.7190, lon: -73.9560)
        let ice = try await plan(from: bedford, to: mccarren, weather: { $0.celsius = -3; $0.millimeters = 1 })
        XCTAssertEqual(ice.best, "walk")
        XCTAssertTrue(ice.isBlocked(try XCTUnwrap(ice.options.first { $0.kind == .skate })), "Skating stays on the list, ruled out")
        XCTAssertEqual(ice.reason, "Streets may be icy. Don’t skate.")

        let rain = try await plan(from: bedford, to: mccarren, weather: { $0.chance = 0.9; $0.millimeters = 2 })
        XCTAssertEqual(rain.best, "walk")
        XCTAssertEqual(rain.reason, "Short walk · no board on wet streets.", "Walking doesn’t keep the rider dry")
    }

    func testAShortWalkMustBeCloseToTheSkate() {
        let walk = { (minutes: Double) in
            TripOption(id: "walk", kind: .walk, draft: Itinerary(steps: [.move(TransitMove(from: self.bedford, to: self.unionSquare, toward: "",
                miles: minutes / 60 * TransitOptions.walkingMPH, minutes: 0, walking: true))], extraFares: 0))
                .timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: .now)
        }
        let board = skate("skate", miles: 1).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: .now)
        XCTAssertGreaterThan(board.minutes, 4.5)
        XCTAssertTrue(TripScore.isShortWalk(walk(11.9), among: [board]))
        XCTAssertFalse(TripScore.isShortWalk(walk(12.5), among: [board]), "Over 12 minutes")
        XCTAssertTrue(TripScore.isShortWalk(walk(9), among: []), "Nothing to skate")
        let quick = skate("quick", miles: 0.1).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: .now)
        XCTAssertFalse(TripScore.isShortWalk(walk(quick.minutes + 8.5), among: [quick]), "More than 8 minutes slower than skating")
    }

    // MARK: Recommended and Fastest

    func testRainMakesTheFastestOptionNotTheRecommendedOne() async throws {
        let plan = try await plan(from: bedford, to: bryantPark, weather: { $0.chance = 0.9; $0.millimeters = 2 })
        let best = try XCTUnwrap(plan.recommended)
        XCTAssertNotEqual(best.kind, .skate)
        XCTAssertEqual(plan.fastest, "skate")
        XCTAssertEqual(plan.notes["skate"], "Rain now.", "The Fastest tag already says fastest")
        XCTAssertEqual(plan.headline, "Rain now. \(TripScore.mode(best)) recommended.")
        XCTAssertEqual(plan.banner(for: try XCTUnwrap(plan.options.first { $0.id == "skate" })), "Rain now. \(TripScore.mode(best)) recommended.")
        for option in plan.options where option.id != plan.best {
            // Apple's row says how it compares in the pair beside Coast's transit (S21), not in a note.
            if option.kind == .apple { XCTAssertNotNil(plan.pair, option.id); continue }
            XCTAssertFalse(plan.notes[option.id, default: option.routeNote ?? ""].isEmpty, option.id)
        }
        assertEachCardSaysItOnce(plan)
    }

    /// Skating saves time, but on busy roads without lanes.
    func testBusyRoadsCanCostTheFastestOption() throws {
        let now = try date(16, 12)
        let board = skate("skate", miles: 4, safety: RoadSafety(busyNoLane: 1)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        // Three minutes slower by train, with no traffic beside the rider.
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: board.minutes)], extraFares: 0))
        let plan = plan([board, subway], at: now)
        XCTAssertEqual(plan.best, "L")
        XCTAssertEqual(plan.fastest, "skate")
        XCTAssertEqual(plan.notes["skate"], "Mostly busy roads without bike lanes.")
        XCTAssertEqual(plan.headline, "Calmer streets for 3 more min.")
        XCTAssertEqual(board.safety?.value, 15)
    }

    func testAMinuteFasterIsNotTaggedFastest() throws {
        let now = try date(16, 12)
        let board = skate("skate", miles: 4, safety: RoadSafety(busyNoLane: 1)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", wait: 1, minutes: board.minutes)], extraFares: 0))
        let plan = plan([board, subway], at: now)
        XCTAssertEqual(plan.best, "L")
        XCTAssertNil(plan.fastest)
        XCTAssertEqual(plan.notes["skate"], "1 min faster, but mostly busy roads without bike lanes.")
    }

    func testTheFastestWayIsShownEvenWhenItRanksLast() throws {
        let now = try date(16, 12)
        // Four direct trains, and a quicker way with two changes that ranks below them.
        var options = (0..<4).map { n in
            TripOption(id: "direct\(n)", kind: .transit, draft: Itinerary(steps: [ride("\(n + 1)", "A\(n)", "B\(n)", minutes: 20 + Double(n))], extraFares: 0))
        }
        options.append(TripOption(id: "changes", kind: .transit, draft: Itinerary(steps: [
            ride("A", "A0", "X1", minutes: 3.7), ride("C", "X1", "X2", minutes: 3.7), ride("E", "X2", "B0", minutes: 3.7)
        ], extraFares: 0)))
        let plan = plan(options, at: now)
        XCTAssertEqual(plan.best, "direct0")
        XCTAssertEqual(plan.fastest, "changes")
        XCTAssertTrue(plan.options.contains { $0.id == "changes" })
        XCTAssertEqual(plan.notes["changes"], "2 changes.")
    }

    /// Only a way with no skating at all keeps the rider out of the rain.
    func testRainReasonSaysHowMuchSkatingIsLeft() throws {
        let now = try date(16, 12)
        let rain = TripContext(weather: RideWeather(road: .rain(now), later: nil, celsius: 10, windMPH: 0, windFrom: 0))
        let board = skate("skate", miles: 3).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        let mixed = TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: bedford, to: bedford, toward: "Bedford Av", miles: 0.5, minutes: 0)), ride("L", "L08", "L03", minutes: 9)
        ], extraFares: 0)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: 9)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        XCTAssertEqual(TripScore.reason(mixed, among: [mixed, board], rain), "Less skating in the rain.")
        XCTAssertEqual(TripScore.reason(subway, among: [subway, board], rain), "Keeps you out of the rain.")
    }

    // MARK: Apple's transit card

    /// The Apple Maps row is always there beside Coast's best transit way, even when Coast's is quicker, and never
    /// Recommended or Fastest, since Coast can't guide it.
    func testAppleTransitIsAlwaysBesideCoastsBestTransitAndNeverRecommended() throws {
        let now = try date(16, 12)
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: 20)], extraFares: 0))
        let slower = TripOption(id: "G", kind: .transit, draft: Itinerary(steps: [ride("G", "G29", "G22", minutes: 30)], extraFares: 0))
        for minutes in [26.0, 5] {
            let plan = plan([slower, subway, TripOption(id: "apple", kind: .apple, fixedMinutes: minutes)], at: now)
            XCTAssertEqual(plan.best, "L", "\(minutes) min")
            XCTAssertNotEqual(plan.fastest, "apple")
            let ids = plan.options.map(\.id)
            XCTAssertEqual(ids.firstIndex(of: "apple"), ids.firstIndex(of: "L").map { $0 + 1 }, "\(ids)")
        }
    }

    func testAnUnknownAppleTimeIsNotComparedAsZeroMinutes() throws {
        let now = try date(16, 12)
        let board = skate("skate", miles: 2).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: 30)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        XCTAssertEqual(TripScore.reason(board, among: [board, TripOption(id: "apple", kind: .apple), subway], TripContext()),
                       "\(Int(subway.minutes - board.minutes)) min faster than transit.")
    }

    func testAppleAloneIsShownButNotRecommended() throws {
        let plan = plan([TripOption(id: "apple", kind: .apple, fixedMinutes: 40)], at: try date(16, 12))
        XCTAssertNil(plan.best)
        XCTAssertEqual(plan.options.map(\.id), ["apple"])
        XCTAssertEqual(plan.reason, "Transit directions are in Apple Maps.")
    }

    /// When MapKit gives no transit time, the row stays, without minutes, a note or a place in the comparisons.
    func testAppleTransitStaysWhenItsTimeIsUnknown() async throws {
        let unknown = try await plan(from: bedford, to: bryantPark, routes: CountedRoutes(transit: nil))
        let apple = try XCTUnwrap(unknown.options.first { $0.kind == .apple })
        XCTAssertFalse(apple.timeKnown)
        XCTAssertNotEqual(unknown.best, "apple")
        XCTAssertNil(unknown.notes["apple"], "No minutes, so no “N min faster”")
        // MapKit's time now comes after the plan, from `PlanModel` (S21): the plan itself never waits for it.
        let now = try date(16, 12)
        let check = AppleTransitCheck(routes: CountedRoutes(), maps: MapsPause(), limit: AppleTransitLimit())
        let answer = await check.arrival(from: bedford, to: bryantPark, leaving: now, now: now)
        XCTAssertEqual(answer, .arrives(now + 30 * 60))
        var known = unknown
        known.apple = .known(minutes: 30)
        known.update(rider(95), mode: nil, live: known.live, at: known.updated)
        XCTAssertEqual(known.options.first { $0.kind == .apple }?.minutes, 30)
    }

    /// Apple's card is offered apart from Coast's own ways: with no MapKit time and no timetable way, on a short
    /// trip, and when Coast has no way at all. With no time it never enters the ranking (delta audit R1).
    func testAppleMapsIsOfferedWithoutATimeOrATimetableWay() async throws {
        let bare = PlanData(streets: nil, terrain: nil, transit: nil, subwayExpired: false, busExpired: false)
        let mccarren = Spot(lat: 40.7190, lon: -73.9560)
        for to in [bryantPark, mccarren] {
            let plan = try await plan(from: bedford, to: to, routes: CountedRoutes(transit: nil), data: bare)
            let apple = try XCTUnwrap(plan.options.first { $0.kind == .apple }, "Offered for \(to)")
            XCTAssertFalse(apple.timeKnown)
            XCTAssertNil(PlanMaps.arrival(apple, from: plan.updated), "No time, no arrival")
            XCTAssertNotEqual(plan.best, "apple")
            XCTAssertNotEqual(plan.fastest, "apple")
            // S21: the only note on Apple's row says Coast has no transit way here. It is never a ranking.
            XCTAssertTrue(plan.notes["apple"] == nil || plan.notes["apple"] == TransitPair.noCoastTransit)
        }
        let nothing = try await plan(from: bedford, to: bryantPark, routes: CountedRoutes(cycling: [], transit: nil), data: bare)
        XCTAssertEqual(nothing.options.map(\.kind), [.apple], "Coast has no way, so Apple Maps is the way")
        XCTAssertNil(nothing.best)
    }

    /// Apple's arrival is the leave time MapKit was asked from plus its minutes. Re-timing the plan later doesn't slide
    /// it, and once the plan is due to ask again it claims none. S21 asks after the plan, from
    /// `PlanModel`, which records the leave time with the answer.
    func testApplesArrivalStaysWithItsQuery() async throws {
        let asked = try date(16, 12)
        var plan = try await plan(from: bedford, to: bryantPark, at: asked)
        plan.apple = .known(minutes: 30)
        plan.appleAsked = asked
        plan.update(rider(95), mode: nil, live: LiveTransit(), at: asked)
        let expected = "Arrive \(asked.addingTimeInterval(30 * 60).formatted(date: .omitted, time: .shortened))"
        func apple() throws -> TripOption { try XCTUnwrap(plan.options.first { $0.kind == .apple }) }
        XCTAssertEqual(PlanMaps.arrival(try apple(), from: plan.updated), expected)
        plan.update(rider(95), mode: nil, live: LiveTransit(), at: asked + 5 * 60)
        XCTAssertEqual(PlanMaps.arrival(try apple(), from: plan.updated), expected, "Five minutes on, the same arrival")
        plan.update(rider(95), mode: nil, live: LiveTransit(), at: asked + 11 * 60)
        XCTAssertNil(PlanMaps.arrival(try apple(), from: plan.updated), "Past its life, no arrival is claimed")
        let minutes = try apple().minutes
        XCTAssertEqual(minutes, 30, "The minutes stay")
    }

    // MARK: Disruptions (S8)

    private var lRide: TransitRide {
        TransitRide(route: "L", toward: "8 Av", from: stop("L08", bedford), to: stop("L03", unionSquare), path: [bedford, unionSquare],
                    scheduledWait: 4, scheduled: 9, wait: 4, minutes: 9)
    }
    private func alerts(_ list: [ServiceAlert]) -> LiveTransit {
        var live = LiveTransit()
        live.alerts = list
        return live
    }

    func testAnAlertCountsWhereTheRideBoardsOrLeaves() {
        func impact(_ kind: String, _ stops: [String]?, routes: [String] = ["L"]) -> ServiceImpact? {
            alerts([ServiceAlert(routes: routes, header: "x", kind: kind, stops: stops)]).impact(for: lRide)
        }
        XCTAssertEqual(impact("Suspended", ["L08"])?.label, "L suspended")
        XCTAssertEqual(impact("Planned - Part Suspended", ["L03", "L02"])?.label, "L suspended")
        XCTAssertEqual(impact("Suspended", ["L29"])?.label, "L service change", "Elsewhere on the line: a warning, not a block")
        XCTAssertEqual(impact("Suspended", nil)?.label, "L service change", "An older relay can't say where")
        XCTAssertEqual(impact("Delays", nil)?.label, "L delays")
        XCTAssertEqual(impact("Severe Delays", ["L08"])?.label, "L delays")
        XCTAssertNil(impact("Delays", ["L29"]), "Delays at another station")
        XCTAssertEqual(impact("Reduced Service", nil)?.label, "Fewer L trains")
        XCTAssertEqual(impact("Planned - Reroute", ["L08"])?.label, "L service change")
        XCTAssertNil(impact("Planned - Reroute", nil))
        XCTAssertNil(impact("Station Notice", ["L08"]))
        XCTAssertNil(impact("Suspended", ["L08"], routes: ["G"]))
        // The worst of several.
        XCTAssertEqual(alerts([ServiceAlert(routes: ["L"], header: "a", kind: "Delays", stops: nil),
                               ServiceAlert(routes: ["L"], header: "b", kind: "Suspended", stops: ["L08"])]).impact(for: lRide)?.kind, .suspended)
    }

    /// Shuttles share the name S, so an alert on one mustn't reach another. Express runs share their line's alerts.
    func testShuttleAlertsStayOnTheirOwnShuttle() {
        func ride(_ route: String) -> TransitRide {
            TransitRide(route: route, toward: "", from: stop("901", bedford), to: stop("902", unionSquare), path: [bedford, unionSquare],
                        scheduledWait: 3, scheduled: 4, wait: 3, minutes: 4)
        }
        let franklin = alerts([ServiceAlert(routes: ["FS"], header: "No Franklin shuttle", kind: "Suspended", stops: ["901"])])
        XCTAssertNil(franklin.impact(for: ride("GS")))
        XCTAssertEqual(franklin.impact(for: ride("FS"))?.kind, .suspended)
        let six = alerts([ServiceAlert(routes: ["6"], header: "6 delays", kind: "Delays", stops: nil)])
        XCTAssertEqual(six.impact(for: ride("6X"))?.label, "6 delays")
        let shuttle = TripOption(id: "S", kind: .transit, draft: Itinerary(steps: [.ride(ride("GS"))], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: franklin, at: .now)
        XCTAssertNil(shuttle.alert, "The Franklin shuttle's header isn't shown on the 42 St shuttle")
    }

    func testARuledOutWayIsNeverTaggedFastest() throws {
        let now = try date(16, 12)
        let icy = (-6...6).map { WeatherHour(date: now + Double($0) * 3600 - 60, millimeters: 1, celsius: -3) }
        let mixed = TripOption(id: "skate/L", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: bedford, to: bedford, toward: "Bedford Av", miles: 0.5, minutes: 0)), ride("L", "L08", "L03", minutes: 6)
        ], extraFares: 0))
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [ride("L", "L08", "L03", minutes: 25)], extraFares: 0))
        let plan = plan([mixed, subway], hours: icy, at: now)
        XCTAssertEqual(plan.best, "L")
        XCTAssertTrue(plan.isBlocked(mixed))
        XCTAssertNil(plan.fastest, "Skating on ice isn't offered as the fastest way")
    }

    func testAnAlertElsewhereStillShowsItsHeader() {
        let live = alerts([ServiceAlert(routes: ["L"], header: "No L at Canarsie", kind: "Delays", stops: ["L29"])])
        let option = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(lRide)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: live, at: .now)
        XCTAssertTrue(option.impacts.isEmpty)
        XCTAssertEqual(option.alert?.header, "No L at Canarsie")
        XCTAssertEqual(TripScore.cost(option, .init()), option.minutes + 2, "No cost beyond the usual")
    }

    func testASuspendedTransferLineMovesTheRanking() throws {
        let now = try date(16, 12)
        let change = TripOption(id: "L/6", kind: .transit, draft: Itinerary(steps: [
            .ride(lRide), ride("6", "635", "631", minutes: 5)
        ], extraFares: 0))
        let slower = TripOption(id: "G", kind: .transit, draft: Itinerary(steps: [ride("G", "G29", "G22", minutes: 25)], extraFares: 0))
        XCTAssertEqual(plan([change, slower], at: now).best, "L/6")

        let suspended = plan([change, slower], live: alerts([ServiceAlert(routes: ["6"], header: "x", kind: "Suspended", stops: ["635"])]), at: now)
        XCTAssertEqual(suspended.best, "G")
        let shown = try XCTUnwrap(suspended.options.first { $0.id == "L/6" })
        XCTAssertEqual(shown.impact?.label, "6 suspended")
        XCTAssertEqual(suspended.notes["L/6"], "6 suspended.")
        XCTAssertEqual(suspended.headline, "6 suspended. Subway recommended.")
    }

    func testALiveTrainOutweighsASuspension() throws {
        let now = try date(16, 12)
        var live = alerts([ServiceAlert(routes: ["L"], header: "x", kind: "Suspended", stops: ["L08"])])
        live.set(SubwayFeed(updated: now, trains: [LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: now + 300, departs: now + 300),
                                                                                .init(stop: "L03", arrives: now + 840, departs: now + 840)])]),
                 for: "gtfs-l")
        let option = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(lRide)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: live, at: now)
        XCTAssertTrue(option.isLive)
        XCTAssertEqual(option.impact, ServiceImpact(line: "L", kind: .suspended, live: true))
        XCTAssertEqual(TripScore.cost(option, .init()), option.minutes + 2 + 3)
    }

    /// Release 20 M3: a one-direction suspension or delay, as the relay now marks it, leaves the other direction alone.
    func testAOneDirectionSuspensionLeavesTheOtherDirection() async throws {
        let now = try date(16, 12)
        func field(_ number: Int, _ body: [UInt8]) -> [UInt8] { [UInt8(number << 3 | 2), UInt8(body.count)] + body }
        func number(_ number: Int, _ value: Int) -> [UInt8] {
            var value = value, bytes = [UInt8(number << 3)]
            while value > 127 { bytes.append(UInt8(value & 127 | 128)); value >>= 7 }
            return bytes + [UInt8(value)]
        }
        let time = Int(now.timeIntervalSince1970)
        func call(_ stop: String, _ at: Int) -> [UInt8] { field(2, field(2, number(2, time + at)) + field(3, number(2, time + at)) + field(4, Array(stop.utf8))) }
        func train(_ id: String, _ calls: [UInt8]) -> [UInt8] { field(2, field(1, Array(id.utf8)) + field(3, field(1, field(5, Array("L".utf8))) + calls)) }
        // Toward 8 Av the L calls at the N platforms; toward Canarsie at the S ones.
        let trains = field(1, number(3, time)) + train("1", call("L08N", 300) + call("L03N", 840)) + train("2", call("L03S", 200) + call("L08S", 700))
        let southbound = TransitRide(route: "L", toward: "Canarsie", from: stop("L03", unionSquare), to: stop("L08", bedford),
                                     path: [unionSquare, bedford], scheduledWait: 4, scheduled: 9, wait: 4, minutes: 9)
        func live(_ alerts: String, feed: Bool = true) async -> LiveTransit {
            RelayAnswers.reset(["/v1/alerts": (200, Data(alerts.utf8))].merging(feed ? ["/v1/subway/gtfs-l": (200, Data(trains))] : [:]) { a, _ in a })
            return await RelayAnswers.relay().update(LiveTransit(), for: [lRide, southbound], at: now)
        }
        func impact(_ ride: TransitRide, _ live: LiveTransit) -> ServiceImpact? {
            plan([TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(ride)], extraFares: 0))], live: live, at: now)
                .options.first?.impact
        }
        let southOnly = #"[{"routes":["L"],"header":"No Canarsie-bound L","kind":"Planned - Part Suspended","stops":["L03","L08"],"ways":{"L03":"S","L08":"S"}}]"#
        let suspended = await live(southOnly)
        XCTAssertEqual(impact(southbound, suspended)?.label, "L suspended")
        XCTAssertNil(impact(lRide, suspended), "Trains toward 8 Av still run")
        // Without a current feed Coast can't tell which way the ride goes, so it warns rather than blocks.
        let unknown = await live(southOnly, feed: false)
        XCTAssertEqual(impact(lRide, unknown)?.label, "L service change")
        // One station one way, the other both ways: the ride boards where its own direction is affected.
        let mixed = #"[{"routes":["L"],"header":"x","kind":"Suspended","stops":["L08","L03"],"ways":{"L03":"S"}}]"#
        let both = await live(mixed)
        XCTAssertEqual(impact(lRide, both)?.label, "L suspended")
        let delays = #"[{"routes":["L"],"header":"Canarsie-bound L delays","kind":"Delays","stops":["L03","L08"],"ways":{"L03":"S","L08":"S"}}]"#
        let late = await live(delays)
        XCTAssertNil(impact(lRide, late))
        XCTAssertEqual(impact(southbound, late)?.label, "L delays")
        // An older relay says no direction, so both ways count as before.
        let old = #"[{"routes":["L"],"header":"No L","kind":"Suspended","stops":["L08"]}]"#
        let older = await live(old)
        XCTAssertEqual(impact(lRide, older)?.label, "L suspended")
    }

    // MARK: Release 20: real deadlines

    /// MapKit's async calls ignore cancellation, so the deadline has to stop waiting, not wait for a task group.
    func testARouteDeadlineStopsWaitingForAStubbornAnswer() async throws {
        let clock = ContinuousClock(), started = clock.now
        do {
            _ = try await AppleRoutes.limited(seconds: 0.2) {
                await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 2) { done.resume() } }
                return 1
            }
            XCTFail("A stubborn answer past the deadline")
        } catch {
            XCTAssertEqual(error as? PlanFailure, .timeout)
        }
        XCTAssertLessThan(clock.now - started, .seconds(1))
    }

    /// A relay that answers slowly can't hold the plan's street routing: past its deadline the plan goes on with
    /// schedule times, and the 30-second live refresh brings train times later.
    func testASlowRelayDoesNotHoldThePlan() async throws {
        struct SlowRelay: LiveSource {
            func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
                await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 9) { done.resume() } }
                return live
            }
        }
        let data = try await bundled(), clock = ContinuousClock(), started = clock.now
        let plan = try await plan(from: bedford, to: bryantPark, data: data, live: SlowRelay())
        XCTAssertLessThan(clock.now - started, .seconds(7))
        XCTAssertTrue(plan.options.contains { $0.kind == .transit })
        XCTAssertFalse(plan.options.contains(where: \.isLive), "Schedule times")
    }

    // MARK: Release 20 M5: Apple Maps budget and pause

    /// Apple routes for one plan: the skate, then street routes for at most eight legs, leading options first.
    func testAPlanAsksAppleForAtMostEightLegRoutes() async throws {
        let counted = CountedRoutes()
        var planner = TripPlanner(routes: counted, forecast: Forecast(change: { _ in }), live: NoLiveTimes())
        planner.maps = MapsPause()
        // Union Square to Bushwick: five ways with walks and skates at both ends, twelve leg routes without the budget.
        let bushwick = Spot(lat: 40.6944, lon: -73.9213)
        let plan = try await planner.plan(from: unionSquare, to: bushwick, rider: rider(95), data: try await bundled(), at: try date(16, 12))
        XCTAssertEqual(TripPlanner.legRoutes, 8)
        XCTAssertLessThanOrEqual(counted.requests.count, 1 + 8, "The skate and eight legs")
        XCTAssertGreaterThan(counted.requests.count, 1)
        XCTAssertFalse(plan.mapsBusy)
    }

    /// After Apple throttles, the next plans ask it nothing while the app's Maps pause lasts, still show what Coast can,
    /// and say why. The pause is a minute, doubling while Apple keeps throttling.
    func testAfterAppleThrottlesPlansAskNothingWhileThePauseLasts() async throws {
        final class Busy: RouteSource, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var asked: Int { lock.withLock { count } }
            func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
                lock.withLock { count += 1 }
                throw MKError(.loadingThrottled)
            }
            func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date {
                lock.withLock { count += 1 }
                throw MKError(.loadingThrottled)
            }
        }
        let busy = Busy(), now = try date(16, 12), data = try await bundled()
        var planner = TripPlanner(routes: busy, forecast: Forecast(change: { _ in }), live: NoLiveTimes())
        planner.maps = MapsPause()
        let first = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: data, at: now)
        let asked = busy.asked
        XCTAssertGreaterThan(asked, 0)
        XCTAssertTrue(first.mapsBusy)
        XCTAssertTrue(first.options.contains { $0.kind == .transit }, "Transit from Coast's own schedules still shows")
        XCTAssertFalse(first.options.contains { $0.kind == .skate })

        let soon = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: data, at: now + 30)
        XCTAssertEqual(busy.asked, asked, "Nothing asked for a minute")
        XCTAssertTrue(soon.mapsBusy)
        // With no timetable and no skate route, Apple's row still shows, without minutes, and says Maps is busy
        // (S21: a transit-length trip keeps Apple's row instead of an error).
        let bare = PlanData(streets: nil, terrain: nil, transit: nil, subwayExpired: false, busExpired: false)
        let apple = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: bare, at: now + 59)
        XCTAssertEqual(apple.options.map(\.kind), [.apple], "Nothing asked of Apple, and its card still opens Maps")
        XCTAssertFalse(apple.options[0].timeKnown)
        XCTAssertTrue(apple.mapsBusy)
        let skipped = await planner.appleCheck.arrival(from: bedford, to: bryantPark, leaving: now + 59, now: now + 59)
        XCTAssertEqual(skipped, .skipped, "Apple's time isn't asked during the pause either")
        XCTAssertEqual(busy.asked, asked)
        _ = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: data, at: now + 60)
        let again = busy.asked
        XCTAssertGreaterThan(again, asked, "Asks again after the pause")
        // Throttled again: two minutes this time.
        _ = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: data, at: now + 60 + 119)
        XCTAssertEqual(busy.asked, again, "Still throttled, so the pause doubles")
        _ = try await planner.plan(from: bedford, to: bryantPark, rider: rider(95), data: data, at: now + 60 + 120)
        XCTAssertGreaterThan(busy.asked, again)
    }

    // MARK: Release 20 L4: the schedule check offline

    /// Offline, the timetable check asks the server once and then waits out the backoff, not at every foreground.
    /// (S21 lane B: ported from the relay schedule files to the timetable server.)
    func testAnOfflineScheduleCheckBacksOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        RelayAnswers.reset(timeouts: ["/timetable/v1/timetable/manifest.json"])
        let store = TimetableStore(environment: .init(
            directory: directory,
            bundled: { [:] },
            session: { configuration in
                configuration.protocolClasses = [RelayAnswers.self]
                return URLSession(configuration: configuration)
            },
            write: { data, url in try data.write(to: url) }))
        let server = try XCTUnwrap(URL(string: "https://timetable.example/timetable")), now = Date.now
        let saved = await store.refreshIfDue(base: server, at: now)
        XCTAssertFalse(saved)
        XCTAssertEqual(RelayAnswers.asked.count, 1)
        _ = await store.refreshIfDue(base: server, at: now + 600)
        XCTAssertEqual(RelayAnswers.asked.count, 1, "Not again at the next foreground")
        _ = await store.refreshIfDue(base: server, at: now + TimetableStore.retry + 100)
        XCTAssertEqual(RelayAnswers.asked.count, 2, "Again after the backoff")
    }

    /// The warning reads the timetable end dates once, and again only after a newer timetable is activated.
    @MainActor
    func testTheScheduleCheckReadsTheFilesOnlyWhenTheyChange() async {
        final class Reads: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.withLock { value } }
            func add() { lock.withLock { value += 1 } }
        }
        let reads = Reads()
        let status = ScheduleStatus { reads.add(); return [.subway: ServiceDay(value: 20991231), .bus: ServiceDay(value: 20991231)] }
        await status.check(now: .now)
        await status.check(now: .now)
        XCTAssertEqual(reads.count, 1)
        XCTAssertNil(status.warning)
        TimetableStore.noteActivation()
        await status.check(now: .now)
        XCTAssertEqual(reads.count, 2)
    }

    func testAlertsFromAnOlderRelayStillDecode() throws {
        let old = Data(#"[{"routes":["L"],"header":"Delays","kind":"Delays"}]"#.utf8)
        let alert = try XCTUnwrap(try JSONDecoder().decode([ServiceAlert].self, from: old).first)
        XCTAssertNil(alert.stops)
        let new = Data(#"[{"routes":["L"],"header":"No L","kind":"Suspended","stops":["L08"],"planned":true}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([ServiceAlert].self, from: new).first?.stops, ["L08"])
    }

    func testRelayAlertsReachTheRanking() async throws {
        let body = Data(#"[{"routes":["L"],"header":"No L trains","kind":"Suspended","stops":["L08"],"planned":false}]"#.utf8)
        RelayAnswers.reset(["/v1/alerts": (200, body)])
        let live = await RelayAnswers.relay().update(LiveTransit(), for: [lRide], at: .now)
        XCTAssertEqual(live.alerts.first?.stops, ["L08"])
        XCTAssertEqual(live.impact(for: lRide)?.label, "L suspended")
    }

    func testRelayFailuresFallBackToScheduleTimes() async throws {
        let now = try date(16, 12)
        let bus = TransitRide(route: "B62", toward: "", from: TransitStop(index: 0, id: "301", name: "Bus stop", spot: bedford, accessible: true, bus: true),
                              to: TransitStop(index: 0, id: "302", name: "Bus stop", spot: unionSquare, accessible: true, bus: true),
                              path: [bedford, unionSquare], scheduledWait: 6, scheduled: 12, wait: 6, minutes: 12)
        RelayAnswers.reset(["/v1/subway/gtfs-l": (429, Data()), "/v1/bus/301": (503, Data())], timeouts: ["/v1/alerts"])
        let live = await RelayAnswers.relay().update(LiveTransit(), for: [lRide, bus], at: now)
        XCTAssertEqual(Set(RelayAnswers.asked), ["/v1/subway/gtfs-l", "/v1/bus/301", "/v1/alerts"])
        XCTAssertTrue(live.feeds.isEmpty)
        XCTAssertTrue(live.buses.isEmpty)
        XCTAssertTrue(live.alerts.isEmpty)
        let option = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(lRide), .ride(bus)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: live, at: now)
        XCTAssertTrue(option.running)
        XCTAssertFalse(option.isLive)
        XCTAssertEqual(option.minutes, 4 + 9 + 6 + 12, "Schedule times")

        // A feed six minutes old is treated the same way.
        var stale = LiveTransit()
        stale.set(SubwayFeed(updated: now - 360, trains: []), for: "gtfs-l")
        let old = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(lRide)], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: stale, at: now)
        XCTAssertTrue(old.running, "An empty stale feed doesn't mean the line stopped")
        XCTAssertEqual(old.minutes, 13)
    }

    func testASkateOnlyPlanAsksTheRelayForNothing() async throws {
        RelayAnswers.reset()
        let plan = try await plan(from: start, to: end, routes: CountedRoutes(cycling: [PlannedRoute(path: busyAvenue, miles: 2, notices: [])]),
                                  data: try await choiceData(), live: RelayAnswers.relay())
        XCTAssertFalse(plan.options.isEmpty)
        XCTAssertTrue(plan.options.allSatisfy(\.rides.isEmpty))
        XCTAssertEqual(RelayAnswers.asked, [])
    }

    // MARK: Mode choice (S9)

    func testLowBatteryExplainsWhySkatingIsNotRecommended() async throws {
        let plan = try await plan(22, from: bedford, to: bryantPark)
        let skate = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertNotEqual(plan.best, "skate")
        XCTAssertTrue(plan.isBlocked(skate))
        XCTAssertEqual(plan.notes["skate"], "Not enough battery for this.")
        XCTAssertNotEqual(plan.fastest, "skate", "A skate the battery can't make isn't offered as fastest")
    }

    func testNoTrainsRunningLeavesTheOtherWays() async throws {
        // 3 AM, and the live feed shows no L train at all.
        let now = try date(16, 3)
        var live = LiveTransit()
        live.set(SubwayFeed(updated: now, trains: []), for: "gtfs-l")
        let subway = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [.ride(lRide)], extraFares: 0))
        let board = skate("skate", miles: 2.5, safety: RoadSafety(busyNoLane: 0.5))
        let plan = plan([board, subway], live: live, at: now)
        XCTAssertEqual(plan.best, "skate")
        XCTAssertTrue(plan.context.dark)
        XCTAssertFalse(plan.options.contains { $0.id == "L" }, "A line the feed shows stopped isn't offered")
        XCTAssertNotNil(plan.verdicts["skate"]?.penalties[.dark])
    }

    // MARK: Weather (S10)

    func testWeatherServiceDownMakesNoClaim() async throws {
        let plan = try await plan(from: bedford, to: bryantPark, weather: nil)
        XCTAssertNil(plan.context.weather)
        XCTAssertTrue(plan.options.allSatisfy { plan.banner(for: $0) == nil })
        XCTAssertFalse(plan.reason.localizedCaseInsensitiveContains("dry"))
        XCTAssertFalse(plan.notes.values.contains { $0.localizedCaseInsensitiveContains("rain") })
    }

    /// A short skate and a long bus ride set off together before sunset. Only the bus ride ends in the dark.
    private var longBus: TripOption {
        let bus = TransitRide(route: "B62", toward: "", from: TransitStop(index: 0, id: "301", name: "Stop", spot: bedford, accessible: true, bus: true),
                              to: TransitStop(index: 0, id: "302", name: "Stop", spot: unionSquare, accessible: true, bus: true),
                              path: [bedford, unionSquare], scheduledWait: 5, scheduled: 70, wait: 5, minutes: 70)
        return TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [.ride(bus)], extraFares: 0))
    }

    func testSunsetDuringALongTripIsDarkForThatTripOnly() throws {
        let sunset = try XCTUnwrap(Daylight.sun(on: date(16, 12), at: bedford)).set
        let plan = plan([skate("skate", miles: 2), longBus], at: sunset - 1200)
        let board = try XCTUnwrap(plan.options.first { $0.id == "skate" }), bus = try XCTUnwrap(plan.options.first { $0.id == "bus" })
        XCTAssertLessThan(board.minutes, 20)
        XCTAssertFalse(plan.context(for: board).dark)
        XCTAssertTrue(plan.context(for: bus).dark)
        XCTAssertNil(plan.verdicts["skate"]?.penalties[.dark], "The skate arrives before sunset")
    }

    func testRainMeetsTheLongWayOnly() throws {
        let now = try date(16, 12)
        // Rain from 1 PM: a 75-minute bus ride meets it, a short skate doesn't.
        let hours = (-6...6).map { offset in
            WeatherHour(date: now + Double(offset) * 3600, chance: offset >= 1 ? 0.9 : 0, millimeters: offset >= 1 ? 2 : 0, celsius: 12)
        }
        let plan = plan([skate("skate", miles: 2), longBus], hours: hours, at: now)
        let board = try XCTUnwrap(plan.options.first { $0.id == "skate" }), bus = try XCTUnwrap(plan.options.first { $0.id == "bus" })
        XCTAssertEqual(plan.context(for: board).weather?.road, .dry)
        XCTAssertEqual(plan.context(for: board).weather?.later, now + 3600)
        XCTAssertEqual(plan.context(for: bus).weather?.road, .rain(now + 3600))
        XCTAssertNil(plan.banner(for: board))
        XCTAssertEqual(plan.banner(for: bus), "Rain \(RideWeather.when(now + 3600, now: now)). Skating recommended.", "The skate arrives before the rain")
        XCTAssertEqual(plan.best, "skate")
    }

    func testRainLaterTodayIsJudgedPerOption() async throws {
        let now = try date(16, 12)
        // Dry now, rain from 1 PM: the skate stays dry, and the rain is noted for later.
        let rain = now + 3600
        let plan = try await plan(from: bedford, to: bryantPark, weather: { hour in
            if hour.date >= rain - 60 { hour.chance = 0.9; hour.millimeters = 2 }
        }, at: now)
        let skate = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertLessThan(skate.minutes, 59)
        XCTAssertEqual(plan.context(for: skate).weather?.road, .dry)
        XCTAssertNotNil(plan.context(for: skate).weather?.later, "Rain later today, for the ride home")
        XCTAssertNil(plan.banner(for: skate))
        XCTAssertEqual(plan.best, "skate")
    }
}
