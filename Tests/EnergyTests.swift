import XCTest
@testable import Coast

/// Trip energy through the real planner: `PlanModel`, `TripPlanner`, `PlanRider` and the board session.
@MainActor
final class PlanEnergyTests: XCTestCase {
    private let setup = Setup(parts: Parts(mm: 105, teeth: 68))
    // Outside New York, so no subway search, street data or terrain.
    private let home = Spot(lat: 41.30, lon: -72.92), away = Spot(lat: 41.31, lon: -72.93)

    private struct Fixed: RouteSource {
        let miles: Double
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            [PlannedRoute(path: [from, to], miles: miles, notices: [])]
        }
        func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.noRoute }
    }
    private struct Weather: ForecastSource {
        let celsius: Double?
        var chance = 0.0
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
            guard let celsius else { throw URLError(.notConnectedToInternet) }
            let hours = (-6...6).map { WeatherHour(date: date.addingTimeInterval(Double($0) * 3600 - 60), chance: $0 >= 0 ? chance : 0,
                                                   celsius: celsius) }
            return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com")!))
        }
    }

    private func store() throws -> UserDefaults {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return store
    }

    private func model(_ store: UserDefaults, miles: Double = 1.5, celsius: Double? = nil) -> PlanModel {
        PlanModel(planner: TripPlanner(routes: Fixed(miles: miles), forecast: Weather(celsius: celsius), live: NoLiveTimes()), defaults: store)
    }

    /// What PlanView does: adopt the rider, set the ends, and plan when the phase becomes `.planning`.
    private func plan(_ model: PlanModel, _ rider: PlanRider, from: Spot? = nil, to: Spot? = nil) async throws {
        model.update(rider)
        model.start(from: PlanPlace(name: "Home", spot: from ?? home))
        model.go(to: PlanPlace(name: "Away", spot: to ?? away))
        if model.phase == .planning { model.replan(model.rider) }
        let deadline = Date.now.addingTimeInterval(20)
        while model.phase != .ready, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.phase, .ready)
    }

    private func rider(_ energy: RangeModel, charge: Int = 90) -> PlanRider {
        PlanRider(charge: ChargeReading(percent: charge, date: .now), reserve: 15, mode: 2, energy: energy)
    }

    private func ride(miles: Double, spent: Int, mode: Int = 2, start: Date = .now.addingTimeInterval(-1800),
                      trip: UUID? = nil, source: String = "board/pack", initial: Int = 90) throws -> Ride {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [UInt8(mode)])
        board.ingest(.battery, [UInt8(initial)])
        var ride = try XCTUnwrap(Ride(board: board, source: source, setup: setup, at: start))
        ride.ticks += UInt32(setup.ticks(miles: miles).rounded())
        ride.remaining = initial - spent
        ride.end = start.addingTimeInterval(miles / 10 * 3600)
        ride.tripID = trip
        return ride
    }

    private func fresh() -> RangeModel { RangeModel(history: [], source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX) }

    // MARK: S4 · One arrival number while recording (confirmation rank 1)

    func testOneArrivalNumberDuringARecordedRide() async throws {
        let store = try store()
        let session = BoardSession(defaults: store)
        session.preview()
        let model = model(store)
        try await plan(model, PlanRider(session, saved: nil))
        let planned = try XCTUnwrap(model.option?.battery)
        XCTAssertEqual(model.option?.kind, .skate)
        // The Plan tab's record button. The demo ride starts an hour back, so its miles pass the speed check.
        model.expectRide()
        session.clock = { .now.addingTimeInterval(-3600) }
        session.requestBoundary(.start)
        session.clock = { .now }
        let started = try XCTUnwrap(session.active)
        XCTAssertEqual(started.mode, planned.mode)
        model.follow(session.active, rides: session.prefs.rides, board: "board", guiding: false)
        XCTAssertEqual(model.promise?.ride, started.id)
        for _ in 0..<510 { session.tick() }
        // Every battery reading changes the view's rider.
        model.update(PlanRider(session, saved: nil))
        let ride = try XCTUnwrap(session.active)
        // The stock Stealth demo advances 75 ticks per step.
        XCTAssertEqual(ride.miles, 510 * 75 * BoardModel.stealth.milesPerTick, accuracy: 0.02)
        let shown = try XCTUnwrap(model.progress(ride))
        XCTAssertEqual(model.arrival(try XCTUnwrap(model.option), riding: ride), shown, "The route card shows the riding number")
        XCTAssertGreaterThanOrEqual(shown.middle, ride.remaining - 1, "Almost there: almost nothing left to use")
        XCTAssertLessThan(try XCTUnwrap(model.option?.battery?.oneWay.middle), shown.middle - 5,
                          "The whole trip again from here is a different, wrong answer")
    }

    func testAModeChangeOrInterruptionPausesTheArrival() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let mode = try XCTUnwrap(model.option?.battery?.mode)
        var ride = try ride(miles: 0.5, spent: 5, mode: mode)
        model.expectRide()
        model.follow(ride, rides: [], board: "board", guiding: false)
        XCTAssertNotNil(model.progress(ride))
        var interrupted = ride
        interrupted.interrupted = true
        XCTAssertNil(model.progress(interrupted))
        XCTAssertNil(model.arrival(try XCTUnwrap(model.option), riding: interrupted), "No stale whole-trip number either")
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [4])
        board.ingest(.battery, [UInt8(ride.remaining)])
        ride.observe(board, at: ride.end.addingTimeInterval(60))
        XCTAssertNil(model.progress(ride), "Switched to Hyper: the plan's rate no longer applies")
    }

    // MARK: Release 20 M3 · A calibration tweak keeps the learning

    /// Applying a 2% GPS suggestion on the same wheels and pulley keeps what range, the efficiency trend and the skate
    /// pace learned. Only the miles scale, by the calibration. Other parts still start from their own prior.
    func testACalibrationTweakKeepsTheRangeLearning() throws {
        let rides = try (1...8).map { day in try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-Double(day) * 86400)) }
        let trip = CalibrationTrip(source: "board/pack", setup: setup, mode: 2, miles: 2, initial: 80, remaining: 58,
                                   start: .now.addingTimeInterval(-7200), end: .now.addingTimeInterval(-3600), hidden: 0)
        var prefs = Preferences()
        prefs.tuningBoard = "board"
        prefs.setup = setup
        func model(_ setup: Setup) -> RangeModel {
            RangeModel(history: rides, trips: [trip], source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX)
        }
        let before = model(prefs.setup)
        prefs.apply(CalibrationSuggestion(setup: prefs.setup, calibration: 1.02, measured: 1.02, rides: 3, miles: 9,
                                          applicable: true, cause: nil))
        XCTAssertEqual(prefs.setup.calibration, 1.02)
        let after = model(prefs.setup)
        XCTAssertEqual(before.rates[2].origin, .rides(9))
        XCTAssertEqual(after.rates[2].origin, before.rates[2].origin, "Still learned from these wheels")
        XCTAssertEqual(after.rates[2].samples, before.rates[2].samples)
        XCTAssertEqual(after.rates[2].confidence, before.rates[2].confidence, "Battery's Calibration row keeps its word")
        XCTAssertEqual(after.rates[2].variance / before.rates[2].variance, 1, accuracy: 0.02, "Only the longer miles weigh in")
        XCTAssertEqual(after.rates[2].miles / before.rates[2].miles, 1.02, accuracy: 0.005, "Miles scale by the calibration")

        let trend = Ride.rangeTrend(rides, source: "board/pack", setup: prefs.setup, mode: 2)
        XCTAssertEqual(trend.count, 8, "The efficiency chart keeps its rides")
        XCTAssertEqual(trend.last?.miles ?? 0, 3 * 1.02, accuracy: 0.01)
        let pace = (SkatePace(history: rides, source: "board/pack", setup: setup),
                    SkatePace(history: rides, source: "board/pack", setup: prefs.setup))
        XCTAssertEqual(pace.0.rides, 8)
        XCTAssertEqual(pace.1.rides, pace.0.rides, "Plan's skate pace keeps its rides")
        let check = TimingCheck(base: 600, exposure: 0, actual: 660, predicted: 600, date: .now, setup: setup)
        XCTAssertNotEqual(SkatePace(history: [], source: "board/pack", setup: prefs.setup, timing: Array(repeating: check, count: 6)).scale,
                          1, "Timed legs on the same parts still count")

        var stock = prefs.setup
        stock.parts = nil
        XCTAssertEqual(model(stock).rates[2].origin, .otherSetups, "Different parts still start over")
    }

    // MARK: Cold (confirmation rank 2)

    /// Six 3 mi rides that each used 33 points, ridden at `celsius` (nil: not known, as before rides kept it).
    private func history(_ celsius: Double?) throws -> RangeModel {
        let rides = try (1...6).map { day in
            var ride = try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-Double(day) * 86400))
            ride.celsius = celsius
            return ride
        }
        return RangeModel(history: rides, source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX)
    }

    /// What Plan says a 3 mi skate uses, from 90%, with a forecast at `celsius` (nil: no forecast).
    private func planned(_ energy: RangeModel, _ celsius: Double?) async throws -> Double {
        let model = model(try store(), miles: 3, celsius: celsius)
        try await plan(model, rider(energy))
        return try XCTUnwrap(model.option?.battery?.usage.percent)
    }

    func testAWarmHistoryStillPaysForTheCold() async throws {
        for (name, energy) in [("rides with no temperature", try history(nil)), ("rides at 18 °C", try history(18)), ("no rides", fresh())] {
            let mild = try await planned(energy, nil)
            let freezing = try await planned(energy, -5)
            XCTAssertGreaterThan(freezing, mild * 1.15, "\(name): nothing learned in the cold, so −5 °C still costs")
        }
    }

    func testColdRidesAreNotChargedTwice() async throws {
        let cold = try history(-5)
        let freezing = try await planned(cold, -5)
        XCTAssertEqual(freezing, 33, accuracy: 33 * 0.04, "The rides at −5 °C already hold its cost")
        let mild = try await planned(cold, 18)
        XCTAssertLessThan(mild, freezing * 0.9, "A mild day costs less than the cold rides did")
        // Board has no forecast, so its range is for the weather the rider has been riding in. Plan on such a day agrees.
        XCTAssertEqual(cold.typicalCold, RangeModel.coldTerm(-5), accuracy: 1e-9)
        for (charge, reserve) in [(90, 15), (50, 15)] {
            let range = try XCTUnwrap(cold.range(mode: 2, charge: charge, reserve: reserve))
            let used = try XCTUnwrap(cold.usage(miles: range.miles, mode: 2, conditions: .init(celsius: -5), charge: Double(charge)))
            XCTAssertEqual(used.percent, Double(charge - reserve), accuracy: 0.3, "\(charge)→\(reserve)")
        }
    }

    /// The two ways a ride learns its weather: Plan's forecast for a ride started from Plan, and Board's start check.
    func testARideKeepsTheTemperatureItStartedIn() async throws {
        let store = try store()
        let session = BoardSession(defaults: store)
        session.preview()
        let model = model(store, celsius: -5)
        try await plan(model, PlanRider(session, saved: nil))
        // The app's keeper, not Plan's view, follows the ride. No trip file is kept.
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: store),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: FakeWatch(),
                                store: TripStore(url: nil), defaults: store)
        let keeper = PromiseKeeper(plan: model, trips: trips, session: session)
        keeper.start()
        model.expectRide()
        var count = keeper.settles
        session.requestBoundary(.start)
        let started = try XCTUnwrap(session.active)
        for _ in 0..<200 where keeper.settles == count { await Task.yield() }
        XCTAssertEqual(session.active?.celsius, -5, "The plan's forecast, through the app's keeper")
        count = keeper.settles
        session.noteTemperature(12, ride: started.id)
        for _ in 0..<200 where keeper.settles == count { await Task.yield() }
        session.endRide()
        let saved = try XCTUnwrap(session.prefs.rides.first { $0.id == started.id })
        XCTAssertEqual(saved.celsius, -5, "Kept once, from the plan")

        session.requestBoundary(.start)
        let next = try XCTUnwrap(session.active)
        session.noteTemperature(99, ride: next.id)
        XCTAssertNil(session.active?.celsius, "Not a forecast")
        session.noteTemperature(3, ride: UUID())
        XCTAssertNil(session.active?.celsius, "Only the ride it was looked up for")
        XCTAssertNil(model.temperature(of: next), "Not the ride Plan promised")
    }

    /// Every start reaches `beginRide`: Board's button, Plan's record button and a Watch start on a live link all call
    /// `requestBoundary(.start)`. The session looks up the weather itself, at Core Location's fix, through the shared
    /// forecast. The demo never goes online, so each forecast here is one Plan already fetched.
    func testEveryRideStartLooksUpItsOwnWeather() async throws {
        let session = BoardSession(defaults: try store())
        session.preview()
        let here = TripFix(spot: home, accuracy: 20, time: .now)
        func fetched(_ weather: Weather) async throws -> BestForecast {
            let forecast = BestForecast([weather])
            _ = try await forecast.hours(at: home, around: .now)
            return forecast
        }
        session.weather = StartWeather.Source(forecast: try await fetched(Weather(celsius: 3)), fix: { here })
        session.requestBoundary(.start)
        let ride = try XCTUnwrap(session.active)
        try await until { session.active?.celsius != nil }
        XCTAssertEqual(session.active?.celsius, 3)
        XCTAssertNil(session.startNote, "Dry: no note, but the temperature still counts")
        session.noteTemperature(12, ride: ride.id)
        session.endRide()
        XCTAssertEqual(session.prefs.rides.first { $0.id == ride.id }?.celsius, 3, "Kept once")

        // Rain soon: Board gets its note for this ride.
        session.weather = StartWeather.Source(forecast: try await fetched(Weather(celsius: 8, chance: 0.8)), fix: { here })
        session.requestBoundary(.start)
        let wet = try XCTUnwrap(session.active)
        try await until { session.startNote != nil }
        XCTAssertEqual(session.startNote, StartNote(ride: wet.id, note: .init(text: "Rain likely within the hour.", symbol: "cloud.rain.fill")))
        XCTAssertEqual(session.active?.celsius, 8)
        session.endRide()

        // No recent fix: no lookup, so the ride stays untagged rather than guessing.
        session.weather = StartWeather.Source(forecast: try await fetched(Weather(celsius: -4)), fix: { nil })
        session.requestBoundary(.start)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(session.active?.celsius)
    }

    /// The National Weather Service sometimes reports an hour without a temperature. A ride starting in that hour
    /// stays untagged, rather than training the cold curve on a made-up 10 °C.
    func testAWeatherReportWithoutATemperatureTeachesNothing() async throws {
        struct Station: ForecastSource {
            func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
                let stamp = ISO8601DateFormatter().string(from: date.addingTimeInterval(-600))
                let observed = try NationalWeather.past(Data("""
                {"features":[{"properties":{"timestamp":"\(stamp)","textDescription":"Cloudy","temperature":{"value":null}}}]}
                """.utf8))
                let later = (1...6).map { WeatherHour(date: date.addingTimeInterval(Double($0) * 3600 - 600), celsius: -6) }
                return (observed + later, WeatherCredit(name: "Test", page: URL(string: "https://example.com")!))
            }
        }
        let forecast = BestForecast([Station()])
        _ = try await forecast.hours(at: home, around: .now)
        let session = BoardSession(defaults: try store())
        session.preview()
        let here = TripFix(spot: home, accuracy: 20, time: .now)
        var answered = false
        session.weather = StartWeather.Source(forecast: forecast, fix: { here })
        session.requestBoundary(.start)
        let ride = try XCTUnwrap(session.active)
        StartWeather.Source(forecast: forecast, fix: { here }).start(at: .now, fetch: false) { _ in answered = true }
        try await until { answered }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(answered)
        XCTAssertNil(session.active?.celsius, "Unknown, so the ride counts as mild")
        session.endRide()
        XCTAssertNil(session.prefs.rides.first { $0.id == ride.id }?.celsius)
    }

    private func until(_ condition: @MainActor () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(5)
        while !condition(), Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testSamplesCarryTheirRidesTemperature() throws {
        var cold = try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-86400))
        cold.celsius = -5
        XCTAssertEqual(RangeModel.samples([cold]).first?.celsius, -5)
        // Short rides pool. A part with no temperature counts as mild, as the fit treats it.
        var short = try ride(miles: 0.5, spent: 6, start: .now.addingTimeInterval(-7200))
        short.celsius = 0
        let unknown = try ride(miles: 0.4, spent: 4, start: .now.addingTimeInterval(-3600))
        let pooled = try XCTUnwrap(RangeModel.samples([short, unknown]).first)
        XCTAssertEqual(pooled.spent, 10)
        XCTAssertEqual(try XCTUnwrap(pooled.celsius), (6 * 0 + 4 * RangeModel.mild) / 10, accuracy: 1e-9)
        var broken = cold
        broken.celsius = 400
        XCTAssertNil(RangeModel.samples([broken]).first?.celsius, "A saved value no forecast gives is ignored")
    }

    // MARK: S5 · Trip checks (confirmation rank 6)

    func testOnlyASkateRideStartedFromPlanGetsAPromise() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let mode = try XCTUnwrap(model.option?.battery?.mode)
        let dashboard = try ride(miles: 0.1, spent: 0, mode: mode)
        model.follow(dashboard, rides: [], board: "board", guiding: false)
        XCTAssertNil(model.promise, "A Dashboard or Watch start isn't this plan")

        let transit = PlanModel(planner: TripPlanner(routes: Fixed(miles: 1.5), forecast: Weather(celsius: nil), live: NoLiveTimes()), defaults: store)
        try await plan(transit, rider(fresh()), from: Spot(lat: 40.7177, lon: -73.9571), to: Spot(lat: 40.7359, lon: -73.9911))
        let mixed = try XCTUnwrap(transit.plan?.options.first { $0.kind == .transit && $0.skateMiles > 0.3 })
        transit.selected = mixed.id
        transit.expectRide()
        transit.follow(try ride(miles: 0.1, spent: 0, mode: mixed.battery?.mode ?? 2), rides: [], board: "board", guiding: false)
        XCTAssertNil(transit.promise, "A transit option's skate legs aren't one ride")
    }

    func testAStalePromiseIsDroppedAndAFinishedOneIsCheckedAfterRelaunch() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let planned = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(planned.battery?.mode)
        var ride = try ride(miles: 0, spent: 0, mode: mode)
        model.expectRide()
        model.follow(ride, rides: [], board: "board", guiding: false)
        XCTAssertNotNil(model.promise)

        // The app is killed mid-ride, and the ride finishes before Plan opens again.
        ride = try self.ride(miles: planned.skateMiles, spent: 16, mode: mode, start: ride.start)
        ride.id = try XCTUnwrap(model.promise?.ride)
        let relaunched = self.model(store)
        XCTAssertNotNil(relaunched.promise)
        relaunched.follow(nil, rides: [ride], board: "board", guiding: false)
        XCTAssertNil(relaunched.promise)
        XCTAssertEqual(relaunched.checks(for: "board").count, 1)
        XCTAssertEqual(relaunched.checks(for: "board").first?.used, 16)

        // A promise whose ride never saved is dropped, not matched to some later ride.
        model.expectRide()
        model.follow(try self.ride(miles: 0, spent: 0, mode: mode), rides: [], board: "board", guiding: false)
        let again = self.model(store)
        again.follow(nil, rides: [try self.ride(miles: planned.skateMiles, spent: 16, mode: mode)], board: "board", guiding: false)
        XCTAssertNil(again.promise)
        XCTAssertEqual(again.checks(for: "board").count, 1)
    }

    func testAGuidedTripIsCheckedOnceFromAllItsLegs() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let trip = UUID()
        model.guided(trip, board: "board")
        let first = try ride(miles: option.skateMiles / 2, spent: 8, mode: mode, start: .now.addingTimeInterval(-3000), trip: trip)
        let second = try ride(miles: option.skateMiles / 2, spent: 8, mode: mode, start: .now.addingTimeInterval(-1200), trip: trip)
        model.follow(nil, rides: [first], board: "board", guiding: true)
        XCTAssertNotNil(model.promise, "Walking between legs: the trip isn't over")
        model.guideClosed(arrived: true)
        model.follow(second, rides: [first], board: "board", guiding: false)
        XCTAssertNotNil(model.promise, "The last leg is still finishing")
        model.follow(nil, rides: [second, first], board: "board", guiding: false)
        XCTAssertNil(model.promise)
        XCTAssertEqual(model.checks(for: "board").map(\.used), [16])
        model.follow(nil, rides: [second, first], board: "board", guiding: false)
        XCTAssertEqual(model.checks(for: "board").count, 1, "Once")
    }

    func testAbandonedKilledOrUnrecordedTripsLeaveNoCheck() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let legs = { (trip: UUID) in try [self.ride(miles: option.skateMiles, spent: 16, mode: mode, trip: trip)] }

        let abandoned = UUID()
        model.guided(abandoned, board: "board")
        model.guideClosed(arrived: false)
        model.follow(nil, rides: try legs(abandoned), board: "board", guiding: false)

        let killed = UUID()
        model.guided(killed, board: "board")
        let relaunched = self.model(store)
        relaunched.follow(nil, rides: try legs(killed), board: "board", guiding: false)
        XCTAssertNil(relaunched.promise, "No arrival was seen, so the trip may be partial")

        let unrecorded = UUID()
        relaunched.guided(unrecorded, board: "board")
        relaunched.guideClosed(arrived: true)
        relaunched.follow(nil, rides: [], board: "board", guiding: false)
        XCTAssertNil(relaunched.promise, "Board never connected: nothing to compare")
        XCTAssertTrue(relaunched.checks(for: "board").isEmpty)
    }

    func testChecksStayWithTheirBoardAndSkipTheDemo() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        for board in ["A", nil] {
            let ride = try ride(miles: option.skateMiles, spent: 16, mode: mode)
            model.expectRide()
            model.follow(ride, rides: [], board: board, guiding: false)
            model.follow(nil, rides: [ride], board: board, guiding: false)
        }
        XCTAssertEqual(model.checks(for: "A").count, 1)
        XCTAssertTrue(model.checks(for: "B").isEmpty, "Another board's band is untouched")
        XCTAssertTrue(model.checks(for: "demo").isEmpty)
    }

    func testOneBoardsChecksCantPushOutAnothers() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        for board in ["A"] + Array(repeating: "B", count: TripCheckStore.kept + 5) {
            let ride = try ride(miles: option.skateMiles, spent: 16, mode: mode)
            model.expectRide()
            model.follow(ride, rides: [], board: board, guiding: false)
            model.follow(nil, rides: [ride], board: board, guiding: false)
        }
        XCTAssertEqual(model.checks(for: "A").count, 1, "A's only check survives B's busy month")
        XCTAssertEqual(model.checks(for: "B").count, TripCheckStore.kept, "Each board keeps its newest")
        XCTAssertEqual(PlanModel(defaults: store).checks(for: "A").count, 1, "And after relaunch")
    }

    /// A board's range band elsewhere in the app can use the same checks without opening Plan.
    func testABoardsChecksAreReadableWithoutPlan() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model, rider(fresh()))
        let option = try XCTUnwrap(model.option)
        let ride = try ride(miles: option.skateMiles, spent: 16, mode: try XCTUnwrap(option.battery?.mode))
        model.expectRide()
        model.follow(ride, rides: [], board: "A", guiding: false)
        model.follow(nil, rides: [ride], board: "A", guiding: false)
        XCTAssertEqual(TripCheckStore.checks(for: "A", in: store), model.checks(for: "A"))
        XCTAssertEqual(TripCheckStore.checks(for: "A", in: store).map(\.used), [16])
        XCTAssertTrue(TripCheckStore.checks(for: "B", in: store).isEmpty)
        XCTAssertTrue(TripCheckStore.checks(for: nil, in: store).isEmpty)
    }

    /// The ride trains the rate, so the next plan moves. The check narrows or widens the band. Neither counts twice.
    func testAFinishedPlannedRideImprovesTheNextEstimate() async throws {
        let store = try store()
        let session = BoardSession(defaults: store)
        let id = UUID()
        session.simulateConnection(board: .demo, id: id)
        session.prefs.parts = setup.parts
        let model = model(store, miles: 2)
        try await plan(model, PlanRider(session, saved: nil))
        let before = try XCTUnwrap(model.option?.battery)
        // The board actually uses 13 points a mile.
        var checks: [TripCheck] = []
        for day in 1...4 {
            let ride = try ride(miles: 2, spent: 26, mode: before.mode, start: .now.addingTimeInterval(-Double(day) * 86400),
                                source: session.source)
            model.expectRide()
            model.follow(ride, rides: session.prefs.rides, board: id.uuidString, guiding: false)
            session.prefs.rides.insert(ride, at: 0)  // What `endRide` does
            model.follow(nil, rides: session.prefs.rides, board: id.uuidString, guiding: false)
            checks = model.checks(for: id.uuidString)
        }
        XCTAssertEqual(checks.count, 4)
        model.update(PlanRider(session, saved: nil))
        let after = try XCTUnwrap(model.option?.battery)
        XCTAssertLessThan(abs(after.usage.percent - 26), abs(before.usage.percent - 26), "Closer to what the board really uses")
        XCTAssertEqual(model.rider.energy?.misses.count, 4)
    }

    // MARK: The sample trip, term by term

    /// The DEBUG `-plan-sample` trip, Domino Park to Bryant Park at 4 °C with a 6 mph NW wind, from 100%, through the
    /// real `PlanView` path: `PlanRider(session…)` and `TripPlanner.forArguments`.
    private func sampleTrip(_ session: BoardSession) async throws -> (skate: TripOption, alternate: TripOption, energy: RangeModel) {
        let model = PlanModel(planner: TripPlanner.forArguments(["-plan-sample", "-plan-clock", "12:00"]), defaults: try store())
        let rider = PlanRider(session, saved: ChargeReading(percent: 100, date: .now, manual: true))
        try await plan(model, rider, from: Spot(lat: 40.7146, lon: -73.9681), to: Spot(lat: 40.7536, lon: -73.9832))
        let options = try XCTUnwrap(model.plan?.options)
        return (try XCTUnwrap(options.first { $0.id == "skate" }), try XCTUnwrap(options.first { $0.id == "skate/alternate" }),
                try XCTUnwrap(rider.energy))
    }

    /// With no board, Coast can't know the pack, so it plans the small one (a Mini S, half a Mini X) and only Beginner to
    /// Expert. On stock wheels the sample uses about 17.3 points per mile.
    func testTheSampleWithNoBoardPlansTheSmallPack() async throws {
        let (skate, alternate, energy) = try await sampleTrip(BoardSession(defaults: try store()))
        XCTAssertNil(energy.rated, "Unknown pack")
        XCTAssertEqual(energy.modeCount, 3)
        // Boosted's formula at ratio 1 on stock wheels in Expert.
        XCTAssertEqual(energy.rates[2].percentPerMile, 100 / RangeModel.Boosted.miles(mode: 2, ratio: 1), accuracy: 0.02)
        XCTAssertEqual(skate.skateMiles, 5.03, accuracy: 0.05)
        let picked = try XCTUnwrap(skate.battery)
        XCTAssertEqual(picked.mode, 0, "Only Beginner gets there")
        XCTAssertEqual(picked.usage.percent / skate.skateMiles, 17.3, accuracy: 0.5)
        XCTAssertEqual(picked.oneWay.middle, 12, accuracy: 2)
        XCTAssertEqual(alternate.battery?.oneWay.reach, .short, "The 5.1 mi route: “Low battery”")
    }

    /// Custom setup: a Mini X on 105 mm wheels and a 68T pulley in Hyper, no ride history, 100%. Each term of the
    /// skate's energy, and Board's home-screen range for the same setup, which Plan must agree with in mild, still,
    /// flat conditions.
    func testCustomSetupSampleTripTermByTermAndBoardAgrees() async throws {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [4])
        board.ingest(.battery, [100])
        let session = BoardSession(defaults: try store())
        session.simulateConnection(board: board, id: UUID())
        session.prefs.parts = setup.parts
        XCTAssertEqual(session.prefs.setup.factor, 1.0809, accuracy: 0.0001, "105 mm wheels, 68T: custom setup")
        let (skate, _, energy) = try await sampleTrip(session)
        let miles = skate.skateMiles, c = skate.conditions
        // 1. Rated: the original Boosted app's formula for a Mini X (ratio 2, 170 lb), Hyper 7.41 mi from full.
        XCTAssertEqual(try XCTUnwrap(energy.rated?[4]), 7.41, accuracy: 0.01)
        // 2. Setup: 105/68 cruises 8.1% faster, so 8.8% more push: 13.49 → 14.68 points a mile.
        XCTAssertEqual(energy.rates[4].percentPerMile, 100 / 7.4107 * 1.0878, accuracy: 0.02)
        func used(_ conditions: TripConditions) throws -> Double {
            try XCTUnwrap(energy.usage(miles: miles, mode: 4, conditions: conditions)).percent
        }
        let base = try used(.init())
        XCTAssertEqual(base, miles * energy.rates[4].percentPerMile, accuracy: 1e-9)
        // 3. Wind: a 5.6 mph average headwind, a third of it at street level, is 12% more push at Hyper's speed.
        XCTAssertEqual(c.headwindMPH, 5.56, accuracy: 0.3)
        XCTAssertEqual(try used(.init(headwindMPH: c.headwindMPH)) / base, 1.12, accuracy: 0.02)
        // 4. Cold: 4 °C loses 10.5% of the pack, so 11.8% more points. No history to say otherwise.
        XCTAssertEqual(try used(.init(celsius: c.celsius)) / base, 1 / (1 - 0.25 * 16 / 38), accuracy: 1e-6)
        // 5. Hills: the Williamsburg Bridge, 82 m up from the waterfront, beyond the 8 m a mile the rate already holds.
        XCTAssertEqual(c.climb, 82, accuracy: 8)
        XCTAssertEqual(try used(.init(climb: c.climb, descent: c.descent)) - base, 5.8, accuracy: 1.5)
        // 6. All together, from 100%: no charge band learned yet. The reserve only decides "Low battery".
        let hyper = try XCTUnwrap(skate.modes.first { $0.mode == 4 })
        XCTAssertEqual(hyper.usage.percent, 102.9, accuracy: 3)
        XCTAssertEqual(hyper.oneWay.reach, .short, "Hyper doesn't get there with 15% left")
        XCTAssertEqual(skate.battery?.mode, 1, "Plan suggests Eco")
        XCTAssertEqual(skate.battery?.oneWay.middle ?? 0, 41, accuracy: 3)

        // Board's home screen at 100% in Hyper, and Plan for that many miles in mild, still, flat weather.
        let range = try XCTUnwrap(session.shownRange?.estimate)
        XCTAssertEqual(range.miles, 5.79, accuracy: 0.05, "85 points above the 15% reserve at 14.68 a mile")
        XCTAssertEqual(range.full, 6.81, accuracy: 0.05)
        let plan = try XCTUnwrap(energy.usage(miles: range.miles, mode: 4, conditions: .init(), charge: 100))
        XCTAssertEqual(plan.percent, 85, accuracy: 0.3, "Board and Plan agree")
    }

    // MARK: S13 · Accuracy

    func testTypicalErrorNeedsThreeTripsIgnoresOutliersAndShrinks() {
        func check(_ error: Double) -> TripCheck { TripCheck(expected: 20, used: Int(20 + error), board: "A") }
        XCTAssertNil(TripCheck.typicalError([check(2), check(2)]), "Too few trips")
        XCTAssertEqual(TripCheck.typicalError([check(2), check(2), check(30)]), 2, "One outlier doesn't move it")
        let early = Array(repeating: check(6), count: 5)
        let later = early + Array(repeating: check(1), count: 8)
        XCTAssertEqual(TripCheck.typicalError(early), 6)
        XCTAssertEqual(TripCheck.typicalError(later), 1, "Only the last ten count, so it shrinks with use")
    }

    // MARK: Board and Plan agree (confirmation rank 10)

    /// Rides L3: Board, the widget and the Watch read their range from `BoardSession.rangeModel`. It takes the board's
    /// stored trip checks the way Plan does, so one board shows one band.
    func testBoardAndPlanShowTheSameBandFromTheTripChecks() async throws {
        let store = try store(), id = UUID()
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [2])
        board.ingest(.battery, [80])
        let session = BoardSession(defaults: store), now = Date.now
        session.clock = { now }  // One hour bucket, so only a check could cause a refit.
        session.simulateConnection(board: board, id: id)
        let unchecked = try XCTUnwrap(session.rangeEstimate)
        // Four finished planned trips that each used 26 points for 2 miles, more than Plan expected. The rides aren't
        // saved to the session, so only the checks differ between before and after.
        let model = model(store, miles: 2)
        try await plan(model, PlanRider(session, saved: nil))
        let mode = try XCTUnwrap(model.option?.battery?.mode)
        let fits = session.rangeFits
        for day in 1...4 {
            let ride = try ride(miles: 2, spent: 26, mode: mode, start: .now.addingTimeInterval(-Double(day) * 86400),
                                source: session.source)
            model.expectRide()
            model.follow(ride, rides: [], board: id.uuidString, guiding: false)
            model.follow(nil, rides: [ride], board: id.uuidString, guiding: false)
            // From the third nonzero miss each new check reaches Board at once, the same charge giving Plan's bounds.
            guard day >= 3 else { continue }
            let plan = PlanRider(session, saved: nil).energy
            let band = try XCTUnwrap(session.rangeEstimate)
            XCTAssertEqual(band, plan?.range(mode: 2, charge: 80, reserve: session.prefs.reserve), "After \(day) trips")
            XCTAssertNotEqual(band, unchecked, "After \(day) trips")
        }
        XCTAssertEqual(session.rangeFits, fits, "A check changes the band, not the fit, so nothing is refitted")
        // Another board's wild trip.
        _ = TripCheckStore.add(TripCheck(expected: 10, used: 40, board: "other"), board: "other", in: store)

        let checks = model.checks(for: id.uuidString)
        XCTAssertEqual(checks.count, 4)
        XCTAssertTrue(checks.allSatisfy { $0.miss > 0.1 }, "Each trip used more than expected")
        let planEnergy = try XCTUnwrap(PlanRider(session, saved: nil).energy)
        XCTAssertEqual(session.rangeModel.misses, checks.map(\.miss), "Same key, same checks, same order")
        let boardBand = try XCTUnwrap(session.rangeEstimate)
        XCTAssertEqual(boardBand, planEnergy.range(mode: 2, charge: 80, reserve: session.prefs.reserve), "One board, one band")
        XCTAssertGreaterThan(boardBand.high / boardBand.low, unchecked.high / unchecked.low, "The misses widen it")
        XCTAssertEqual(boardBand.miles, unchecked.miles, accuracy: 1e-9, "Checks move the band, not the middle")
        XCTAssertEqual(session.shownRange?.estimate, boardBand, "The home screen's range")
        XCTAssertEqual(session.rangeEstimate(for: 2, model: session.rangeModel), boardBand, "Ride modes' rows")
    }

    /// The demo has no checks in Plan, so it has none on Board either, even with a saved board's checks stored.
    func testTheDemoRangeTakesNoTripChecks() throws {
        let store = try store(), id = UUID()
        store.set(id.uuidString, forKey: "paired")
        for used in [14, 15, 13] {
            _ = TripCheckStore.add(TripCheck(expected: 10, used: used, board: id.uuidString), board: id.uuidString, in: store)
        }
        let session = BoardSession(defaults: store)
        XCTAssertEqual(session.rangeModel.misses.count, 3, "The saved board's own checks, offline")
        session.preview()
        XCTAssertTrue(session.demo)
        XCTAssertTrue(session.rangeModel.misses.isEmpty)
    }

    func testPlanUsesTheSameChargeBandsAsBoardRange() throws {
        for wheels in [setup, Setup(parts: Parts(mm: 85, teeth: 68))] {
            // Above 60% the board goes 8 miles a charge, below 30% only 6.
            let rides = try (1...8).flatMap { day -> [Ride] in
                var high = try ride(miles: 2.4, spent: 30, start: .now.addingTimeInterval(-Double(day) * 86400), initial: 95)
                var low = try ride(miles: 1.5, spent: 25, start: .now.addingTimeInterval(-Double(day) * 86400 + 7200), initial: 28)
                high.setup = wheels
                low.setup = wheels
                return [high, low]
            }
            let model = RangeModel(history: rides, source: "board/pack", setup: wheels, modes: 5, current: 2, model: .miniX)
            for (charge, reserve) in [(90, 65), (80, 15), (50, 15), (18, 5)] {
                let range = try XCTUnwrap(model.range(mode: 2, charge: charge, reserve: reserve))
                let used = try XCTUnwrap(model.usage(miles: range.miles, mode: 2, conditions: .init(), charge: Double(charge)))
                XCTAssertEqual(used.percent, Double(charge - reserve), accuracy: 0.3, "\(wheels.title) \(charge)→\(reserve)")
            }
        }
    }

    func testATripPastEmptySpendsOnlyTheChargeLeft() throws {
        // Below 30% this board uses about a third more a mile, and the model has learned it.
        let rides = try (1...8).flatMap { day -> [Ride] in
            [try ride(miles: 3, spent: 30, start: .now.addingTimeInterval(-Double(day) * 86400), initial: 95),
             try ride(miles: 1.5, spent: 20, start: .now.addingTimeInterval(-Double(day) * 86400 + 7200), initial: 28)]
        }
        let model = RangeModel(history: rides, source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX)
        XCTAssertGreaterThan(try XCTUnwrap(model.bands.last), 0.02)
        func used(_ miles: Double) throws -> Double {
            try XCTUnwrap(model.usage(miles: miles, mode: 2, conditions: .init(), charge: 10)).percent
        }
        XCTAssertGreaterThan(try used(3), 10, "The trip needs more than is left")
        // Both trips spend only the 10 points below 30%, so the same band applies to every mile: twice the distance
        // costs twice as much. Counting the points past empty would water the low band down on the longer trip.
        XCTAssertEqual(try used(6), 2 * (try used(3)), accuracy: 1e-6)
        let typical = try XCTUnwrap(model.usage(miles: 3, mode: 2, conditions: .init())).percent
        XCTAssertGreaterThan(try used(3), typical * 1.02, "And it's the low band's rate, dearer than a typical pack's")
    }

    func testWindIsJudgedAtTheGearedSpeed() throws {
        func headwind(_ wheels: Setup) throws -> Double {
            let model = RangeModel(history: [], source: "board/pack", setup: wheels, modes: 5, current: 2, model: .miniX)
            let calm = try XCTUnwrap(model.usage(miles: 3, mode: 2, conditions: .init()))
            let windy = try XCTUnwrap(model.usage(miles: 3, mode: 2, conditions: .init(headwindMPH: 15)))
            return windy.percent / calm.percent
        }
        // Faster gearing already pushes more air, so the same wind adds a smaller share. 105/68 and 85/68 sit
        // where the curve is flat, so stock gearing and a 40T pulley show it.
        let stock = try headwind(Setup()), fast = try headwind(Setup(parts: Parts(mm: 105, teeth: 40)))
        XCTAssertGreaterThan(stock - fast, 0.04)
    }

    // MARK: S3 · Manual estimate (confirmation rank 3)

    func testAComparedModeClearsOnceTheBoardIsInIt() async throws {
        let store = try store()
        let model = model(store)
        var rider = rider(fresh())
        rider.modes = [0, 1, 2, 3, 4]
        try await plan(model, rider)
        model.preview(4)
        XCTAssertEqual(model.preview, 4)
        rider.mode = 4
        model.update(rider)
        XCTAssertNil(model.preview, "The board is already in Hyper, so there is nothing to switch to")
        XCTAssertEqual(model.option?.battery?.mode, 4)
    }

    func testSavedSettingsFromBeforeModesKeepTheirMeaning() throws {
        func restored(_ miles: Double, wheel: String) throws -> ChosenRange? {
            var prefs = Preferences()
            prefs.wheel = wheel
            prefs.baselines = ["\(wheel)-68": miles]
            // Saved by an earlier build: the miles without their mode.
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
            json.removeValue(forKey: "baselineModes")
            let store = try store()
            store.set(try JSONSerialization.data(withJSONObject: json), forKey: "garage")
            return BoardSession(defaults: store).prefs.chosenRange
        }
        XCTAssertNil(try restored(7, wheel: "Boosted 105s"), "The old stepper's untouched 7 meant automatic")
        XCTAssertNil(try restored(8, wheel: "Orangatang Caguama"))
        XCTAssertEqual(try restored(9, wheel: "Boosted 105s"), ChosenRange(miles: 9, mode: 2), "Set by hand, in Expert")
        var prefs = Preferences()
        prefs.choose(ChosenRange(miles: 7, mode: 4))
        XCTAssertEqual(prefs.chosenRange, ChosenRange(miles: 7, mode: 4), "Chosen now, 7 is just a number")
    }

    /// Wheel settings seeds its stepper with `automaticRange`. After riding in the cold, saving that value as a
    /// hand-set range must not bake the winter into it.
    func testSavingTheAutomaticRangeInWinterChangesNothing() throws {
        let session = BoardSession(defaults: try store())
        session.simulateConnection(board: .demo, id: UUID())
        // Keep the same gearing the fixture used to convert three miles to ticks.
        session.prefs.parts = setup.parts
        session.prefs.rides = try (1...2).map { day in
            var ride = try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-Double(day) * 86400), source: session.source)
            ride.celsius = -5
            return ride
        }
        let before = session.rangeModel
        XCTAssertGreaterThan(before.typicalCold, 0.1)
        let automatic = session.automaticRange
        XCTAssertEqual(automatic.mode, 2)
        XCTAssertEqual(automatic.miles, before.mildMiles[2], accuracy: 1e-9)
        XCTAssertGreaterThan(automatic.miles, before.rates[2].miles * 1.1, "Mild, not today's winter range")
        session.prefs.choose(automatic)
        let after = session.rangeModel
        XCTAssertEqual(after.mildMiles[2], before.mildMiles[2], accuracy: before.mildMiles[2] * 0.01, "Saving automatic changes nothing")
        XCTAssertEqual(after.rates[2].miles, before.rates[2].miles, accuracy: before.rates[2].miles * 0.01)
    }

    func testAChosenRangeOutsideTheStepperCantBreakTheGarage() throws {
        let store = try store()
        let session = BoardSession(defaults: store)
        session.prefs.choose(ChosenRange(miles: 31.4, mode: 7))
        XCTAssertTrue(session.prefs.valid)
        XCTAssertEqual(BoardSession(defaults: store).prefs.chosenRange, ChosenRange(miles: 25, mode: 4), "Saved, and opens again")
        session.prefs.choose(ChosenRange(miles: 0.2, mode: -1))
        XCTAssertEqual(BoardSession(defaults: store).prefs.chosenRange, ChosenRange(miles: 1, mode: 0))
    }

    /// A garage saved before `choose` clamped, with a hand-set range outside the stepper.
    private func oldGarage(rides: [Ride]) throws -> Data {
        var prefs = Preferences()
        prefs.rides = rides
        prefs.choose(ChosenRange(miles: 9, mode: 2))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        var miles = try XCTUnwrap(json["baselines"] as? [String: Double])
        var modes = try XCTUnwrap(json["baselineModes"] as? [String: Int])
        for key in miles.keys { miles[key] = 31.4; modes[key] = 7 }
        json["baselines"] = miles
        json["baselineModes"] = modes
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertFalse(try JSONDecoder().decode(Preferences.self, from: data).valid, "As an earlier build saved it")
        return data
    }

    func testAGarageWithAnOutOfRangeEstimateOpensClamped() throws {
        let store = try store()
        let ride = try ride(miles: 3, spent: 33)
        store.set(try oldGarage(rides: [ride]), forKey: "garage")
        let session = BoardSession(defaults: store)
        XCTAssertNil(session.message, "No “Couldn’t open saved rides”")
        XCTAssertEqual(session.prefs.rides.map(\.id), [ride.id])
        XCTAssertEqual(session.prefs.chosenRange, ChosenRange(miles: 25, mode: 4))
        XCTAssertNil(store.data(forKey: "garageBackup"))
    }

    func testAGarageSetAsideForAnOutOfRangeEstimateComesBackOnce() throws {
        let store = try store()
        let old = try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-5 * 86400))
        let since = try ride(miles: 2, spent: 22, start: .now.addingTimeInterval(-86400))
        // An earlier build set the garage aside, and the rider has saved a new one since.
        store.set(try oldGarage(rides: [old]), forKey: "garageBackup")
        var fresh = Preferences()
        fresh.rides = [since]
        fresh.reserve = 20
        store.set(try JSONEncoder().encode(fresh), forKey: "garage")
        let session = BoardSession(defaults: store)
        XCTAssertEqual(session.prefs.rides.map(\.id), [since.id, old.id], "The set-aside rides come back beside the new one")
        XCTAssertEqual(session.prefs.reserve, 20, "Settings chosen since stay")
        XCTAssertNil(store.data(forKey: "garageBackup"))
        XCTAssertNotNil(store.data(forKey: "garageBackupRecovered"), "The original is still kept")
        XCTAssertEqual(BoardSession(defaults: store).prefs.rides.map(\.id), [since.id, old.id], "Saved, and only once")

        // With no garage of its own, the set-aside one is taken whole.
        let empty = try self.store()
        empty.set(try oldGarage(rides: [old]), forKey: "garageBackup")
        let restored = BoardSession(defaults: empty)
        XCTAssertEqual(restored.prefs.rides.map(\.id), [old.id])
        XCTAssertEqual(restored.prefs.chosenRange, ChosenRange(miles: 25, mode: 4))
    }

    /// Release 20 lifecycle L2: the set-aside garage holds trip destinations in backed-up defaults. Once its merge is saved
    /// it stays 30 days in case it needs undoing, then goes. The restored rides stay in the garage.
    func testARestoredGaragesOriginalExpiresAfterItsGracePeriod() throws {
        let store = try store()
        let old = try ride(miles: 3, spent: 33, start: .now.addingTimeInterval(-5 * 86400))
        let original = try oldGarage(rides: [old])
        store.set(original, forKey: "garageBackup")
        _ = BoardSession(defaults: store)
        XCTAssertNotNil(store.data(forKey: "garageBackupRecovered"))
        let stamped = try XCTUnwrap(store.object(forKey: "garageBackupRecoveredAt") as? Date, "Dated when the merge was saved")
        XCTAssertEqual(stamped.timeIntervalSinceNow, 0, accuracy: 60)
        store.set(Date.now.addingTimeInterval(-29 * 86400), forKey: "garageBackupRecoveredAt")
        _ = BoardSession(defaults: store)
        XCTAssertNotNil(store.data(forKey: "garageBackupRecovered"), "Kept within the grace period")
        store.set(Date.now.addingTimeInterval(-31 * 86400), forKey: "garageBackupRecoveredAt")
        let later = BoardSession(defaults: store)
        XCTAssertNil(store.data(forKey: "garageBackupRecovered"))
        XCTAssertNil(store.object(forKey: "garageBackupRecoveredAt"))
        XCTAssertEqual(later.prefs.rides.map(\.id), [old.id], "The restored rides stay")

        // A copy build 19 restored and kept with no date gets its grace from now.
        store.set(original, forKey: "garageBackupRecovered")
        _ = BoardSession(defaults: store)
        XCTAssertNotNil(store.data(forKey: "garageBackupRecovered"))
        XCTAssertNotNil(store.object(forKey: "garageBackupRecoveredAt"))
    }

    // MARK: S2 · Trip meter (confirmation rank 4)

    func testTheTripMeterReadsTrueMilesAndOldTripsSayStock() throws {
        func reading(_ ticks: UInt32, after previous: Mileage?) throws -> Mileage {
            var board = Snapshot.demo
            board.ingest(.odometer, withUnsafeBytes(of: ticks.littleEndian) { Array($0) })
            return try XCTUnwrap(Mileage(board, previous: previous))
        }
        let caguama = Setup(parts: Parts(mm: 85, teeth: 68))
        var start = try reading(1_000_000, after: nil)
        start.restartTrip(setup: caguama)
        let later = try reading(1_000_000 + UInt32(caguama.ticks(miles: 2).rounded()), after: start)
        XCTAssertEqual(try XCTUnwrap(later.shownTrip(on: caguama)?.miles), 2, accuracy: 0.001)
        XCTAssertEqual(later.shownTrip(on: caguama)?.stock, false)
        XCTAssertNil(later.shownTrip(on: setup), "New wheels: the trip restarts")
        XCTAssertNil(later.shownTrip(on: Setup(parts: Parts(mm: 85, teeth: 56))), "New pulley: the trip restarts")
        var tuned = caguama
        tuned.calibration = 1.02
        let sharper = try XCTUnwrap(later.shownTrip(on: tuned), "A distance calibration isn't new wheels")
        XCTAssertEqual(sharper.miles, 2 * 1.02, accuracy: 0.001)
        XCTAssertFalse(sharper.stock)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(later)) as? [String: Any])
        json.removeValue(forKey: "originSetup")
        let factorOnly = try JSONDecoder().decode(Mileage.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(try XCTUnwrap(factorOnly.shownTrip(on: caguama)?.miles), 2, accuracy: 0.001, "A trip saved with only its factor")
        json.removeValue(forKey: "originFactor")
        let old = try JSONDecoder().decode(Mileage.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.shownTrip(on: caguama)?.stock, true, "A trip from before shows stock miles, labelled")
        XCTAssertEqual(try XCTUnwrap(old.shownTrip(on: caguama)?.miles), 2 / 0.875, accuracy: 0.001)
    }

    // MARK: S4 · Hills (confirmation rank 8)

    private struct Path: RouteSource {
        let path: [Spot]
        /// Only the whole trip has a street route. Legs to and from stations keep their straight-line guess.
        var onlyWholeTrip = false
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            if onlyWholeTrip, from != path.first || to != path.last { throw PlanFailure.noRoute }
            return [PlannedRoute(path: path, miles: Spot.length(path) / 1609.344, notices: [])]
        }
        func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.noRoute }
    }

    private func skate(_ path: [Spot], onlyWholeTrip: Bool = false) async throws -> (TripOption, PlanModel) {
        let planner = TripPlanner(routes: Path(path: path, onlyWholeTrip: onlyWholeTrip), forecast: Weather(celsius: nil), live: NoLiveTimes())
        let model = PlanModel(planner: planner, defaults: try store())
        try await plan(model, rider(fresh()), from: path.first, to: path.last)
        return (try XCTUnwrap(model.plan?.options.first { $0.kind == .skate }), model)
    }

    func testTheWilliamsburgBridgeClimbIsKnown() async throws {
        let (option, _) = try await skate([Spot(lat: 40.7105, lon: -73.9635), Spot(lat: 40.7148, lon: -73.9759),
                                           Spot(lat: 40.7180, lon: -73.9868)])
        XCTAssertTrue(option.conditions.hillsKnown, "The river under the deck is the bridge, not a gap")
        XCTAssertEqual(option.conditions.climb, 45, accuracy: 15)
        var prefs = Preferences()
        prefs.metric = true
        let shown = PlanView.hills(option.conditions, prefs: prefs)
        XCTAssertEqual(shown.text, "↑\(Int(option.conditions.climb.rounded())) m ↓\(Int(option.conditions.descent.rounded())) m")
        XCTAssertTrue(shown.spoken.hasPrefix("Climbs "))
        prefs.metric = false
        XCTAssertTrue(PlanView.hills(option.conditions, prefs: prefs).text.hasSuffix(" ft"))
    }

    func testHillsPastTheElevationDataAreUnknownAndWidenTheBand() async throws {
        let path = [Spot(lat: 40.90, lon: -73.88), Spot(lat: 40.95, lon: -73.88)]
        let (option, model) = try await skate(path)
        XCTAssertFalse(option.conditions.hillsKnown)
        XCTAssertEqual(PlanView.hills(option.conditions, prefs: Preferences()).text, "Hills unknown")
        let energy = try XCTUnwrap(model.rider.energy)
        var known = option.conditions
        known.hillsKnown = true
        let unknown = try XCTUnwrap(energy.usage(miles: option.skateMiles, mode: 2, conditions: option.conditions))
        let sure = try XCTUnwrap(energy.usage(miles: option.skateMiles, mode: 2, conditions: known))
        XCTAssertEqual(unknown.percent, sure.percent, "Unknown hills add doubt, not a guessed climb")
        XCTAssertGreaterThan(unknown.spread, sure.spread)
        let shown = try XCTUnwrap(option.battery?.oneWay)
        XCTAssertEqual(shown, Arrival(charge: 90, usage: unknown, reserve: 15), "The card uses the wider band")
    }

    func testAStationLegWithoutAStreetRouteHasUnknownHills() async throws {
        let bedford = Spot(lat: 40.7177, lon: -73.9571), union = Spot(lat: 40.7359, lon: -73.9911)
        let planner = TripPlanner(routes: Path(path: [bedford, union], onlyWholeTrip: true), forecast: Weather(celsius: nil), live: NoLiveTimes())
        let model = PlanModel(planner: planner, defaults: try store())
        try await plan(model, rider(fresh()), from: bedford, to: union)
        let guessed = try XCTUnwrap(model.plan?.options.first { option in
            option.kind == .transit && option.draft.moves.contains { !$0.walking && !$0.inStation && $0.from.miles(to: $0.to) > 0.05 }
        })
        XCTAssertFalse(guessed.conditions.hillsKnown)
    }

    func testNewYorkBridgeDecks() async throws {
        let data = await PlanData.load()
        let terrain = try XCTUnwrap(data.terrain)
        let bridges: [(String, [Spot], ClosedRange<Double>)] = [
            ("Kosciuszko", [Spot(lat: 40.7230, lon: -73.9345), Spot(lat: 40.7277, lon: -73.9291), Spot(lat: 40.7320, lon: -73.9240)], 30...45),
            ("Pulaski", [Spot(lat: 40.7350, lon: -73.9540), Spot(lat: 40.7392, lon: -73.9525), Spot(lat: 40.7430, lon: -73.9510)], 8...20),
        ]
        for (name, path, up) in bridges {
            let climb = try XCTUnwrap(terrain.climb(along: path), name)
            XCTAssertTrue(up.contains(climb.up), "\(name) climbs \(climb.up) m")
            XCTAssertGreaterThanOrEqual(climb.covered, TripPlanner.knownHills, name)
        }
        // A level deck from bluff to bluff: the Hudson's bank far below is not a climb.
        let washington = try XCTUnwrap(terrain.climb(along: [Spot(lat: 40.8490, lon: -73.9410), Spot(lat: 40.8517, lon: -73.9527),
                                                             Spot(lat: 40.8545, lon: -73.9650)]))
        XCTAssertEqual(washington.up, 32, accuracy: 10)
        XCTAssertLessThan(washington.down, 10)
    }

    /// The George Washington Bridge's centre line, fitted here from the bundled NYC roadway data (the `busy` truck
    /// routes on the span), independently of the line the app keeps. Returns a point `along` metres west of
    /// midspan and `south` metres to the south side of the line.
    private func washingtonDeck() async throws -> (Double, Double) -> Spot {
        let data = await PlanData.load()
        let streets = try XCTUnwrap(data.streets)
        let span = streets.busy.flatMap { zip($0, $0.dropFirst()).map { [$0, $1] } }.filter { piece in
            abs(piece[0].lon - piece[1].lon) > 0.0015 && piece.allSatisfy { (-73.9535...(-73.9445)).contains($0.lon) && (40.8498...40.8522).contains($0.lat) }
        }.flatMap { $0 }
        XCTAssertGreaterThanOrEqual(span.count, 10, "The roadway pieces on the span")
        let n = Double(span.count), lon = span.reduce(0) { $0 + $1.lon } / n, lat = span.reduce(0) { $0 + $1.lat } / n
        let slope = span.reduce(0) { $0 + ($1.lon - lon) * ($1.lat - lat) } / span.reduce(0) { $0 + ($1.lon - lon) * ($1.lon - lon) }
        let midspanLon = -73.9527, east = 111_320 * cos(40.8517 * .pi / 180)
        let mid = Spot(lat: lat + slope * (midspanLon - lon), lon: midspanLon)
        // Unit vectors in metres (north, east): along the deck to the west, and across it to the south.
        let length = (east * east + slope * slope * 111_320 * 111_320).squareRoot()
        let west = (north: -slope * 111_320 / length, east: -east / length)
        let south = (north: west.east, east: -west.north)
        return { along, aside in
            Spot(lat: mid.lat + (along * west.north + aside * south.north) / 111_320,
                 lon: mid.lon + (along * west.east + aside * south.east) / east)
        }
    }

    /// Crossing on the south walkway, about 25 m off the centre line, climbs from Fort Washington Avenue to Fort Lee
    /// like the centre does: the whole river crossing stays on the deck.
    func testTheGeorgeWashingtonBridgeWalkwayIsOnTheDeck() async throws {
        let data = await PlanData.load()
        let terrain = try XCTUnwrap(data.terrain)
        let deck = try await washingtonDeck()
        let path = stride(from: -1150.0, through: 1150, by: 100).map { deck($0, 25) }
        let walkway = try XCTUnwrap(terrain.climb(along: path))
        XCTAssertEqual(walkway.up, 32, accuracy: 10, "Fort Washington Avenue to Fort Lee, not down to the river and up")
        XCTAssertLessThan(walkway.down, 10)
        let centre = try XCTUnwrap(terrain.climb(along: stride(from: -1150.0, through: 1150, by: 100).map { deck($0, 0) }))
        XCTAssertEqual(walkway.up, centre.up, accuracy: 3)

        // One stray point in the route's geometry, 80 m off the centre line over the water, doesn't drop the rest
        // of the crossing to the river.
        let stray = path.enumerated().flatMap { index, spot -> [Spot] in
            index == 14 ? [deck(240, 25), deck(250, 80), deck(260, 25)] : [spot]
        }
        let sampled = Spot.sample(stray, every: 60)
        let line = (deck(-1000, 0), deck(1000, 0))
        let outside = sampled.indices.filter { sampled[$0].meters(to: deck(0, 0)) < 990 && sampled[$0].meters(toSegment: line.0, line.1) >= 50 }
        XCTAssertEqual(outside.count, 1, "The premise: exactly one sampled point is off the deck")
        let jog = try XCTUnwrap(terrain.climb(along: stray))
        XCTAssertEqual(jog.up, walkway.up, accuracy: 3)
        XCTAssertLessThan(jog.down, 10)
    }

    /// Over the bridge and back in one leg: each crossing is on the deck.
    func testALegThatCrossesTheGeorgeWashingtonBridgeTwiceIsOnTheDeckBothTimes() async throws {
        let data = await PlanData.load()
        let terrain = try XCTUnwrap(data.terrain)
        let deck = try await washingtonDeck()
        let out = stride(from: -1150.0, through: 1150, by: 100).map { deck($0, 25) }
        let back = stride(from: 1150.0, through: -1150, by: -100).map { deck($0, -18) }
        let there = try XCTUnwrap(terrain.climb(along: out)), home = try XCTUnwrap(terrain.climb(along: back))
        let both = try XCTUnwrap(terrain.climb(along: out + back))
        XCTAssertEqual(both.up, there.up + home.up, accuracy: 8, "No phantom climb from the river on the way back")
        XCTAssertEqual(both.down, there.down + home.down, accuracy: 8)
        XCTAssertLessThan(both.up, 50)
    }

    /// Ride the Hudson River Greenway under the George Washington Bridge, climb to Fort Washington Avenue, then cross.
    /// The greenway stays at the water's edge: only the crossing is on the deck.
    func testTheGreenwayUnderTheGeorgeWashingtonBridgeIsNotOnTheDeck() async throws {
        let data = await PlanData.load()
        let terrain = try XCTUnwrap(data.terrain)
        let midspan = Spot(lat: 40.8517, lon: -73.9527)
        let greenway = [Spot(lat: 40.8400, lon: -73.9475), Spot(lat: 40.8460, lon: -73.9462), Spot(lat: 40.8503, lon: -73.9466),
                        Spot(lat: 40.8530, lon: -73.9442), Spot(lat: 40.8560, lon: -73.9415)]
        let hill = [Spot(lat: 40.8560, lon: -73.9415), Spot(lat: 40.8560, lon: -73.9370)]
        let crossing = [Spot(lat: 40.8560, lon: -73.9370), Spot(lat: 40.8490, lon: -73.9410), midspan, Spot(lat: 40.8545, lon: -73.9650)]
        XCTAssertTrue(greenway.contains { $0.meters(to: midspan) < 1000 }, "The greenway passes within the bridge's reach")
        let shore = try XCTUnwrap(terrain.climb(along: greenway))
        XCTAssertLessThan(shore.up, 10, "Along the water")
        let parts = try [greenway, hill, crossing].map { try XCTUnwrap(terrain.climb(along: $0)) }
        let whole = try XCTUnwrap(terrain.climb(along: greenway + hill.dropFirst() + crossing.dropFirst()))
        let honest = parts.reduce(0) { $0 + $1.up }
        XCTAssertEqual(whole.up, honest, accuracy: 8, "No phantom 60 m climb onto a deck the greenway runs under")
        XCTAssertGreaterThan(parts[2].up, 15, "The crossing still climbs to the deck and Fort Lee")
    }
}
