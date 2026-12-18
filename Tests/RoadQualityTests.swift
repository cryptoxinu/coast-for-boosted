import XCTest
@testable import Coast

/// Road quality breakdown and score, and the rain warnings.
final class RoadQualityTests: XCTestCase {
    private let a = Spot(lat: 40.70, lon: -74), b = Spot(lat: 40.72, lon: -74)
    private let now = Date(timeIntervalSince1970: 1_797_000_000)
    private let miles: (Double) -> String = { String(format: "%.1f mi", $0) }

    private func skate(_ id: String, _ legs: [(Double, RouteQuality?)], kind: TripOption.Kind = .skate) -> TripOption {
        let steps = legs.map { TransitStep.move(TransitMove(from: a, to: b, toward: "", miles: $0.0, minutes: 0, quality: $0.1)) }
        return TripOption(id: id, kind: kind, draft: Itinerary(steps: steps, extraFares: 0)).timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
    }

    // MARK: Score

    func testScoreRewardsLanesAndPunishesRoughSurface() {
        XCTAssertEqual(RoadScore(RouteQuality(greenway: 1), miles: 2).value, 100)
        XCTAssertEqual(RoadScore(RouteQuality(protectedLane: 1), miles: 2).value, 92)
        XCTAssertEqual(RoadScore(RouteQuality(painted: 1), miles: 2).value, 72)
        XCTAssertEqual(RoadScore(RouteQuality(), miles: 2).value, 52, "Unclassified streets are shared streets")
        XCTAssertEqual(RoadScore(RouteQuality(greenway: 1), miles: 2).grade, .great)
        XCTAssertEqual(RoadScore(RouteQuality(painted: 1), miles: 2).grade, .good)
        XCTAssertEqual(RoadScore(RouteQuality(), miles: 2).grade, .fair)
        XCTAssertEqual(RoadScore(RouteQuality(poor: 1), miles: 2).grade, .rough)
        XCTAssertEqual(RoadScore(RouteQuality(unpaved: 1), miles: 2).value, 0)
    }

    func testShortRoughStretchIsForgivenAndLongOnesAreNot() {
        // A block of poor pavement on two miles of greenway: no extra penalty.
        let short = RoadScore(RouteQuality(greenway: 0.95, poor: 0.05), miles: 2)
        XCTAssertTrue((95...96).contains(short.value), "\(short.value)")
        XCTAssertEqual(short.grade, .great)
        XCTAssertNil(short.advice(transit: true, distance: miles), "0.1 mi isn't worth a line")
        XCTAssertNotNil(RoadScore(RouteQuality(greenway: 0.9, poor: 0.1), miles: 2).advice(transit: true, distance: miles))
        // 0.8 mi of poor pavement on regular streets.
        let long = RoadScore(RouteQuality(poor: 0.4), miles: 2)
        XCTAssertEqual(long.grade, .rough)
        XCTAssertLessThan(long.value, 10)
        XCTAssertEqual(long.advice(transit: true, distance: miles), "Rough pavement for 0.8 mi. Consider the transit option.")
        XCTAssertEqual(long.advice(transit: false, distance: miles), "Rough pavement for 0.8 mi. Ride with care.")
        // The extra penalty is capped at 30, so 1 mi and 2 mi of bad pavement on long greenway rides score the same.
        let oneMile = RoadScore(RouteQuality(greenway: 0.95, poor: 0.05), miles: 20)
        let twoMiles = RoadScore(RouteQuality(greenway: 0.95, poor: 0.05), miles: 40)
        XCTAssertTrue((65...66).contains(oneMile.value), "\(oneMile.value)")
        XCTAssertEqual(oneMile.value, twoMiles.value)
        XCTAssertEqual(oneMile.advice(transit: true, distance: miles), "Rough pavement for 1.0 mi.", "Only a Rough grade suggests transit")
        // Unpaved counts more than poor pavement.
        let unpaved = RoadScore(RouteQuality(greenway: 0.8, unpaved: 0.2), miles: 1)
        let poor = RoadScore(RouteQuality(greenway: 0.8, poor: 0.2), miles: 1)
        XCTAssertLessThan(unpaved.value, poor.value)
        XCTAssertEqual(unpaved.advice(transit: false, distance: miles), "Unpaved or sidewalk for 0.2 mi.")
    }

    func testMoreRoughSurfaceNeverScoresHigher() {
        var last = Int.max
        for step in 0...20 {
            let rough = Double(step) / 20
            let value = RoadScore(RouteQuality(protectedLane: 1 - rough, poor: rough), miles: 3).value
            XCTAssertLessThanOrEqual(value, last, "\(rough)")
            last = value
        }
    }

    func testSpokenSummary() {
        let quality = RouteQuality(greenway: 0.6, protectedLane: 0.25)
        let road = RoadScore(quality, miles: 2)
        XCTAssertEqual(road.spoken(quality), "Road quality 91, Great. 60% greenway, 25% protected lane, 15% shared street.")
    }

    // MARK: Breakdown

    func testSharesAndPercentsAddUp() {
        let qualities = [RouteQuality(greenway: 0.333, protectedLane: 0.333, painted: 0.333),
                         RouteQuality(greenway: 0.125, protectedLane: 0.125, painted: 0.125, poor: 0.125, unpaved: 0.125),
                         RouteQuality(poor: 0.004), RouteQuality(greenway: 1), RouteQuality()]
        for quality in qualities {
            let sum = RouteQuality.order.reduce(0) { $0 + quality.share($1) }
            XCTAssertEqual(sum, 1, accuracy: 1e-9)
            XCTAssertEqual(quality.percents.reduce(0) { $0 + $1.percent }, 100, "\(quality)")
        }
        XCTAssertEqual(RouteQuality(poor: 0.004).percents.map(\.kind), [.shared], "Under half a percent is left out")
        XCTAssertEqual(RouteQuality(greenway: 0.6, painted: 0.2, poor: 0.1).rough, 0.1, accuracy: 1e-9)
        XCTAssertEqual(RouteQuality(greenway: 0.6, protectedLane: 0.2).protected, 0.8, accuracy: 1e-9)
    }

    func testEachStretchCountsOnceSurfaceFirst() throws {
        XCTAssertEqual(StreetMap.surface([.protected, .poor]), .poor, "Poor pavement on a protected lane")
        XCTAssertEqual(StreetMap.surface([.greenway, .poor]), .greenway, "The poor rating belongs to the road beside the path")
        XCTAssertEqual(StreetMap.surface([.greenway, .avoid]), .avoid)
        XCTAssertEqual(StreetMap.surface([.greenway, .protected]), .greenway)
        XCTAssertEqual(StreetMap.surface([.painted, .shared]), .painted)
        XCTAssertEqual(StreetMap.surface([]), .shared)

        // Half the route on a protected lane that is also rated poor, half on nothing at all.
        let lane = [Spot(lat: 40.70, lon: -74), Spot(lat: 40.71, lon: -74)]
        let map = StreetMap(lines: [.protected: [lane], .poor: [lane]])
        let quality = try XCTUnwrap(map.quality(of: [Spot(lat: 40.70, lon: -74), Spot(lat: 40.72, lon: -74)]))
        XCTAssertEqual(quality.poor, 0.5, accuracy: 0.05)
        XCTAssertEqual(quality.protectedLane, 0)
        XCTAssertEqual(quality.shared, 0.5, accuracy: 0.05)
    }

    func testMixedTripBlendsOnlyTheSkatedLegs() throws {
        let station = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: a, accessible: true, bus: false)
        let ride = TransitStep.ride(TransitRide(route: "L", toward: "8 Av", from: station, to: station, path: [a, b],
                                                scheduledWait: 4, scheduled: 10, wait: 4, minutes: 10))
        let steps: [TransitStep] = [
            .move(TransitMove(from: a, to: b, toward: "Bedford Av", miles: 1, minutes: 0, quality: RouteQuality(greenway: 1))), ride,
            .move(TransitMove(from: a, to: b, toward: "", miles: 0.3, minutes: 0, walking: true, quality: RouteQuality(unpaved: 1))),
            .move(TransitMove(from: a, to: b, toward: "", miles: 0.5, minutes: 0, quality: RouteQuality(poor: 1)))
        ]
        let option = TripOption(id: "mixed", kind: .transit, draft: Itinerary(steps: steps, extraFares: 0))
        let quality = try XCTUnwrap(option.quality)
        XCTAssertEqual(quality.greenway, 2.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(quality.poor, 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(quality.unpaved, 0, "Walking legs don't count")
        XCTAssertEqual(try XCTUnwrap(option.road).poorMiles, 0.5, accuracy: 1e-9)
        XCTAssertNil(TripOption(id: "walk", kind: .transit, draft: Itinerary(steps: [ride], extraFares: 0)).road)
    }

    // MARK: Ranking

    func testRoadQualityOnlyBreaksTies() {
        // Same time and the same cost: the protected lane goes ahead of the painted one, whatever the ids.
        let painted = skate("a", [(3, RouteQuality(painted: 1))]), protected = skate("b", [(3, RouteQuality(protectedLane: 1))])
        XCTAssertEqual(TripScore.cost(painted, .init()), TripScore.cost(protected, .init()))
        XCTAssertEqual(TripScore.ranked([painted, protected], .init()).map(\.id), ["b", "a"])
        // A faster option stays first even when its road quality is worse.
        let faster = skate("c", [(2, RouteQuality(painted: 1))])
        XCTAssertEqual(TripScore.ranked([protected, faster], .init()).first?.id, "c")
        XCTAssertEqual(TripScore.smoothest([painted, protected, faster], .init()), "b")
        XCTAssertNil(TripScore.smoothest([painted, faster], .init()), "Same score: no badge")
        XCTAssertNil(TripScore.smoothest([protected], .init()), "Nothing to compare")
        let ice = TripContext(weather: RideWeather(road: .ice, later: nil, celsius: -2, windMPH: 0, windFrom: 0))
        XCTAssertNil(TripScore.smoothest([painted, protected], ice), "Not on an option the rider can't take")
    }

    func testTransitIsNotPushedBehindARoughSkate() throws {
        // Transit with no skating, 0.8 min cheaper than an all-unpaved skate: transit stays first.
        let station = TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: a, accessible: true, bus: false)
        let ride = TransitStep.ride(TransitRide(route: "L", toward: "8 Av", from: station, to: station, path: [a, b],
                                                scheduledWait: 4, scheduled: 10, wait: 4, minutes: 10))
        let transit = TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [ride], extraFares: 0))
            .timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
        XCTAssertNil(transit.road)
        XCTAssertEqual(TripScore.roadWeight(transit), 0)
        let transitCost = try XCTUnwrap(TripScore.cost(transit, .init()))
        // Find a rough skate whose cost is just above the transit's.
        var miles = 0.1, rough = skate("skate", [(miles, RouteQuality(unpaved: 1))])
        while try XCTUnwrap(TripScore.cost(rough, .init())) < transitCost + 0.2 {
            miles += 0.01
            rough = skate("skate", [(miles, RouteQuality(unpaved: 1))])
        }
        XCTAssertLessThan(try XCTUnwrap(TripScore.cost(rough, .init())), transitCost + 1)
        XCTAssertEqual(TripScore.ranked([rough, transit], .init()).first?.id, "walk/L")
    }

    // MARK: Bundled data

    func testBundledDataScoresTheHudsonGreenwayAboveAPoorStreet() async throws {
        let loaded = await PlanData.load()
        let streets = try XCTUnwrap(loaded.streets)
        // Hudson River Greenway, W 59th St to W 96th St, along the river.
        let greenway = [Spot(lat: 40.76811, lon: -73.99611), Spot(lat: 40.7694, lon: -73.99522), Spot(lat: 40.77002, lon: -73.99509),
                        Spot(lat: 40.77157, lon: -73.99477), Spot(lat: 40.77336, lon: -73.99324), Spot(lat: 40.77979, lon: -73.98857),
                        Spot(lat: 40.78204, lon: -73.98774), Spot(lat: 40.7905, lon: -73.98186), Spot(lat: 40.79949, lon: -73.97544)]
        let river = try XCTUnwrap(streets.quality(of: greenway))
        let riverScore = RoadScore(river, miles: Spot.length(greenway) / 1609.344)
        XCTAssertGreaterThan(river.greenway, 0.8)
        XCTAssertLessThan(river.rough, 0.05)
        XCTAssertGreaterThanOrEqual(riverScore.value, 85)
        XCTAssertEqual(riverScore.grade, .great)

        // A stretch NYC DOT rated below 4 of 10 since 2023, between W 110th and W 125th St.
        let rough = [Spot(lat: 40.8018, lon: -73.96108), Spot(lat: 40.80543, lon: -73.95983), Spot(lat: 40.80805, lon: -73.95795),
                     Spot(lat: 40.80963, lon: -73.95712), Spot(lat: 40.80994, lon: -73.95714), Spot(lat: 40.81015, lon: -73.95729),
                     Spot(lat: 40.81063, lon: -73.95827)]
        let street = try XCTUnwrap(streets.quality(of: rough))
        let streetScore = RoadScore(street, miles: Spot.length(rough) / 1609.344)
        XCTAssertGreaterThan(street.poor, 0.5)
        XCTAssertEqual(streetScore.grade, .rough)
        XCTAssertLessThan(streetScore.value + 40, riverScore.value)
        XCTAssertNotNil(streetScore.advice(transit: true, distance: miles))
    }

    // MARK: Weather

    private func hours(_ change: (Int, inout WeatherHour) -> Void) -> [WeatherHour] {
        (-6...6).map { offset in
            var hour = WeatherHour(date: now.addingTimeInterval(Double(offset) * 3600 - 60), celsius: 10)
            change(offset, &hour)
            return hour
        }
    }

    func testTripWarningForRainSnowAndIce() throws {
        let trip = now.addingTimeInterval(1800)
        let rain = try XCTUnwrap(RideWeather.assess(hours { if $0 == 0 { $1.chance = 0.7 } }, from: now, to: trip))
        XCTAssertEqual(rain.warning(at: now), "Rain now.")
        let soon = try XCTUnwrap(RideWeather.assess(hours { if $0 == 1 { $1.chance = 0.7 } }, from: now, to: now.addingTimeInterval(7200)))
        let warning = try XCTUnwrap(soon.warning(at: now))
        XCTAssertTrue(warning.hasPrefix("Rain from "), warning)
        XCTAssertFalse(warning.contains(":"), "On the hour: \(warning)")
        let snow = try XCTUnwrap(RideWeather.assess(hours { if $0 == 0 { $1.chance = 0.6; $1.snow = true; $1.celsius = 2 } }, from: now, to: trip))
        XCTAssertEqual(snow.warning(at: now), "Snow now.")
        let ice = try XCTUnwrap(RideWeather.assess(hours { $1.celsius = -2; if $0 == -3 { $1.millimeters = 1 } }, from: now, to: trip))
        XCTAssertEqual(ice.warning(at: now), "Icy streets.")
        XCTAssertNil(RideWeather.assess(hours { _, _ in }, from: now, to: trip)?.warning(at: now))
        let wet = try XCTUnwrap(RideWeather.assess(hours { if $0 == -2 { $1.millimeters = 2 } }, from: now, to: trip))
        XCTAssertEqual(wet.road, .wet)
        XCTAssertNil(wet.warning(at: now), "Wet streets show in the conditions line, not the banner")
    }

    func testStartRideNoteLooksOneHourAhead() {
        XCTAssertEqual(StartWeather.note(hours { if $0 == 1 { $1.chance = 0.5 } }, at: now.addingTimeInterval(1800))?.text, "Rain likely within the hour.")
        XCTAssertNil(StartWeather.note(hours { if $0 == 3 { $1.chance = 0.9 } }, at: now), "Rain in three hours isn't within the hour")
        XCTAssertEqual(StartWeather.note(hours { if $0 == 0 { $1.chance = 0.5; $1.snow = true } }, at: now)?.symbol, "cloud.snow.fill")
        XCTAssertEqual(StartWeather.note(hours { $1.celsius = 0; if $0 == -2 { $1.snow = true } }, at: now), .init(text: "Streets may be icy.", symbol: "snowflake"))
        XCTAssertNil(StartWeather.note(hours { _, _ in }, at: now))
        XCTAssertNil(StartWeather.note([], at: now), "No forecast, no note")
    }

    private struct Fixed: ForecastSource {
        let hours: [WeatherHour]
        var delay: Duration = .zero
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
            try await Task.sleep(for: delay)
            return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com")!))
        }
    }

    func testBoardReusesPlansRecentForecastWithoutFetching() async throws {
        let rainy = hours { if $0 == 0 { $1.chance = 0.8 } }
        let forecast = BestForecast([Fixed(hours: rainy)])
        let here = TripFix(spot: Spot(lat: 40.705, lon: -74), accuracy: 30, time: now.addingTimeInterval(540))
        let empty = await StartWeather.check(fetch: false, forecast: forecast, at: now, fix: here)
        XCTAssertNil(empty, "Nothing fetched yet, and fetching isn't allowed")
        _ = try await forecast.hours(at: a, around: now)
        let note = await StartWeather.check(fetch: false, forecast: forecast, at: now.addingTimeInterval(600), fix: here)
        XCTAssertEqual(note.flatMap(StartWeather.note)?.text, "Rain likely within the hour.")
        let stale = await forecast.recent(at: now.addingTimeInterval(3700))
        XCTAssertNil(stale, "An hour-old forecast isn't reused")
        let near = await forecast.recent(at: now, near: Spot(lat: 40.71, lon: -74))
        XCTAssertNotNil(near)
        let far = await forecast.recent(at: now, near: Spot(lat: 40.80, lon: -73.95))
        XCTAssertNil(far, "Plan's forecast for a start 7 mi away isn't used here")
    }

    /// M12: Board's note needs a recent fix near the rider. No fix, or an old one, gives no note and no request.
    func testBoardNeedsARecentFixNearTheRider() async throws {
        let rainy = hours { if $0 == 0 { $1.chance = 0.8 } }
        let forecast = BestForecast([Fixed(hours: rainy)])
        _ = try await forecast.hours(at: a, around: now)
        let later = now.addingTimeInterval(600)
        let noFix = await StartWeather.check(fetch: true, forecast: forecast, at: later, fix: nil)
        XCTAssertNil(noFix, "Plan's forecast could be for a start chosen by hand, anywhere")
        let old = TripFix(spot: a, accuracy: 20, time: later.addingTimeInterval(-3600))
        let fromOld = await StartWeather.check(fetch: true, forecast: forecast, at: later, fix: old)
        XCTAssertNil(fromOld, "An hour-old fix may be from home")
        XCTAssertNil(StartWeather.spot(TripFix(spot: a, accuracy: 3000, time: later), at: later), "A cell-tower fix says too little")
        XCTAssertNil(StartWeather.spot(TripFix(spot: a, accuracy: -1, time: later), at: later), "Invalid fix")
        XCTAssertEqual(StartWeather.spot(TripFix(spot: a, accuracy: 50, time: later.addingTimeInterval(-14 * 60)), at: later), a)
        let fresh = await StartWeather.check(fetch: false, forecast: forecast, at: later, fix: TripFix(spot: a, accuracy: 20, time: later))
        XCTAssertEqual(fresh.flatMap(StartWeather.note)?.text, "Rain likely within the hour.")
        let away = await StartWeather.check(fetch: false, forecast: forecast, at: later,
                                            fix: TripFix(spot: Spot(lat: 40.80, lon: -73.95), accuracy: 20, time: later))
        XCTAssertNil(away, "Far from Plan's forecast, and fetching isn't allowed")
    }

    /// M12: the check runs only once the ride from Board has started, and never for a start that failed.
    func testBoardChecksWeatherOnlyAfterTheRideStarts() {
        var gate = StartWeatherGate()
        let ride = UUID()
        XCTAssertNil(gate.update(ride: ride, awaiting: false), "Rides Board didn't start are left alone")
        gate.requested()
        XCTAssertNil(gate.update(ride: nil, awaiting: true), "Still waiting for the mileage reading")
        XCTAssertEqual(gate.update(ride: ride, awaiting: false), ride)
        XCTAssertNil(gate.update(ride: ride, awaiting: false), "Once")

        var failed = StartWeatherGate()
        failed.requested()
        XCTAssertNil(failed.update(ride: nil, awaiting: true))
        XCTAssertNil(failed.update(ride: nil, awaiting: false), "The start failed")
        XCTAssertFalse(failed.waiting)
        XCTAssertNil(failed.update(ride: UUID(), awaiting: false), "A later ride from elsewhere doesn't count")

        var refused = StartWeatherGate()
        refused.requested()
        XCTAssertNil(refused.update(ride: nil, awaiting: false), "Refused at the tap, for example no odometer")
        XCTAssertFalse(refused.waiting)
    }

    // MARK: Coverage (M9)

    func testPartlyCoveredRouteMakesNoWholeRouteClaim() throws {
        // 0.2 mi of poor pavement with street data, 1.8 mi whose routing failed.
        let rough = skate("rough", [(0.2, RouteQuality(poor: 1)), (1.8, nil)])
        XCTAssertEqual(rough.coverage, 0.1, accuracy: 0.001)
        XCTAssertNil(rough.road, "A tenth of the route can't speak for all of it")
        let smooth = skate("smooth", [(0.2, RouteQuality(greenway: 1)), (1.8, nil)])
        XCTAssertNil(smooth.road, "Nor report 100 Great")
        let painted = skate("painted", [(2, RouteQuality(painted: 1))])
        XCTAssertNil(TripScore.smoothest([painted, smooth], TripContext()), "Smoothest needs two scored routes")

        // 60% covered: the score stands, from the covered miles.
        let most = skate("most", [(1.2, RouteQuality(poor: 1)), (0.8, nil)])
        let road = try XCTUnwrap(most.road)
        XCTAssertEqual(road.coverage, 0.6, accuracy: 0.001)
        XCTAssertEqual(road.roughMiles, 1.2, accuracy: 0.001, "Rough miles are the covered rough miles, not 2")
        XCTAssertEqual(road.advice(transit: false, distance: miles), "Rough pavement for 1.2 mi. Ride with care.")
        XCTAssertTrue(road.spoken(RouteQuality(poor: 1)).hasSuffix("60% poor pavement, 40% no street data."), road.spoken(RouteQuality(poor: 1)))
        let mix = RouteQuality(greenway: 0.5).percents(coverage: 0.6)
        XCTAssertEqual(mix.known.map(\.kind), [.greenway, .shared])
        XCTAssertEqual(mix.known.map(\.percent), [30, 30])
        XCTAssertEqual(mix.unknown, 40)
        XCTAssertEqual(RouteQuality(greenway: 0.5).percents(coverage: 1).unknown, 0)
        XCTAssertEqual(skate("full", [(2, RouteQuality(greenway: 1))]).road?.coverage, 1)
    }

    // MARK: Weather window (M8, then per option)

    /// M8 judged every option over the longest trip, so a 65-minute bus ending in snow ruled out a dry ten-minute
    /// skate. Each option now meets only its own weather; the plan-wide outlook stays for context.
    func testEachOptionMeetsItsOwnWeather() throws {
        // Dry now; from the next hour, freezing snow.
        let weather = hours { offset, hour in
            if offset >= 1 { hour.celsius = -1; hour.chance = 0.8; hour.snow = true } else if offset == 0 { hour.celsius = 5 }
        }
        let skateOnly = skate("skate", [(1, nil)])
        let walk = TransitMove(from: a, to: b, toward: "Station", miles: 0.2, minutes: 0, station: 1, walking: true)
        let stop = TransitStop(index: 0, id: "1", name: "Station", spot: b, accessible: true, bus: true)
        let ride = TransitRide(route: "B62", toward: "Somewhere", from: stop, to: stop, path: [b, a], scheduledWait: 30, scheduled: 35,
                               wait: 30, minutes: 35)
        let transit = TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride),
            .move(TransitMove(from: a, to: a, toward: "", miles: 0.1, minutes: 0, walking: true))], extraFares: 0))
        func plan(_ options: [TripOption]) -> TripPlan {
            var plan = TripPlan(detailed: options, compared: [], window: TripWindow(hours: weather, start: a, end: b, estimate: 600),
                                credit: nil, created: now, subwayExpired: false, busExpired: false)
            plan.update(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: now)
            return plan
        }
        XCTAssertEqual(plan([skateOnly]).context.weather?.road, .dry, "A ten-minute skate ends before the snow")
        let both = plan([skateOnly, transit])
        XCTAssertGreaterThan(transit.minutes, 60)
        XCTAssertEqual(both.context.weather?.road, .ice, "The plan's outlook still covers the longest trip")
        let skate = try XCTUnwrap(both.options.first { $0.id == "skate" }), bus = try XCTUnwrap(both.options.first { $0.id == "bus" })
        XCTAssertEqual(both.context(for: skate).weather?.road, .dry)
        XCTAssertEqual(both.context(for: bus).weather?.road, .ice, "The bus trip ends in freezing snow")
        XCTAssertEqual(both.best, "skate", "A dry skate isn't ruled out by snow it never meets")
        XCTAssertNil(both.banner(for: skate))
    }

    /// Rain at 00:30 isn't "later today" at 22:00, also on the night the clocks go back.
    func testLaterTodayEndsAtMidnightInNewYork() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for day in [DateComponents(year: 2026, month: 12, day: 16), DateComponents(year: 2026, month: 10, day: 31)] {
            var at = day
            at.hour = 22
            let ten = try XCTUnwrap(calendar.date(from: at))
            func rainy(_ offsets: Set<Int>) -> [WeatherHour] {
                (-2...6).map { WeatherHour(date: ten.addingTimeInterval(Double($0) * 3600), chance: offsets.contains($0) ? 0.7 : 0, celsius: 8) }
            }
            let end = ten.addingTimeInterval(600)
            XCTAssertNil(RideWeather.assess(rainy([2]), from: ten, to: end)?.later, "00:00 to 01:00 is tomorrow")
            XCTAssertEqual(RideWeather.assess(rainy([1]), from: ten, to: end)?.later, ten.addingTimeInterval(3600), "23:00 is today")
            // A trip that crosses midnight meets the rain after it.
            let late = ten.addingTimeInterval(7000)
            XCTAssertEqual(RideWeather.assess(rainy([2]), from: late, to: late.addingTimeInterval(1800))?.road, .rain(ten.addingTimeInterval(7200)))
        }
    }

    /// S10 across a daylight-saving change. New York's day is 23 hours on 8 March 2026 and 25 hours on 1 November 2026,
    /// so "later today" must end at the local midnight, not 24 hours after the day began. Forecast hours are absolute,
    /// so a ride through the repeated or skipped hour still meets the rain that falls during it.
    func testLaterTodayAndRainDuringTheRideAcrossADaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        func local(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute)))
        }
        func forecast(around start: Date, rain: Set<Int>) -> [WeatherHour] {
            let top = calendar.dateInterval(of: .hour, for: start)!.start
            return (-2...4).map { WeatherHour(date: top.addingTimeInterval(Double($0) * 3600), chance: rain.contains($0) ? 0.8 : 0, celsius: 8) }
        }
        for (month, day, hours) in [(3, 8, 23.0), (11, 1, 25.0)] {
            let start = try local(month, day, 21, 10), end = start.addingTimeInterval(1200)
            let midnight = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start)))
            XCTAssertEqual(midnight.timeIntervalSince(calendar.startOfDay(for: start)), hours * 3600, "\(month)/\(day)")
            // The forecast hour starting at 23:00 is today, the one at 00:00 is tomorrow.
            let eleven = try local(month, day, 23)
            XCTAssertEqual(midnight.timeIntervalSince(eleven), 3600)
            XCTAssertEqual(RideWeather.assess(forecast(around: start, rain: [2]), from: start, to: end)?.later, eleven,
                           "\(month)/\(day): rain at 23:00 is later today")
            XCTAssertNil(RideWeather.assess(forecast(around: start, rain: [3]), from: start, to: end)?.later,
                         "\(month)/\(day): rain at midnight is tomorrow")
        }
        // 1 November: 01:40 EDT, then the clocks go back. Forty minutes later it is 01:20 EST, in the hour that repeats.
        let repeated = try XCTUnwrap(calendar.date(from: DateComponents(timeZone: TimeZone(identifier: "America/New_York"), year: 2026,
                                                                         month: 11, day: 1, hour: 1, minute: 40)))
        XCTAssertTrue(calendar.timeZone.isDaylightSavingTime(for: repeated))
        let rainAt = repeated.addingTimeInterval(20 * 60)  // 01:00 EST
        let hours = forecast(around: repeated, rain: [1])
        XCTAssertEqual(hours.first { $0.rainLikely }?.date, rainAt)
        XCTAssertEqual(RideWeather.assess(hours, from: repeated, to: repeated.addingTimeInterval(40 * 60))?.road, .rain(rainAt))
        XCTAssertEqual(RideWeather.assess(hours, from: repeated, to: repeated.addingTimeInterval(15 * 60))?.road, .dry,
                       "A ride that ends before 01:00 EST stays dry")
        // 8 March: 01:50 EST, then 03:00 EDT. The rain from the next hour meets a 20-minute ride.
        let skipped = try local(3, 8, 1, 50)
        let spring = forecast(around: skipped, rain: [1])
        let next = try local(3, 8, 3)
        XCTAssertEqual(next.timeIntervalSince(skipped), 600, "02:00 doesn't exist")
        XCTAssertEqual(RideWeather.assess(spring, from: skipped, to: skipped.addingTimeInterval(1200))?.road, .rain(next))
    }

    /// A forecast that ends before the trip does can't call it dry.
    func testAShortForecastMakesNoDryClaim() {
        let short = (-2...0).map { WeatherHour(date: now.addingTimeInterval(Double($0) * 3600 - 60), celsius: 10) }
        XCTAssertEqual(RideWeather.assess(short, from: now, to: now.addingTimeInterval(1800))?.road, .dry)
        XCTAssertNil(RideWeather.assess(short, from: now, to: now.addingTimeInterval(7200)))
        XCTAssertNil(RideWeather.assess(hours { _, _ in }, from: now.addingTimeInterval(6 * 3600), to: now.addingTimeInterval(9 * 3600)),
                     "The forecast ends before this trip does")
    }

    // MARK: Debug launch arguments (S6)

    func testSampleAndOfflineTogetherHaveNoRoutesAndThePinnedClock() throws {
        let both = TripPlanner.forArguments(["-plan-sample", "-plan-offline"], now: now)
        XCTAssertTrue(both.routes is OfflineRoutes, "Offline takes the sample's routes away")
        XCTAssertTrue(both.forecast is NoForecast)
        XCTAssertFalse(TripPlanner.forArguments(["-plan-sample"], now: now).routes is OfflineRoutes)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let night = try XCTUnwrap(TripPlanner.pinnedTime("02:30", today: now))
        XCTAssertEqual(calendar.component(.hour, from: night), 2)
        XCTAssertEqual(calendar.component(.minute, from: night), 30)
        XCTAssertNil(TripPlanner.pinnedTime("25:00", today: now))
        XCTAssertNil(TripPlanner.pinnedTime("noon", today: now))
        let pinned = TripPlanner.forArguments(["-plan-clock", "13:00"], now: .now)
        XCTAssertEqual(calendar.component(.hour, from: pinned.now()), 13)
        XCTAssertLessThan(abs(TripPlanner.forArguments([], now: now).now().timeIntervalSinceNow), 1, "Unpinned, it's the real time")
    }

    func testSlowForecastGivesUpAndTriesTheNext() async throws {
        let forecast = BestForecast([Fixed(hours: [], delay: .seconds(30)), Fixed(hours: hours { _, _ in })], deadline: .milliseconds(200))
        let started = ContinuousClock.now
        let result = try await forecast.hours(at: a, around: now)
        XCTAssertEqual(result.0.count, 13)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testRainyPlanPrefersTransitAndWarns() async throws {
        let data = await PlanData.load()
        struct Routes: RouteSource {
            func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
                [PlannedRoute(path: [from, to], miles: from.miles(to: to) * 1.3, notices: [])]
            }
            func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.noRoute }
        }
        struct Rain: ForecastSource {
            func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
                let hours = (-6...6).map { WeatherHour(date: date.addingTimeInterval(Double($0) * 3600 - 60), chance: $0 >= 0 ? 0.8 : 0, celsius: 10) }
                return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com")!))
            }
        }
        let planner = TripPlanner(routes: Routes(), forecast: Rain(), live: NoLiveTimes())
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12)))
        let plan = try await planner.plan(from: Spot(lat: 40.7177, lon: -73.9571), to: Spot(lat: 40.7359, lon: -73.9911),
                                          rider: PlanRider(mode: 2), data: data, at: noon)
        XCTAssertNotEqual(plan.best, "skate")
        let skate = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        let banner = try XCTUnwrap(plan.banner(for: skate))
        XCTAssertTrue(banner.hasPrefix("Rain now. "), banner)
        XCTAssertTrue(banner.hasSuffix(" recommended."), banner)
    }
}
