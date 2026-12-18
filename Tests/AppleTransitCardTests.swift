import XCTest
@testable import Coast

/// Apple's transit row beside Coast's best transit: a one-tap handoff Coast compares with but never ranks, recommends or guides.
@MainActor
final class AppleTransitCardTests: XCTestCase {
    private let bedford = Spot(lat: 40.7177, lon: -73.9571), unionSquare = Spot(lat: 40.7359, lon: -73.9911)
    private let bryantPark = Spot(lat: 40.7536, lon: -73.9832)
    private let noon = Date(timeIntervalSince1970: 1_797_440_400) // 2026-12-16 12:00 New York

    // MARK: Fakes

    private actor Gate {
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func pass() async {
            if open { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func release() {
            open = true
            waiting.forEach { $0.resume() }
            waiting.removeAll()
        }
    }

    /// Straight street routes, and Apple's transit minutes per destination from a script. Nil fails like an unreachable
    /// MapKit. Records the leave time of every transit request.
    private final class ScriptedApple: RouteSource, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [Date] = []
        private var minutes: [Spot: Double?]
        private let gate: Gate?, holding: Spot?
        /// `gate` holds every answer, or only those for `holding`.
        init(_ minutes: [Spot: Double?], gate: Gate? = nil, holding: Spot? = nil) {
            self.minutes = minutes
            self.gate = gate
            self.holding = holding
        }
        var leavings: [Date] { lock.withLock { asked } }
        func answer(_ value: Double?, to spot: Spot) { lock.withLock { minutes[spot] = value } }

        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            [PlannedRoute(path: [from, to], miles: from.miles(to: to) * 1.3, notices: [])]
        }
        func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date {
            let value = lock.withLock { asked.append(leaving); return minutes[to] ?? nil }
            if let gate, holding == nil || holding == to { await gate.pass() }
            guard let value else { throw URLError(.notConnectedToInternet) }
            return leaving.addingTimeInterval(value * 60)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Date
        init(_ time: Date) { self.time = time }
        var now: Date { lock.withLock { time } }
        func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    }

    private struct NoForecast: ForecastSource {
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) { throw URLError(.notConnectedToInternet) }
    }

    private final class FakeOpener: PlanMapsOpening {
        var opened: [PlanMapsRequest] = []
        var succeeds = true
        func open(_ request: PlanMapsRequest) -> Bool {
            opened.append(request)
            return succeeds
        }
    }

    // MARK: Helpers

    private func defaults() throws -> UserDefaults {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return store
    }

    /// A folder of its own for one test, removed after it.
    private func folder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func comparisons() -> TransitComparisons { TransitComparisons(url: folder().appending(path: "Plan/transitComparisons.json")) }

    private func model(_ apple: ScriptedApple, clock: Clock, comparisons store: TransitComparisons? = nil,
                       live: any LiveSource = NoLiveTimes()) throws -> PlanModel {
        var planner = TripPlanner(routes: apple, forecast: NoForecast(), live: live)
        planner.maps = MapsPause()
        planner.appleLimit = AppleTransitLimit()
        planner.now = { clock.now }
        return PlanModel(planner: planner, defaults: try defaults(), comparisons: store ?? comparisons())
    }

    /// What PlanView does: plan when the phase becomes `.planning`.
    private func go(_ model: PlanModel, to spot: Spot, name: String = "Bryant Park") {
        if model.origin == nil { model.start(from: PlanPlace(name: "Bedford Av", spot: bedford)) }
        let before = model.phase
        model.go(to: PlanPlace(name: name, spot: spot))
        if model.phase == .planning, before != .planning { model.replan(model.rider) }
    }

    private func settle(_ what: String = "Timed out", _ done: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(20)
        while !done(), Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), what)
    }

    private func stop(_ id: String, _ spot: Spot) -> TransitStop { TransitStop(index: 0, id: id, name: id, spot: spot, accessible: true, bus: false) }

    /// Coast's transit way of `minutes`, door to door, on a timetable run 3 minutes away. `estimated`: no run, so the
    /// plan's average.
    private func subway(_ minutes: Double, estimated: Bool = false) -> TripOption {
        var ride = TransitRide(route: "L", toward: "8 Av", from: stop("L08", bedford), to: stop("L03", unionSquare), path: [bedford, unionSquare],
                               scheduledWait: 3, scheduled: minutes - 3, wait: 3, minutes: minutes - 3)
        if !estimated {
            ride.scheduledDeparts = noon + 180
            ride.scheduledArrives = noon + minutes * 60
        }
        return TripOption(id: "skate/L", kind: .transit, draft: Itinerary(steps: [.ride(ride)], extraFares: 0))
    }

    /// Apple's time, when given, was asked from `asked`: the plan's own leave time unless a test says otherwise.
    private func plan(_ options: [TripOption], apple: Double?, asked: Date? = nil) -> TripPlan {
        var plan = TripPlan(detailed: options, compared: [], window: TripWindow(hours: [], start: bedford, end: unionSquare, estimate: 600),
                            credit: nil, created: noon, subwayExpired: false, busExpired: false)
        if let apple { (plan.apple, plan.appleAsked) = (.known(minutes: apple), asked ?? noon) }
        plan.update(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: noon)
        return plan
    }

    private func pair(coast: Double, apple: Double?, estimated: Bool = false, asked: Date? = nil) -> TripPlan {
        plan([subway(coast, estimated: estimated), TripOption(id: "apple", kind: .apple)], apple: apple, asked: asked)
    }

    /// Coast's way of `minutes` door to door with a change at Lorimer St: quicker than one ride can be, but ranked
    /// lower for the change.
    private func change(_ minutes: Double) -> TripOption {
        let lorimer = Spot(lat: 40.7140, lon: -73.9503)
        var first = TransitRide(route: "G", toward: "Court Sq", from: stop("G29", bedford), to: stop("G28", lorimer), path: [bedford, lorimer],
                                scheduledWait: 2, scheduled: 4, wait: 2, minutes: 4)
        first.scheduledDeparts = noon + 120
        first.scheduledArrives = noon + 360
        var second = TransitRide(route: "M", toward: "Forest Hills", from: stop("M11", lorimer), to: stop("M18", unionSquare), path: [lorimer, unionSquare],
                                 scheduledWait: 1, scheduled: minutes - 7, wait: 1, minutes: minutes - 7)
        second.scheduledDeparts = noon + 420
        second.scheduledArrives = noon + minutes * 60
        return TripOption(id: "skate/G+M", kind: .transit, draft: Itinerary(steps: [.ride(first), .ride(second)], extraFares: 0))
    }

    // MARK: Never ranked

    func testAppleIsNeverScoredOrRecommended() throws {
        let plan = pair(coast: 30, apple: 10)
        let apple = try XCTUnwrap(plan.options.first { $0.kind == .apple })
        XCTAssertEqual(apple.minutes, 10)
        XCTAssertNil(TripScore.cost(apple, TripContext()), "Apple's way has no score")
        XCTAssertFalse(TripScore.ranked(plan.options, TripContext()).contains { $0.kind == .apple })
        XCTAssertEqual(plan.best, "skate/L")
        XCTAssertNotEqual(plan.fastest, "apple", "Fastest names only ways Coast can guide")
        XCTAssertFalse(plan.reason.contains("Apple"), "The hero compares Coast's own ways")
    }

    func testAppleNeverRecommendedButCanBeFaster() throws {
        let plan = pair(coast: 30, apple: 20)
        XCTAssertEqual(plan.best, "skate/L")
        let pair = try XCTUnwrap(plan.pair)
        let apple = try XCTUnwrap(plan.options.first { $0.kind == .apple })
        XCTAssertEqual(PlanPair.badge(apple, pair), "Faster")
        XCTAssertEqual(PlanPair.badge(try XCTUnwrap(plan.recommended), pair), "10 min slower")
        XCTAssertEqual(plan.options.first?.kind, .apple, "Faster goes on top")
    }

    // MARK: The pair

    func testFasterBadgeFollowsThreeMinuteRule() throws {
        func row(_ plan: TripPlan, _ kind: TripOption.Kind) throws -> String? {
            PlanPair.badge(try XCTUnwrap(plan.options.first { $0.kind == kind }), try XCTUnwrap(plan.pair))
        }
        let three = pair(coast: 30, apple: 27)
        XCTAssertEqual(three.pair?.lead, .apple(3))
        XCTAssertEqual(three.options.map(\.kind), [.apple, .transit], "Apple 3 min earlier goes on top")
        XCTAssertEqual(try row(three, .apple), "Faster")
        XCTAssertEqual(try row(three, .transit), "3 min slower")

        let two = pair(coast: 30, apple: 28)
        XCTAssertEqual(two.pair?.lead, .same)
        XCTAssertEqual(two.options.map(\.kind), [.transit, .apple], "Coast's row stays first")
        XCTAssertEqual(try row(two, .apple), "About the same")
        XCTAssertEqual(try row(two, .transit), "About the same")

        let coast = pair(coast: 30, apple: 34)
        XCTAssertEqual(coast.pair?.lead, .coast(4))
        XCTAssertEqual(coast.options.map(\.kind), [.transit, .apple])
        XCTAssertEqual(try row(coast, .transit), "Faster")
        XCTAssertEqual(try row(coast, .apple), "4 min slower")

        let checking = pair(coast: 30, apple: nil)
        XCTAssertNil(checking.pair?.lead)
        XCTAssertNil(try row(checking, .apple), "No badge until Apple's time is known")

        // Coast's time with no timetable run is an estimate: no verdict either way.
        let estimated = pair(coast: 30, apple: 20, estimated: true)
        XCTAssertTrue(try XCTUnwrap(estimated.options.first { $0.kind == .transit }).estimated)
        XCTAssertNotNil(estimated.pair, "Still side by side")
        XCTAssertNil(estimated.pair?.lead)
        XCTAssertNil(try row(estimated, .apple))

        // The pre-boarding prompt asks with 5 minutes.
        XCTAssertEqual(AppleTransitCheck.faster(coast: 30, apple: 24, by: 5), 6)
        XCTAssertNil(AppleTransitCheck.faster(coast: 30, apple: 26, by: 5))
    }

    /// Faster only from the same leave time: Apple's answer within a minute of Coast's times, and
    /// both times real and positive. Otherwise both rows show their times with no verdict, and Coast's row stays first.
    func testNoVerdictUnlessBothTimesLeaveTogether() throws {
        func row(_ plan: TripPlan, _ kind: TripOption.Kind) throws -> String? {
            PlanPair.badge(try XCTUnwrap(plan.options.first { $0.kind == kind }), try XCTUnwrap(plan.pair))
        }
        XCTAssertEqual(pair(coast: 30, apple: 20, asked: noon - 150).pair?.lead, .apple(13),
                       "150 s apart still compares, by arrival: Coast's 12:30 against Apple's 12:17:30")
        for asked in [noon - 151, noon + 151, noon - 600] {
            let apart = pair(coast: 30, apple: 20, asked: asked)
            XCTAssertNotNil(apart.pair, "Still side by side")
            XCTAssertNil(apart.pair?.lead, "Asked at \(asked.timeIntervalSince(noon)) s")
            XCTAssertEqual(apart.options.map(\.kind), [.transit, .apple], "Coast's row stays first")
            XCTAssertNil(try row(apart, .apple))
            XCTAssertNil(try row(apart, .transit))
        }
        let zero = pair(coast: 30, apple: 0)
        XCTAssertNil(zero.pair?.lead, "An arrival no later than the leave time is no Apple time")
        var unasked = pair(coast: 30, apple: 20)
        unasked.appleAsked = nil
        unasked.update(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: noon)
        XCTAssertNil(unasked.pair?.lead, "No leave time, no comparison")
    }

    /// A verdict holds for 150 s after Apple's ask, so it doesn't drop between asks every
    /// 2 minutes, while Coast keeps the run it was compared on. A 30 s re-time on the same run keeps the verdict and the
    /// rows' order. Another run, a longer gap or a retired answer drops it.
    func testAVerdictHoldsOnTheSameRunAndGoesWhenTheRunChanges() throws {
        let day = ServiceDay(containing: noon)
        func run(_ departs: Double, _ arrives: Double, trip: UInt32) -> RideDeparture {
            RideDeparture(departs: noon + departs * 60, arrives: noon + arrives * 60, source: .scheduled, route: "L", toward: "8 Av",
                          run: RunKey(part: .subway, generation: "test", day: day, trip: trip, match: UInt64(trip)), calls: [], fetched: nil)
        }
        let rider = PlanRider(mode: 2)
        func answered(_ live: LiveTransit) throws -> TripPlan {
            var plan = TripPlan(detailed: [subway(30), TripOption(id: "apple", kind: .apple)], compared: [],
                                window: TripWindow(hours: [], start: bedford, end: unionSquare, estimate: 600),
                                credit: nil, created: noon, subwayExpired: false, busExpired: false)
            plan.update(rider, mode: nil, live: live, at: noon)
            // As checkApple does when Apple answers: the time, when it was asked, and the Coast way and run it meets.
            (plan.apple, plan.appleAsked) = (.known(minutes: 20), noon)
            plan.appleAgainst = TransitPair.Against(try XCTUnwrap(plan.options.first { $0.id == plan.pair?.coast }))
            plan.update(rider, mode: nil, live: live, at: noon)
            return plan
        }
        // Coast's L leaves 12:03 and arrives 12:30; the next leaves 12:13 and arrives 12:40.
        let twoRuns = LiveTransit(schedule: FixedSchedule([run(3, 30, trip: 1), run(13, 40, trip: 2)]))
        var plan = try answered(twoRuns)
        XCTAssertEqual(plan.pair?.lead, .apple(10))
        XCTAssertEqual(plan.options.map(\.kind), [.apple, .transit])
        plan.update(rider, mode: nil, live: twoRuns, at: noon + 30)
        XCTAssertEqual(plan.pair?.lead, .apple(10), "30 s on, the same run: the same verdict")
        XCTAssertEqual(plan.options.map(\.kind), [.apple, .transit], "and the same order")
        plan.update(rider, mode: nil, live: twoRuns, at: noon + 140)
        XCTAssertEqual(plan.options.first { $0.kind == .transit }?.rides.first?.run?.trip, 2, "The 12:03 can't be made now")
        XCTAssertNil(plan.pair?.lead, "Another run: no verdict until Apple answers again")
        XCTAssertEqual(plan.options.map(\.kind), [.transit, .apple])

        // One run, 10 minutes out: the verdict holds to 150 s after the ask, and no longer.
        let oneRun = LiveTransit(schedule: FixedSchedule([run(10, 37, trip: 3)]))
        var later = try answered(oneRun)
        XCTAssertEqual(later.pair?.lead, .apple(17))
        later.update(rider, mode: nil, live: oneRun, at: noon + 149)
        XCTAssertEqual(later.pair?.lead, .apple(17), "Compared by arrival: 12:37 against 12:20")
        later.update(rider, mode: nil, live: oneRun, at: noon + 151)
        XCTAssertNil(later.pair?.lead)
        // A retired answer gives none.
        later.apple = .failed
        later.update(rider, mode: nil, live: oneRun, at: noon)
        XCTAssertNil(later.pair?.lead)
    }

    /// Coast's side of the pair is its quickest transit way, not its top-ranked one: a ride with a change
    /// ranks lower, but it is what Coast can offer against Apple's time.
    func testCoastsSideIsItsQuickestTransitWay() throws {
        let plan = plan([subway(30), change(28), TripOption(id: "apple", kind: .apple)], apple: 26)
        XCTAssertEqual(plan.best, "skate/L", "The single ride is still recommended")
        XCTAssertTrue(plan.options.contains { $0.id == "skate/G+M" })
        let pair = try XCTUnwrap(plan.pair)
        XCTAssertEqual(pair.coast, "skate/G+M")
        XCTAssertEqual(pair.lead, .same, "Apple's 26 against Coast's 28, not against the 30 that ranks first")
        let coastAt = try XCTUnwrap(plan.options.firstIndex { $0.id == pair.coast })
        let appleAt = try XCTUnwrap(plan.options.firstIndex { $0.kind == .apple })
        XCTAssertEqual(appleAt, coastAt + 1, "Apple's row sits beside the way it is compared with")
    }

    /// Apple at noon says 25 min, arriving 12:25. At 12:05 Coast's re-time catches a train that gets
    /// in at 12:27, and Apple fails. The rows keep their own arrivals, and neither is called Faster.
    func testAFailedAppleRetimeLeavesBothArrivalsAndNoVerdict() async throws {
        let store = comparisons()
        let apple = ScriptedApple([bryantPark: 25]), clock = Clock(noon)
        let model = try model(apple, clock: clock, comparisons: store)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        let recorded = store.all().count
        clock.advance(300)
        apple.answer(nil, to: bryantPark)
        await model.refreshTimes()
        try await settle { apple.leavings.count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        let plan = try XCTUnwrap(model.plan), pair = try XCTUnwrap(plan.pair)
        XCTAssertEqual(plan.updated, noon + 300)
        XCTAssertEqual(plan.apple, .known(minutes: 25), "The old answer is still shown")
        XCTAssertNil(pair.lead, "No verdict while the old answer stands")
        let coast = try XCTUnwrap(plan.options.first { $0.id == pair.coast })
        let appleRow = try XCTUnwrap(plan.options.first { $0.kind == .apple })
        XCTAssertNil(PlanPair.badge(coast, pair))
        XCTAssertNil(PlanPair.badge(appleRow, pair))
        func clockTime(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        XCTAssertEqual(PlanPair.arrival(appleRow, from: plan.updated), "Arrive \(clockTime(noon + 25 * 60))", "Apple's from when it was asked")
        XCTAssertEqual(PlanPair.arrival(coast, from: plan.updated), "Arrive \(clockTime(noon + 300 + coast.minutes * 60))")
        XCTAssertEqual(store.all().count, recorded, "Nothing recorded from times that left apart")
    }

    /// One 2-minute allowance per pair of places, shared by Plan's pair and a trip's re-check
    /// before boarding. Go asks Plan, so the trip's check 30 s later waits its turn, and the other way round.
    func testPlanAndATripShareOneAllowanceForTheSamePlaces() async throws {
        let limit = AppleTransitLimit(), maps = MapsPause()
        var tripAsked: [Date] = []
        let trip = TripAppleCheck()
        (trip.limit, trip.maps, trip.here) = (limit, maps, { [bedford] in bedford })
        trip.directions = { _, leaving in tripAsked.append(leaving); return leaving + 20 * 60 }

        let plan = AppleTransitCheck(routes: ScriptedApple([bryantPark: 25, unionSquare: 15]), maps: maps, limit: limit)
        let asked = await plan.arrival(from: bedford, to: bryantPark, leaving: noon, now: noon)
        XCTAssertEqual(asked, .arrives(noon + 25 * 60))
        trip.now = { [noon] in noon + 30 }
        let waiting = await trip.transitArrival(to: bryantPark, leaving: noon + 30)
        XCTAssertNil(waiting)
        XCTAssertEqual(tripAsked, [], "Plan asked for these places 30 s ago: the trip doesn't ask Apple")

        // The trip first, for other places: Plan waits out its turn there, and asks again 2 minutes on.
        trip.now = { [noon] in noon + 60 }
        let tripFirst = await trip.transitArrival(to: unionSquare, leaving: noon + 60)
        XCTAssertEqual(tripFirst, noon + 60 + 20 * 60)
        XCTAssertEqual(tripAsked, [noon + 60])
        let skipped = await plan.arrival(from: bedford, to: unionSquare, leaving: noon + 90, now: noon + 90)
        XCTAssertEqual(skipped, .skipped, "Plan waits out the trip's turn")
        let later = await plan.arrival(from: bedford, to: unionSquare, leaving: noon + 180, now: noon + 180)
        XCTAssertEqual(later, .arrives(noon + 180 + 15 * 60), "2 minutes on, it is Plan's turn again")
    }

    /// A rider standing still before boarding can't make the trip ask Apple again inside the 2 minutes, nor
    /// after Plan asked for the same places.
    func testAStationaryRiderGetsOneAppleRequestPerTwoMinutes() async throws {
        let limit = AppleTransitLimit(), maps = MapsPause()
        var asked: [Date] = []
        var clock = noon
        let trip = TripAppleCheck()
        (trip.limit, trip.maps, trip.now, trip.here) = (limit, maps, { clock }, { [bedford] in bedford })
        trip.directions = { _, leaving in asked.append(leaving); return leaving + 20 * 60 }
        let first = await trip.transitArrival(to: bryantPark, leaving: noon)
        XCTAssertEqual(first, noon + 20 * 60)
        clock = noon + 30
        let again = await trip.transitArrival(to: bryantPark, leaving: noon + 30)
        XCTAssertNil(again)
        XCTAssertEqual(asked, [noon], "Standing still, 30 s on: no second request")
        clock = noon + 120
        _ = await trip.transitArrival(to: bryantPark, leaving: noon + 120)
        XCTAssertEqual(asked, [noon, noon + 120], "2 minutes on, it may ask again")
    }

    func testPairShowsBothArrivalsSideBySide() async throws {
        let apple = ScriptedApple([bryantPark: 25]), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        let plan = try XCTUnwrap(model.plan), pair = try XCTUnwrap(plan.pair)
        XCTAssertEqual(plan.appleAsked, apple.leavings.last, "Apple's arrival is anchored to the leave time it was asked from")
        let coastAt = try XCTUnwrap(plan.options.firstIndex { $0.id == pair.coast })
        let appleAt = try XCTUnwrap(plan.options.firstIndex { $0.kind == .apple })
        XCTAssertEqual(abs(coastAt - appleAt), 1, "The two rows sit together")
        XCTAssertEqual(plan.options[coastAt].kind, .transit)
        XCTAssertEqual(pair.coast, plan.options.first { $0.kind == .transit }?.id, "Coast's best transit way")
        for option in [plan.options[coastAt], plan.options[appleAt]] {
            let arrive = try XCTUnwrap(PlanPair.arrival(option, from: plan.updated), option.id)
            let expected = plan.updated.addingTimeInterval(option.minutes * 60).formatted(date: .omitted, time: .shortened)
            XCTAssertEqual(arrive, "Arrive \(expected)")
            let line = PlanPair.line(option, from: plan.updated)
            XCTAssertTrue(line.contains("\(Int(option.minutes.rounded())) min"), line)
            XCTAssertTrue(line.contains("arrive \(expected)"), line)
        }
        XCTAssertTrue(PlanPair.line(plan.options[appleAt], from: plan.updated).hasPrefix("Apple Maps · 25 min"))
        XCTAssertTrue(PlanPair.line(plan.options[coastAt], from: plan.updated).hasPrefix("Coast · "))
    }

    // MARK: Apple's time

    func testETAUsesDepartureDateAndDoesNotBlockThePlan() async throws {
        let gate = Gate(), apple = ScriptedApple([bryantPark: 50, unionSquare: 20], gate: gate), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.phase == .ready }
        XCTAssertEqual(model.plan?.apple, .checking, "The plan shows while Apple's time is outstanding")
        XCTAssertTrue(model.plan?.options.contains { $0.kind == .apple } == true)
        try await settle { apple.leavings.count == 1 }
        XCTAssertEqual(apple.leavings, [try XCTUnwrap(model.plan?.updated)], "Asked from the plan's leave time")

        // New places before Apple answers: the old answer is dropped.
        go(model, to: unionSquare, name: "Union Square")
        try await settle { model.phase == .ready && model.destination?.name == "Union Square" && apple.leavings.count == 2 }
        await gate.release()
        try await settle { model.plan?.apple == .known(minutes: 20) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.plan?.apple, .known(minutes: 20), "Bryant Park's 50 minutes never reach Union Square's plan")
    }

    func testPlanAsksAppleNothingForTransit() async throws {
        let apple = ScriptedApple([bryantPark: 25])
        var planner = TripPlanner(routes: apple, forecast: NoForecast(), live: NoLiveTimes())
        planner.maps = MapsPause()
        let plan = try await planner.plan(from: bedford, to: bryantPark, rider: PlanRider(mode: 2), data: await PlanData.load(), at: noon)
        XCTAssertTrue(plan.options.contains { $0.kind == .apple })
        XCTAssertEqual(apple.leavings, [], "The plan itself never waits for Apple's transit time")
    }

    func testAppleRefreshesOnRetimeAndLeaveTimeWithinTwoMinuteLimit() async throws {
        let apple = ScriptedApple([bryantPark: 25]), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        XCTAssertEqual(apple.leavings, [noon])

        // A re-time moves the leave time, and asks again once 2 minutes are up.
        clock.advance(130)
        apple.answer(27, to: bryantPark)
        await model.refreshTimes()
        try await settle { model.plan?.apple == .known(minutes: 27) }
        XCTAssertEqual(apple.leavings, [noon, noon + 130])
        XCTAssertEqual(model.plan?.updated, noon + 130)

        // Back in front, later: live times and Apple's time again, from the new leave time.
        clock.advance(130)
        await model.reappeared()
        try await settle { apple.leavings.count == 3 }
        XCTAssertEqual(apple.leavings.last, noon + 260)

        // A third ask inside 2 minutes is skipped, and keeps the time shown.
        clock.advance(30)
        model.checkApple()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(apple.leavings.count, 3)
        XCTAssertEqual(model.plan?.apple.minutes != nil, true)
    }

    /// A re-plan keeps Apple's time only while it is fresh: past `planLife`, with Apple failing or throttled, the row
    /// goes back to no minutes rather than comparing an old answer.
    func testAReplanKeepsApplesTimeOnlyWhileItIsFresh() async throws {
        let apple = ScriptedApple([bryantPark: 25]), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        XCTAssertEqual(model.plan?.appleAsked, noon)

        // Within its life, a re-plan keeps the time and when it was asked, even when the next ask is skipped.
        apple.answer(nil, to: bryantPark)
        clock.advance(60)
        model.replan(model.rider)
        try await settle { model.plan?.created == noon + 60 }
        XCTAssertEqual(model.plan?.apple, .known(minutes: 25))
        XCTAssertEqual(model.plan?.appleAsked, noon)

        // Past it, the next ask fails, and nothing old is shown or compared.
        clock.advance(PlanModel.planLife)
        model.replan(model.rider)
        try await settle { model.plan?.created == noon + 60 + PlanModel.planLife }
        try await settle { model.plan?.apple != .checking }
        XCTAssertEqual(model.plan?.apple, .failed)
        XCTAssertNil(model.plan?.appleAsked)
        XCTAssertNil(model.plan?.pair?.lead)
    }

    /// An answer for places no longer shown is dropped. When nothing else is asking, the row stops "Checking" instead
    /// of waiting for it.
    func testADroppedAnswerNeverLeavesTheRowChecking() async throws {
        let gate = Gate()
        let apple = ScriptedApple([bryantPark: 25, unionSquare: 20], gate: gate, holding: unionSquare), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        go(model, to: unionSquare, name: "Union Sq")
        try await settle { apple.leavings.count == 2 }
        // Back within 2 minutes: Bryant Park's ask is skipped while Union Sq's is still out.
        clock.advance(30)
        go(model, to: bryantPark)
        try await settle { model.plan != nil && model.destination?.name == "Bryant Park" }
        await gate.release()
        try await settle("Not stuck on Checking") { model.plan?.apple != .checking }
        XCTAssertEqual(model.plan?.apple, .failed, "Maps without minutes")
    }

    func testETAFailureNeverClearsThePlan() async throws {
        let apple = ScriptedApple([bryantPark: nil]), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .failed }
        XCTAssertEqual(model.phase, .ready)
        let row = try XCTUnwrap(model.plan?.options.first { $0.kind == .apple })
        XCTAssertFalse(row.timeKnown)
        XCTAssertEqual(PlanMaps.name(row), "Transit in Apple Maps", "Still one tap to Maps")
        XCTAssertNotNil(model.plan?.best, "Coast's own ways stay")

        // A time already shown stays when a later ask fails.
        apple.answer(25, to: bryantPark)
        clock.advance(130)
        await model.refreshTimes()
        try await settle { model.plan?.apple == .known(minutes: 25) }
        apple.answer(nil, to: bryantPark)
        clock.advance(130)
        await model.refreshTimes()
        try await settle { apple.leavings.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.plan?.apple, .known(minutes: 25))
    }

    // MARK: No Coast transit

    func testNoCoastTransitPromotesTheCard() async throws {
        // Outside New York: Coast has no timetable there.
        let skate = TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(TransitMove(from: bedford, to: unionSquare, toward: "",
                                                                                                         miles: 2, minutes: 0))], extraFares: 0))
        let away = plan([skate, TripOption(id: "apple", kind: .apple)], apple: 40)
        XCTAssertEqual(away.options.first?.kind, .apple, "Apple's row leads when Coast has no transit")
        XCTAssertNil(away.pair)
        XCTAssertEqual(away.notes["apple"], TransitPair.noCoastTransit)
        XCTAssertEqual(away.best, "skate")

        // Both timetables out of date: no Coast transit, Apple's row first.
        let expired = PlanData(streets: nil, terrain: nil, transit: nil, subwayExpired: true, busExpired: true)
        var planner = TripPlanner(routes: ScriptedApple([:]), forecast: NoForecast(), live: NoLiveTimes())
        planner.maps = MapsPause()
        let stale = try await planner.plan(from: bedford, to: bryantPark, rider: PlanRider(mode: 2), data: expired, at: noon)
        XCTAssertTrue(stale.subwayExpired && stale.busExpired)
        XCTAssertFalse(stale.options.contains { $0.kind == .transit })
        XCTAssertEqual(stale.options.first?.kind, .apple)
        XCTAssertEqual(stale.notes["apple"], TransitPair.noCoastTransit)
    }

    // MARK: Handoff

    func testCardOpensDoorToDoorTransitWithoutAChooser() {
        let maps = FakeOpener(), handoff = PlanHandoff(opener: maps)
        let here = PlanPlace(name: "My Location", spot: bedford, isHere: true), typed = PlanPlace(name: "Bedford Av", spot: bedford)
        let park = PlanPlace(name: "Bryant Park", spot: bryantPark), apple = TripOption(id: "apple", kind: .apple)
        XCTAssertTrue(PlanMaps.opens(apple, blocked: false), "No trip chooser: the tap goes straight to Maps")
        handoff.open(apple, from: here, to: park)
        handoff.open(apple, from: typed, to: park)
        XCTAssertEqual(maps.opened, [PlanMapsRequest(from: nil, to: park, mode: .transit), PlanMapsRequest(from: typed, to: park, mode: .transit)])
        XCTAssertNil(handoff.problem)
    }

    func testFailedOpenSaysSoAndKeepsThePlan() async throws {
        let apple = ScriptedApple([bryantPark: 25]), clock = Clock(noon)
        let model = try model(apple, clock: clock)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 25) }
        let before = try XCTUnwrap(model.plan)
        let maps = FakeOpener(), handoff = PlanHandoff(opener: maps)
        maps.succeeds = false
        let row = try XCTUnwrap(model.plan?.options.first { $0.kind == .apple })
        handoff.open(row, from: try XCTUnwrap(model.origin), to: try XCTUnwrap(model.destination))
        XCTAssertEqual(handoff.problem, "apple")
        XCTAssertEqual(handoff.failures, 1)
        XCTAssertEqual(model.plan?.created, before.created, "The plan stays as it was")
        XCTAssertEqual(model.plan?.options.map(\.id), before.options.map(\.id))
        XCTAssertEqual(model.phase, .ready)
    }

    // MARK: History

    func testComparisonsStoredAndUsuallyFasterAfterThree() async throws {
        let store = comparisons()
        let apple = ScriptedApple([bryantPark: 5]), clock = Clock(noon)
        let model = try model(apple, clock: clock, comparisons: store)
        go(model, to: bryantPark)
        try await settle { model.plan?.apple == .known(minutes: 5) }
        XCTAssertEqual(store.all().count, 1)
        let first = try XCTUnwrap(store.all().first)
        XCTAssertEqual(first.from, TransitComparison.cell(bedford))
        XCTAssertEqual(first.to, TransitComparison.cell(bryantPark))
        XCTAssertEqual(first.hour, 3 * 24 + 12, "Wednesday noon, New York")
        XCTAssertEqual(first.apple, 5)
        XCTAssertFalse(first.live)
        XCTAssertTrue(first.appleWon)
        XCTAssertFalse(model.appleUsuallyFaster)
        // Only rounded cells, the hour of the week, both times and the live flag: no moment a trip was planned. The plan is told apart by a random id.
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(Set(rows[0].keys), ["from", "to", "hour", "coast", "apple", "live", "plan"])
        XCTAssertNotNil(UUID(uuidString: rows[0]["plan"] as? String ?? ""), "\(rows[0]["plan"] ?? "nil")")
        // On this iPhone only: kept out of iCloud and computer backups.
        let saved = try store.url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(saved.isExcludedFromBackup, true)

        // The same plan answered again keeps one comparison.
        clock.advance(130)
        await model.refreshTimes()
        try await settle { apple.leavings.count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(store.all().count, 1, "One per plan")

        // A second plan: two wins, not yet usually.
        clock.advance(130)
        model.replan(model.rider)
        try await settle { store.all().count == 2 }
        XCTAssertFalse(model.appleUsuallyFaster)
        clock.advance(130)
        model.replan(model.rider)
        try await settle { store.all().count == 3 }
        try await settle { model.appleUsuallyFaster }
        XCTAssertTrue(store.appleUsuallyFaster(from: bedford, to: bryantPark))
        XCTAssertFalse(store.appleUsuallyFaster(from: bedford, to: unionSquare), "Only for this pair of places")

        // Deleting the location history removes them.
        let folder = folder()
        await Garage.deleteLocationHistory(routes: RouteStore(directory: folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs")),
                                           comparisons: store)
        XCTAssertEqual(store.all(), [])
        XCTAssertFalse(store.appleUsuallyFaster(from: bedford, to: bryantPark))
    }

    /// Apple's answer lands after a one-minute re-time, which leaves Coast's way on the same
    /// run, a minute shorter. The badge compares arrivals, so Coast's side is its minutes plus that minute; the history
    /// keeps the same basis, so a stored win matches the badge shown. Apple's time is 3 minutes under Coast's arrival:
    /// only 2 under Coast's raw minutes, which would have been stored as about the same.
    func testTheHistoryKeepsTheBasisTheBadgeShows() async throws {
        /// Coast's way from `time`, and its wait for the train on the platform.
        func coastWay(at time: Date) async throws -> (minutes: Double, wait: Double) {
            let probe = try self.model(ScriptedApple([bryantPark: 1]), clock: Clock(time))
            go(probe, to: bryantPark)
            try await settle { probe.plan?.pair?.lead != nil }
            let way = try XCTUnwrap(probe.plan.flatMap { plan in plan.options.first { $0.id == plan.pair?.coast } })
            return (way.minutes, way.rides.first?.wait ?? 0)
        }
        // The planner reads the timetable the simulator holds: the bundled one, or a newer download the host app
        // fetched. Start where Coast's train is at least 2 min off, so a re-time a minute later still catches it.
        var start = noon, way = try await coastWay(at: noon)
        for _ in 0..<20 where way.wait < 2 {
            start += 60
            way = try await coastWay(at: start)
        }
        XCTAssertGreaterThanOrEqual(way.wait, 2, "A start with time to spare")
        let raw = way.minutes

        let store = comparisons(), gate = Gate()
        let apple = ScriptedApple([bryantPark: raw.rounded() - 3], gate: gate), clock = Clock(start)
        let model = try model(apple, clock: clock, comparisons: store)
        go(model, to: bryantPark)
        try await settle { apple.leavings == [start] }
        clock.advance(60)
        await model.refreshTimes()
        XCTAssertEqual(model.plan?.updated, start + 60)
        await gate.release()
        try await settle { store.all().count == 1 }
        let plan = try XCTUnwrap(model.plan), pair = try XCTUnwrap(plan.pair)
        let coast = try XCTUnwrap(plan.options.first { $0.id == pair.coast })
        XCTAssertEqual(coast.minutes, raw - 1, accuracy: 0.001, "The same run, from a minute later")
        XCTAssertEqual(pair.lead, .apple(3), "By arrival, Apple is 3 minutes faster")
        let saved = try XCTUnwrap(store.all().first)
        XCTAssertEqual(saved.coast, coast.minutes + 1, accuracy: 0.001, "Coast's arrival from Apple's leave time")
        XCTAssertEqual(saved.apple, raw.rounded() - 3)
        XCTAssertTrue(saved.appleWon, "The stored verdict is the badge's")
    }

    /// What Garage's "Delete all routes" runs, with this test's stores.
    private func deleteHistory(_ store: TransitComparisons) async {
        let folder = folder()
        await Garage.deleteLocationHistory(routes: RouteStore(directory: folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs")),
                                                  comparisons: store)
    }

    /// An Apple answer still on its way when the rider deletes their history never writes the deleted places
    /// back, and Plan stops saying Apple is usually faster.
    func testDeletingHistoryDropsAnAnswerStillOnItsWay() async throws {
        let store = comparisons()
        let gate = Gate(), apple = ScriptedApple([bryantPark: 5], gate: gate), clock = Clock(noon)
        let model = try model(apple, clock: clock, comparisons: store)
        go(model, to: bryantPark)
        try await settle { model.phase == .ready && apple.leavings.count == 1 }
        await deleteHistory(store)
        await gate.release()
        // checkApple shows the answer and compares in one step on the main actor: once it shows, the write was tried.
        try await settle { model.plan?.apple == .known(minutes: 5) }
        XCTAssertEqual(TransitComparisons(url: store.url).all(), [], "Reopened, the store holds nothing from before the deletion")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
        XCTAssertFalse(model.appleUsuallyFaster)
        XCTAssertNotNil(model.plan?.pair?.lead, "The plan still compares on screen")

        // An ask after the deletion is new history, and is kept.
        clock.advance(130)
        await model.refreshTimes()
        try await settle { store.all().count == 1 }
    }

    /// The "usually faster" line goes the moment the history it came from is deleted.
    func testDeletingHistoryClearsUsuallyFasterOnScreen() async throws {
        let store = comparisons()
        let wins = (0..<3).map { _ in
            TransitComparison(from: TransitComparison.cell(bedford), to: TransitComparison.cell(bryantPark), hour: 84,
                              coast: 30, apple: 20, live: false, plan: UUID())
        }
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(wins).write(to: store.url)
        let gate = Gate(), apple = ScriptedApple([bryantPark: 5], gate: gate), clock = Clock(noon)
        let model = try model(apple, clock: clock, comparisons: store)
        go(model, to: bryantPark)
        try await settle { model.appleUsuallyFaster }
        await deleteHistory(store)
        XCTAssertFalse(model.appleUsuallyFaster, "Cleared with the history, not at the next answer")
        await gate.release()
        try await settle { model.plan?.apple == .known(minutes: 5) }
        XCTAssertFalse(model.appleUsuallyFaster)
        XCTAssertEqual(store.all(), [])
    }

    /// A deletion that fails is reported, never silent.
    func testAFailedDeletionIsReported() async throws {
        let store = comparisons()
        store.record(TransitComparison(from: TransitComparison.cell(bedford), to: TransitComparison.cell(bryantPark), hour: 84,
                                       coast: 30, apple: 20, live: false, plan: UUID()), since: store.mark)
        let parent = store.url.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent) }
        let folder = folder()
        let deleted = await Garage.deleteLocationHistory(routes: RouteStore(directory: folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs")),
                                                         comparisons: store)
        XCTAssertFalse(deleted, "The comparisons are still there")
        XCTAssertEqual(store.all().count, 1)
        XCTAssertEqual(Garage.notDeleted, "Some trip history couldn’t be deleted. Try again.")
        // Nothing missing is no failure.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent)
        let empty = comparisons()
        let again = await Garage.deleteLocationHistory(routes: RouteStore(directory: folder.appending(path: "Routes"), thumbnails: folder.appending(path: "Thumbs")),
                                                       comparisons: empty)
        XCTAssertTrue(again)
    }

    func testAboutTheSameIsNoWin() throws {
        let store = comparisons()
        for minute in 0..<3 {
            store.record(TransitComparison(from: TransitComparison.cell(bedford), to: TransitComparison.cell(bryantPark), hour: 84,
                                           coast: 30, apple: 28, live: false, plan: UUID()), since: store.mark)
        }
        XCTAssertEqual(store.all().count, 3)
        XCTAssertFalse(store.appleUsuallyFaster(from: bedford, to: bryantPark), "2 minutes is about the same")
        // Cells are about 150 m: a block apart, a different cell.
        XCTAssertNotEqual(TransitComparison.cell(bedford), TransitComparison.cell(Spot(lat: bedford.lat + 0.003, lon: bedford.lon)))
    }

    // MARK: S23 on Plan

    /// Counts live refreshes, answering with nothing newer.
    private final class CountingLive: LiveSource, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var updates: Int { lock.withLock { count } }
        func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
            lock.withLock { count += 1 }
            return live
        }
    }

    func testReappearingRefreshesLiveTimesAtOnce() async throws {
        let live = CountingLive(), clock = Clock(noon)
        let model = try model(ScriptedApple([bryantPark: 25]), clock: clock, live: live)
        go(model, to: bryantPark)
        try await settle { model.phase == .ready }
        XCTAssertFalse(try XCTUnwrap(model.plan).rides.isEmpty)
        let before = live.updates
        XCTAssertEqual(model.refreshDelay, 30, "Every 30 s while Plan shows")
        // Back in front: no wait for the 30 s timer.
        await model.reappeared()
        XCTAssertEqual(live.updates, before + 1)
        // Nothing newer came, so the timer backs off: 60 s, then doubling to 5 minutes.
        XCTAssertEqual(model.refreshDelay, 60)
        for _ in 0..<4 { await model.reappeared() }
        XCTAssertEqual(model.refreshDelay, 300)
    }

    func testPlanRefreshesOnlyWhenOnScreenWithoutATrip() {
        XCTAssertTrue(PlanView.refreshes(visible: true, active: true, plan: true, guiding: false))
        XCTAssertFalse(PlanView.refreshes(visible: false, active: true, plan: true, guiding: false), "Another tab")
        XCTAssertFalse(PlanView.refreshes(visible: true, active: false, plan: true, guiding: false), "In the background")
        XCTAssertFalse(PlanView.refreshes(visible: true, active: true, plan: false, guiding: false), "Nothing planned")
        XCTAssertFalse(PlanView.refreshes(visible: true, active: true, plan: true, guiding: true), "The trip refreshes its own times")
    }
}
