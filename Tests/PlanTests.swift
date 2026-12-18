import UserNotifications
import XCTest
@testable import Coast

private let newYork = TimeZone(identifier: "America/New_York")!

final class PlanRangeTests: XCTestCase {
    private let setup = Setup(parts: Parts(mm: 105, teeth: 68))

    /// A clean ride whose full-range equivalent is `range` miles.
    private func ride(range: Double, spent: Int = 40, mode: Int, daysAgo: Int = 1) throws -> Ride {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [UInt8(mode)])
        let start = Date(timeIntervalSince1970: 1_790_000_000 - Double(daysAgo) * 86400)
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: setup, at: start))
        let miles = range * Double(spent) / 100
        ride.ticks += UInt32(setup.ticks(miles: miles).rounded())
        ride.remaining = ride.initial - spent
        ride.end = start.addingTimeInterval(miles / 12 * 3600)
        return ride
    }

    private func energy(_ rides: [Ride], modes: Int = 5, current: Int? = nil, chosen: ChosenRange? = nil) -> RangeModel {
        RangeModel(history: rides, source: "board/pack", setup: setup, modes: modes, current: current, model: .miniX, chosen: chosen)
    }

    func testRatedRangeMatchesTheOriginalFormula() {
        // With no rider weight, the decompiled table for one small pack.
        for (mode, miles) in [8.21, 7.12, 6.02, 4.93, 3.83].enumerated() {
            XCTAssertEqual(RangeModel.Boosted.miles(mode: mode, ratio: 1, pounds: 0), miles, accuracy: 0.01)
        }
        XCTAssertEqual(RangeModel.Boosted.ratio(capacity: 2_400_000, model: nil), 1)
        XCTAssertEqual(RangeModel.Boosted.ratio(capacity: 4_000_000, model: nil), 2)
        XCTAssertEqual(RangeModel.Boosted.ratio(capacity: 12, model: .miniX), 2, "Ignore an implausible reading")
        XCTAssertNil(RangeModel.Boosted.ratio(capacity: nil, model: .dual))
        let unknown = RangeModel(history: [], source: "", setup: setup, modes: 5)
        XCTAssertNil(unknown.range(mode: 2, charge: 100, reserve: 0)?.rated)
        XCTAssertLessThan(unknown.rates[2].miles, energy([]).rates[2].miles)
    }

    func testRidesPullTheRangeFromRatedToReal() throws {
        let rated = energy([]).rates[3].miles
        XCTAssertGreaterThan(rated, 8)
        let one = energy(try [ride(range: 6, mode: 3)]).rates[3]
        XCTAssertTrue(one.miles > 6 && one.miles < 7, "\(one.miles)")
        let many = energy(try (1...8).map { try ride(range: 6, mode: 3, daysAgo: $0) }).rates[3]
        XCTAssertEqual(many.miles, 6, accuracy: 0.25)
        XCTAssertLessThan(many.spread, one.spread)
        XCTAssertEqual(many.samples, 8)
    }

    func testOneOddRideAndShortRidesCountLess() throws {
        let steady = try (2...6).map { try ride(range: 6, mode: 3, daysAgo: $0) }
        let odd = energy(steady + [try ride(range: 18, mode: 3, daysAgo: 1)]).rates[3].miles
        XCTAssertLessThan(odd, 7.2)
        // v2: the odd ride can come first too. Reweighting against the final fit still holds it back.
        let first = energy([try ride(range: 18, mode: 3, daysAgo: 7)] + steady).rates[3].miles
        XCTAssertLessThan(first, 7.2)
        // Whole-number battery readings make a 10-point ride say less than a 60-point one.
        let short = energy([try ride(range: 3, spent: 10, mode: 3)]).rates[3].percentPerMile
        let long = energy([try ride(range: 3, spent: 60, mode: 3)]).rates[3].percentPerMile
        XCTAssertLessThan(short, long)
    }

    func testModesWithoutRidesScaleFromTheNearestModeWithMoreDoubt() throws {
        let rates = energy(try [ride(range: 6, mode: 4)]).rates
        XCTAssertEqual(rates[3].origin, .scaled(from: 4))
        XCTAssertGreaterThan(rates[3].miles, rates[4].miles)
        XCTAssertGreaterThan(rates[0].miles, rates[3].miles)
        XCTAssertGreaterThan(rates[3].spread, rates[4].spread)
        XCTAssertGreaterThan(rates[0].spread, rates[3].spread)
    }

    func testAChosenStartingRangeDescribesItsOwnMode() {
        let rates = energy([], current: 2, chosen: ChosenRange(miles: 5, mode: 4)).rates
        XCTAssertEqual(rates[4].miles, 5, accuracy: 0.001)
        XCTAssertEqual(rates[4].origin, .chosen)
        XCTAssertGreaterThan(rates[1].miles, 5)
        XCTAssertEqual(energy([], current: 4).rates[4].origin, .rated)
    }

    func testRangeAboveReserve() throws {
        let model = energy([])
        let range = try XCTUnwrap(model.range(mode: 2, charge: 60, reserve: 15))
        XCTAssertEqual(range.miles, range.full * 0.45, accuracy: 0.001)
        XCTAssertTrue(range.low < range.miles && range.miles < range.high)
        XCTAssertEqual(model.range(mode: 2, charge: 10, reserve: 15)?.miles, 0)
        XCTAssertLessThan(try XCTUnwrap(model.range(mode: 2, charge: 60, reserve: 15, celsius: 0)).miles, range.miles)
        XCTAssertNil(model.range(mode: 9, charge: 60, reserve: 15))
    }

    func testOnlyReportedModesAppear() {
        XCTAssertEqual(energy([], modes: 3).modeCount, 3)
        XCTAssertEqual(energy([], modes: 0).modeCount, 0)
        XCTAssertEqual(energy([], modes: 200).modeCount, 5)
        XCTAssertNil(energy([], modes: 3).usage(miles: 1, mode: 4, conditions: .init()))
    }

    func testRidesOnAPackThatNeverReportsStillCalibrate() throws {
        var unknown = try ride(range: 6, mode: 3)
        unknown.source = "board/—"
        let model = RangeModel(history: [unknown], source: "board/—", setup: setup, modes: 5, model: .miniX)
        XCTAssertEqual(model.rates[3].samples, 1)
        XCTAssertEqual(energy([unknown]).rates[3].origin, .rated, "A different pack's bucket stays separate")
    }

    func testRatedAndCoastRangeShareChargeAndReserve() throws {
        let fresh = try XCTUnwrap(energy([]).range(mode: 3, charge: 65, reserve: 15))
        XCTAssertEqual(try XCTUnwrap(fresh.ratedLeft), try XCTUnwrap(fresh.rated) * 0.5, accuracy: 0.001)
        let learned = try XCTUnwrap(energy(try (1...8).map { try ride(range: 6, mode: 3, daysAgo: $0) }).range(mode: 3, charge: 65, reserve: 15))
        XCTAssertEqual(learned.miles, 3, accuracy: 0.2, "Half a pack at 6 mi a charge")
        XCTAssertEqual(learned.ratedLeft, fresh.ratedLeft, "Rated never moves with rides")
        XCTAssertEqual(learned.rides, 8)
    }

    func testInterruptedRidesAndOtherSetupsDoNotTrain() throws {
        var interrupted = try ride(range: 3, mode: 4)
        interrupted.interrupted = true
        var mixed = try ride(range: 3, mode: 4)
        mixed.clean = false
        var other = try ride(range: 3, mode: 4)
        other.setup = Setup(parts: Parts(mm: 85, teeth: 68))
        XCTAssertEqual(energy([interrupted, mixed]).rates[4].origin, .rated)
        // v2: another wheel setup shares what it learned through the physics prior, with its own offset.
        let caguama = other.setup
        other.ticks = other.startTicks + UInt32(caguama.ticks(miles: 3 * 0.4).rounded())
        let shared = energy([other]).rates[4]
        XCTAssertEqual(shared.origin, .otherSetups)
        let rated = energy([]).rates[4].miles
        XCTAssertLessThan(shared.miles, rated)
        // The same 3-mile-a-charge evidence moves these wheels less when it came from other wheels.
        let ratedThere = RangeModel(history: [], source: "board/pack", setup: caguama, modes: 5, model: .miniX).rates[4].miles
        let same = energy([try ride(range: 3, mode: 4)]).rates[4].miles
        XCTAssertLessThan(log(rated / shared.miles) / log(ratedThere / 3), log(rated / same) / log(rated / 3),
                          "A ride on these wheels counts more")
    }

    func testDoubtGrowsWithScatter() throws {
        func spread(_ ranges: [Double]) throws -> Double {
            energy(try ranges.enumerated().map { try ride(range: $1, mode: 3, daysAgo: $0 + 1) }).rates[3].spread
        }
        XCTAssertGreaterThan(try spread([5, 8, 5, 8, 5, 8]), try spread([6.5, 6.5, 6.5, 6.5, 6.5, 6.5]))
    }

    func testColdHeadwindAndHillsCostBattery() throws {
        let model = energy([], current: 2)
        func percent(_ conditions: TripConditions) throws -> Double {
            try XCTUnwrap(model.usage(miles: 3, mode: 2, conditions: conditions)).percent
        }
        let normal = try percent(.init())
        XCTAssertGreaterThan(try percent(.init(celsius: 0)), normal)
        XCTAssertEqual(try percent(.init(celsius: 30)), normal)
        let headwind = try percent(.init(headwindMPH: 16)) / normal
        XCTAssertTrue((1.25...1.5).contains(headwind), "\(headwind)")
        XCTAssertLessThan(try percent(.init(headwindMPH: -10)), normal)
        XCTAssertGreaterThan(try percent(.init(climb: 120)), normal)
        // Ordinary hills are already part of the learned figure, and downhill is never a bonus.
        XCTAssertEqual(try percent(.init(climb: 20, descent: 20)), normal)
        XCTAssertEqual(try percent(.init(descent: 200)), normal)
        XCTAssertEqual(RangeModel.coldLoss(-60), 0.25)
    }

    func testArrivalStates() {
        let usage = TripUsage(percent: 30, spread: 0.1)
        XCTAssertEqual(Arrival(charge: 80, usage: usage, reserve: 15).reach, .ok)
        XCTAssertEqual(Arrival(charge: 47, usage: usage, reserve: 15).reach, .tight)
        XCTAssertEqual(Arrival(charge: 40, usage: usage, reserve: 15).reach, .short)
        let empty = Arrival(charge: 10, usage: usage, reserve: 0)
        XCTAssertEqual(empty.reach, .short)
        XCTAssertEqual([empty.low, empty.middle, empty.high], [0, 0, 0])
        let ok = Arrival(charge: 80, usage: usage, reserve: 15)
        XCTAssertTrue(ok.low < ok.middle && ok.middle < ok.high)
        XCTAssertTrue((2...5).contains(ok.margin), "\(ok.margin)")
    }

    func testRoundTripSwapsHillsAndWind() throws {
        let model = energy([], current: 2)
        let plan = ModePlan.all(model, miles: 2, conditions: .init(climb: 0, descent: 150, headwindMPH: -15), charge: 90, reserve: 15)[2]
        let out = 90 - plan.oneWay.middle, back = plan.oneWay.middle - plan.roundTrip.middle
        XCTAssertGreaterThan(back, out + 5)
    }

    func testEstimateTightensWithRides() throws {
        func margin(_ rides: [Ride]) throws -> Int {
            try XCTUnwrap(ModePlan.all(energy(rides), miles: 2.5, conditions: .init(), charge: 80, reserve: 15)[2].oneWay.margin)
        }
        let rides = try (1...8).map { try ride(range: 9.5, mode: 2, daysAgo: $0) }
        let first = try margin([]), later = try margin(rides)
        XCTAssertLessThanOrEqual(first, 9)
        XCTAssertLessThanOrEqual(later, 5)
        XCTAssertLessThan(later, first)
    }

    func testShortTripsAddUpToALearnedRate() throws {
        let short = try (1...4).map { try ride(range: 6, spent: 4, mode: 3, daysAgo: $0) }
        XCTAssertFalse(short[0].eligible)
        XCTAssertEqual(RangeModel.samples(Array(short.prefix(2))), [])
        let samples = RangeModel.samples(short)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].spent, 12)
        XCTAssertEqual(samples[0].rate, 100 / 6, accuracy: 0.2)
        XCTAssertEqual(energy(short).rates[3].origin, .rides(3))
    }

    func testPastMissesSetTheBand() throws {
        var model = energy([])
        func spread() throws -> Double { try XCTUnwrap(model.usage(miles: 2, mode: 2, conditions: .init())).spread }
        let assumed = try spread()
        model.misses = [0.02, -0.03]
        XCTAssertEqual(try spread(), assumed, "Two trips prove nothing")
        model.misses = Array(repeating: 0.03, count: 8)
        XCTAssertLessThan(try spread(), assumed)
        model.misses = Array(repeating: 0.45, count: 8)
        XCTAssertGreaterThan(try spread(), assumed)
    }

    func testPromiseUpdatesDuringTheRideAndIsCheckedAfter() throws {
        // Promised 20 points over 2 miles. This ride uses 15 a mile.
        var ride = try ride(range: 100 / 15, spent: 15, mode: 2)
        let promise = TripPromise(start: ride.start, miles: 2, mode: 2, usage: .init(percent: 20, spread: 0.23), minutes: 9)
        let live = promise.arrival(ride, reserve: 15)
        XCTAssertLessThan(live.middle, ride.remaining - 10, "Worse than promised")
        XCTAssertGreaterThan(live.middle, ride.remaining - 16)
        XCTAssertNil(promise.check([ride]), "Stopped halfway")
        ride.ticks += ride.ticks - ride.startTicks
        ride.remaining -= 15
        XCTAssertEqual(Double(promise.arrival(ride, reserve: 15).middle), Double(ride.remaining), accuracy: 1)
        let check = try XCTUnwrap(promise.check([ride]))
        XCTAssertEqual(check.miss, log(1.5), accuracy: 0.03)
        ride.mode = 4
        XCTAssertNil(promise.check([ride]))
        XCTAssertNil(TripCheck.typicalError([check, check]))
        XCTAssertTrue((10...11).contains(TripCheck.typicalError([check, check, check]) ?? 0))
    }

    func testSkateTimeDependsOnModeStreetsAndRider() throws {
        let pace = SkatePace(factor: setup.factor)
        func minutes(_ mode: Int, greenway: Double = 0) -> Double { pace.minutes(miles: 2, quality: .init(greenway: greenway), mode: mode) }
        XCTAssertGreaterThan(minutes(0), minutes(2))
        XCTAssertGreaterThan(minutes(2), minutes(4))
        XCTAssertGreaterThan(minutes(2), minutes(2, greenway: 1))
        XCTAssertTrue((10...15).contains(pace.mph(mode: 2)), "\(pace.mph(mode: 2))")
        // The helper rides average 12 mph.
        let learned = SkatePace(history: try (1...8).map { try ride(range: 8, mode: 4, daysAgo: $0) }, source: "board/pack", setup: setup)
        XCTAssertEqual(learned.rides, 8)
        XCTAssertEqual(learned.mph(mode: 4), 12, accuracy: 0.6)
        var paused = try ride(range: 8, mode: 4)
        paused.end = paused.start.addingTimeInterval(paused.duration * 4)
        XCTAssertEqual(SkatePace(history: [paused], source: "board/pack", setup: setup).scale, 1)
    }

    private func modes(_ reaches: [(Reach, Reach)]) -> [ModePlan] {
        func arrival(_ reach: Reach) -> Arrival {
            switch reach {
            case .ok: Arrival(charge: 90, usage: .init(percent: 10, spread: 0.1), reserve: 15)
            case .tight: Arrival(charge: 40, usage: .init(percent: 24, spread: 0.3), reserve: 15)
            case .short: Arrival(charge: 20, usage: .init(percent: 40, spread: 0.1), reserve: 15)
            }
        }
        return reaches.enumerated().map { ModePlan(mode: $0.offset, oneWay: arrival($0.element.0), roundTrip: arrival($0.element.1), usage: .init(percent: 1, spread: 0)) }
    }

    func testModeAdvice() {
        let eco = modes([(.ok, .ok), (.ok, .ok), (.ok, .short), (.tight, .short), (.short, .short)])
        XCTAssertEqual(ModePlan.advice(eco, current: 4), "Hyper won’t make it. Use Expert.")
        XCTAssertEqual(ModePlan.advice(eco, current: 3), "Pro is tight. Use Expert.")
        XCTAssertEqual(ModePlan.advice(eco, current: 1), "Round trip OK in Eco. One way only in Expert.")
        XCTAssertEqual(ModePlan.pick(eco, current: 4)?.mode, 2)
        XCTAssertEqual(ModePlan.pick(eco, current: 0)?.mode, 0)
        XCTAssertEqual(ModePlan.advice(modes([(.ok, .ok), (.ok, .ok), (.ok, .ok)]), current: 2), "Round trip OK in every mode.")
        XCTAssertEqual(ModePlan.advice(modes([(.ok, .short)]), current: 0), "One way only. Charge before heading back.")
        XCTAssertEqual(ModePlan.advice(modes([(.short, .short)]), current: 0), "Not enough battery in any mode.")
        XCTAssertEqual(ModePlan.advice(modes([(.tight, .short), (.short, .short)]), current: 1), "Tight, even in Beginner.")
        XCTAssertNil(ModePlan.advice([], current: 1))
    }

    func testNewestValidChargeWins() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let old = ChargeReading(percent: 90, date: now.addingTimeInterval(-9000))
        let new = ChargeReading(percent: 40, date: now.addingTimeInterval(-60))
        XCTAssertEqual(ChargeReading.latest([old, nil, new], at: now), new)
        XCTAssertEqual(ChargeReading.latest([old, .init(percent: 50, date: now.addingTimeInterval(999))], at: now), old)
        XCTAssertNil(ChargeReading.latest([.init(percent: 255, date: now), nil], at: now))
        XCTAssertFalse(new.isCurrent(at: now))
    }

    // S22: a two-mode board has Beginner and Expert, numbers 0 and 2. The model keeps three slots, but Eco isn't offered.
    func testTwoModeBoardIsOfferedOnlyItsModes() throws {
        let move = TransitMove(from: Spot(lat: 40.70, lon: -74), to: Spot(lat: 40.75, lon: -74), toward: "", miles: 4, minutes: 0)
        let trip = TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
        let rider = PlanRider(charge: .init(percent: 55, date: .now), reserve: 15, mode: 2, modes: [0, 2],
                              energy: energy([], modes: 3, current: 2))
        for preview in [nil, 1] {
            let timed = trip.timed(rider, mode: preview, live: LiveTransit(), at: .now)
            XCTAssertEqual(timed.modes.map(\.mode), [0, 2])
            XCTAssertNotEqual(timed.battery?.mode, 1)
        }
        XCTAssertFalse(ModePlan.advice(trip.timed(rider, mode: nil, live: LiveTransit(), at: .now).modes, current: 2)?.contains("Eco") ?? false)
        var unknown = rider
        unknown.modes = nil
        XCTAssertEqual(trip.timed(unknown, mode: nil, live: LiveTransit(), at: .now).modes.count, 3, "Unknown boards keep every slot")
    }
}

/// The National Weather Service's three answers, without the network.
private final class WeatherAnswers: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var paths: [String] = []
    static var asked: [String] { lock.withLock { paths } }
    private static let bodies = [
        "/points/40.71,-73.97": #"{"properties":{"forecastHourly":"https://api.weather.gov/gridpoints/OKX/35,36/forecast/hourly","observationStations":"https://api.weather.gov/gridpoints/OKX/35,36/stations"}}"#,
        "/gridpoints/OKX/35,36/forecast/hourly": #"{"properties":{"periods":[{"startTime":"2026-12-16T22:00:00-05:00","temperature":41,"temperatureUnit":"F"}]}}"#,
        "/gridpoints/OKX/35,36/stations": #"{"features":[]}"#,
    ]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path() ?? ""
        Self.lock.withLock { Self.paths.append(path) }
        let body = Self.bodies[path]
        let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                       headerFields: ["Cache-Control": "public, max-age=3600"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data((body ?? "").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class PlanWeatherTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private func hours(_ change: (Int, inout WeatherHour) -> Void) -> [WeatherHour] {
        (-6...6).map { offset in
            var hour = WeatherHour(date: start.addingTimeInterval(Double(offset) * 3600), celsius: 15)
            change(offset, &hour)
            return hour
        }
    }
    private func assess(_ hours: [WeatherHour]) -> RideWeather? {
        RideWeather.assess(hours, from: start, to: start.addingTimeInterval(1800))
    }

    func testDryAndMissingForecast() {
        XCTAssertEqual(assess(hours { _, _ in })?.road, .dry)
        XCTAssertNil(assess([]))
        XCTAssertNil(assess([WeatherHour(date: start.addingTimeInterval(-9000))]))
        XCTAssertNil(assess([WeatherHour(date: start.addingTimeInterval(60))]))
    }

    func testRainDuringAndAfterTheRide() {
        XCTAssertEqual(assess(hours { if $0 == 0 { $1.chance = 0.6 } })?.road, .rain(start))
        let later = assess(hours { if $0 == 2 { $1.chance = 0.6 } })
        XCTAssertEqual(later?.road, .dry)
        XCTAssertEqual(later?.later, start.addingTimeInterval(7200))
        XCTAssertEqual(assess(hours { if $0 == 0 { $1.chance = 0.2; $1.millimeters = 0.3 } })?.road, .dry)
    }

    func testStreetsStayWetThenDry() {
        XCTAssertEqual(assess(hours { if $0 == -2 { $1.millimeters = 2 } })?.road, .wet)
        XCTAssertEqual(assess(hours { if $0 == -5 { $1.millimeters = 2 } })?.road, .dry)
    }

    func testFreezingAfterRainMeansIce() {
        XCTAssertEqual(assess(hours { $1.celsius = 0; if $0 == -5 { $1.millimeters = 1 } })?.road, .ice)
        XCTAssertEqual(assess(hours { _, hour in hour.celsius = 0 })?.road, .dry)
    }

    func testNationalWeatherParsing() throws {
        let forecast = Data("""
        {"properties":{"periods":[{"startTime":"2026-12-16T22:00:00-05:00","temperature":41,"temperatureUnit":"F","windSpeed":"5 to 12 mph",
        "windDirection":"NW","shortForecast":"Rain","probabilityOfPrecipitation":{"value":70}},
        {"startTime":"2026-12-16T23:00:00-05:00","temperature":40,"temperatureUnit":"F","windSpeed":null,"windDirection":"","probabilityOfPrecipitation":{"value":null}}]}}
        """.utf8)
        let hours = try NationalWeather.forecast(forecast)
        XCTAssertEqual(hours.count, 2)
        XCTAssertEqual(try XCTUnwrap(hours[0].celsius), 5, accuracy: 0.01)
        XCTAssertEqual(hours[0].windMPH, 12)
        XCTAssertEqual(hours[0].windFrom, 315)
        XCTAssertTrue(hours[0].rainLikely)
        XCTAssertFalse(hours[1].rainLikely)
        let past = try NationalWeather.past(Data("""
        {"features":[{"properties":{"timestamp":"2026-12-16T20:51:00+00:00","textDescription":"Light Rain","temperature":{"value":4.4}}},
        {"properties":{"timestamp":"2026-12-16T19:51:00+00:00","textDescription":"Mostly Cloudy","temperature":{"value":null}}},
        {"properties":{"timestamp":"2026-12-16T18:51:00+00:00","textDescription":"Light Snow"}}]}
        """.utf8))
        XCTAssertEqual(past.map(\.isWet), [true, false, true])
        XCTAssertEqual(past.map(\.snow), [false, false, true])
        XCTAssertEqual(past.map(\.celsius), [4.4, nil, nil], "A report without a temperature has none, not a guess")
        XCTAssertThrowsError(try NationalWeather.forecast(Data("{}".utf8)))
    }

    /// Release 20 L3: weather requests carry the rounded start, so no copy of them is kept on disk.
    func testWeatherRequestsLeaveNothingInAURLCache() async throws {
        let configuration = NationalWeather.session.configuration
        XCTAssertNil(configuration.urlCache, "No cache, in memory or on disk")
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        // The forecast still loads through a session like it.
        configuration.protocolClasses = [WeatherAnswers.self]
        let (hours, credit) = try await NationalWeather(session: URLSession(configuration: configuration))
            .hours(at: Spot(lat: 40.7146, lon: -73.9681), around: .now)
        XCTAssertEqual(hours.count, 1)
        XCTAssertEqual(credit.name, "National Weather Service")
        XCTAssertEqual(WeatherAnswers.asked.first, "/points/40.71,-73.97")
    }

    // S26: a low chance of snow at freezing is still ice, as on the Apple Weather path.
    func testNationalWeatherSnowMeansIce() throws {
        let hours = try NationalWeather.forecast(Data("""
        {"properties":{"periods":[{"startTime":"2026-12-16T22:00:00-05:00","temperature":30,"temperatureUnit":"F","windSpeed":"5 mph",
        "windDirection":"N","shortForecast":"Chance Snow","probabilityOfPrecipitation":{"value":30}},
        {"startTime":"2026-12-16T23:00:00-05:00","temperature":30,"temperatureUnit":"F","windSpeed":"5 mph","windDirection":"N",
        "shortForecast":"Mostly Cloudy","probabilityOfPrecipitation":{"value":10}}]}}
        """.utf8))
        XCTAssertEqual(hours.map(\.snow), [true, false])
        XCTAssertFalse(hours[0].rainLikely, "30% alone doesn't reach the rain rule")
        let start = hours[0].date.addingTimeInterval(600)
        let weather = try XCTUnwrap(RideWeather.assess(hours, from: start, to: start.addingTimeInterval(1200)))
        XCTAssertEqual(weather.road, .ice)
        let skate = TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(TransitMove(
            from: Spot(lat: 40.70, lon: -74), to: Spot(lat: 40.72, lon: -74), toward: "", miles: 1, minutes: 0))], extraFares: 0))
        XCTAssertNil(TripScore.cost(skate.timed(PlanRider(mode: 2), mode: nil, live: LiveTransit(), at: start), .init(weather: weather)))
    }

    private struct Source: ForecastSource {
        let name: String?
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
            guard let name else { throw URLError(.userAuthenticationRequired) }
            return ([WeatherHour(date: date)], WeatherCredit(name: name, page: URL(string: "https://example.com")!))
        }
    }

    func testForecastFallsBack() async throws {
        let spot = Spot(lat: 40.7, lon: -74)
        let credit = try await BestForecast([Source(name: nil), Source(name: "B")]).hours(at: spot, around: start).1
        XCTAssertEqual(credit.name, "B")
        do {
            _ = try await BestForecast([Source(name: nil)]).hours(at: spot, around: start)
            XCTFail("Expected an error")
        } catch {}
    }

    func testHeadwindSign() throws {
        let weather = try XCTUnwrap(assess(hours { $1.windMPH = 10; $1.windFrom = 0 }))
        XCTAssertEqual(weather.headwind(bearing: 0), 10, accuracy: 0.001)
        XCTAssertEqual(weather.headwind(bearing: 180), -10, accuracy: 0.001)
    }

    func testSunInNewYork() throws {
        // 16 December 2026: sunrise 7:13 AM, sunset 4:30 PM Eastern.
        let spot = Spot(lat: 40.7128, lon: -74.006)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12)))
        let sun = try XCTUnwrap(Daylight.sun(on: noon, at: spot))
        let rise = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 7, minute: 13)))
        let set = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 16, minute: 30)))
        XCTAssertEqual(sun.rise.timeIntervalSince(rise), 0, accuracy: 180)
        XCTAssertEqual(sun.set.timeIntervalSince(set), 0, accuracy: 180)
        for hour in [0, 6, 18, 23] { XCTAssertTrue(Daylight.isDark(calendar.date(bySettingHour: hour, minute: 0, second: 0, of: noon)!, at: spot), "\(hour)") }
        for hour in [8, 12, 16] { XCTAssertFalse(Daylight.isDark(calendar.date(bySettingHour: hour, minute: 0, second: 0, of: noon)!, at: spot), "\(hour)") }
    }
}

final class PlanStreetTests: XCTestCase {
    func testPolylineDecoding() {
        // Google’s published example.
        XCTAssertEqual(Spot.decode("_p~iF~ps|U_ulLnnqC_mqNvxq`@"),
                       [Spot(lat: 38.5, lon: -120.2), Spot(lat: 40.7, lon: -120.95), Spot(lat: 43.252, lon: -126.453)])
        XCTAssertEqual(Spot.decode(""), [])
        XCTAssertEqual(Spot.decode("\u{1}"), [])
    }

    func testOnlyParallelLanesCount() throws {
        let avenue = [Spot(lat: 40.70, lon: -74), Spot(lat: 40.72, lon: -74)]
        let map = StreetMap(lines: [.protected: [avenue]])
        let along = try XCTUnwrap(map.quality(of: [Spot(lat: 40.705, lon: -74), Spot(lat: 40.715, lon: -74)]))
        XCTAssertEqual(along.protected, 1, accuracy: 0.01)
        XCTAssertEqual(along.greenway, 0)
        let across = try XCTUnwrap(map.quality(of: [Spot(lat: 40.71, lon: -74.01), Spot(lat: 40.71, lon: -73.99)]))
        XCTAssertEqual(across.protected, 0)
        XCTAssertNil(map.quality(of: []))
    }
}

/// These run against the bundled data, so a bad rebuild fails here.
final class PlanBundleTests: XCTestCase {
    private func data() async throws -> PlanData {
        let data = await PlanData.load()
        XCTAssertNotNil(data.streets)
        XCTAssertNotNil(data.terrain)
        XCTAssertNotNil(data.transit)
        return data
    }
    private func date(_ day: Int, _ hour: Int, month: Int = 12, year: Int = 2026) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        return try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
    }
    private let bedford = Spot(lat: 40.7177, lon: -73.9571), unionSquare = Spot(lat: 40.7359, lon: -73.9911)

    func testTerrain() async throws {
        let loaded = try await data()
        let terrain = try XCTUnwrap(loaded.terrain)
        // Compared with USGS point queries: 73 m, 35 m.
        XCTAssertEqual(terrain.elevation(at: Spot(lat: 40.8617, lon: -73.9330)) ?? 0, 73, accuracy: 12)
        XCTAssertEqual(terrain.elevation(at: Spot(lat: 40.7850, lon: -73.9690)) ?? 0, 35, accuracy: 6)
        XCTAssertNil(terrain.elevation(at: Spot(lat: 40.7135, lon: -73.9720)), "East River")
        XCTAssertNil(terrain.elevation(at: Spot(lat: 34, lon: -118)))
        XCTAssertLessThan(try XCTUnwrap(terrain.climb(along: [bedford, Spot(lat: 42, lon: -73)])).covered, TripPlanner.knownHills,
                          "Mostly past the elevation data")
        let bridge = try XCTUnwrap(terrain.climb(along: [Spot(lat: 40.7105, lon: -73.9635), Spot(lat: 40.7148, lon: -73.9759), Spot(lat: 40.7180, lon: -73.9868)]))
        XCTAssertGreaterThan(bridge.up, 20)
        XCTAssertLessThan(bridge.up, 60)
    }

    func testBridgePathIsProtected() async throws {
        let streets = try await data().streets
        let quality = streets?.quality(of: [Spot(lat: 40.7138, lon: -73.9727), Spot(lat: 40.7158, lon: -73.9790)])
        XCTAssertGreaterThan(quality?.protected ?? 0, 0.8)
    }

    private struct FakeRoutes: RouteSource {
        var failure: PlanFailure?
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            if let failure { throw failure }
            return [PlannedRoute(path: [from, to], miles: from.miles(to: to) * 1.3, notices: [])]
        }
        func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date {
            if let failure { throw failure }
            return leaving.addingTimeInterval(30 * 60)
        }
    }
    private struct FakeForecast: ForecastSource {
        var change: (@Sendable (inout WeatherHour) -> Void)?
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
            guard let change else { throw URLError(.userAuthenticationRequired) }
            let hours = (-6...6).map { offset in
                var hour = WeatherHour(date: date.addingTimeInterval(Double(offset) * 3600 - 60), celsius: 18)
                change(&hour)
                return hour
            }
            return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com/b")!))
        }
    }
    private func rider(_ percent: Int?) -> PlanRider {
        PlanRider(charge: percent.map { ChargeReading(percent: $0, date: .now) }, reserve: 15, mode: 4,
                  energy: RangeModel(history: [], source: "", setup: Setup(parts: Parts(mm: 105, teeth: 68)), modes: 5, current: 4, model: .miniX))
    }
    private func plan(_ percent: Int?, weather: (@Sendable (inout WeatherHour) -> Void)? = { _ in }, failure: PlanFailure? = nil,
                      from: Spot? = nil, to: Spot? = nil, at time: Date? = nil, on loaded: PlanData? = nil) async throws -> TripPlan {
        let data = if let loaded { loaded } else { try await self.data() }
        let planner = TripPlanner(routes: FakeRoutes(failure: failure), forecast: FakeForecast(change: weather), live: NoLiveTimes())
        return try await planner.plan(from: from ?? bedford, to: to ?? unionSquare, rider: rider(percent), data: data,
                                      at: time ?? date(16, 12))
    }

    func testPlanAcrossConditions() async throws {
        // Prospect Heights to Red Hook, where no train runs nearby.
        let sunny = try await plan(95, from: Spot(lat: 40.6743, lon: -73.9701), to: Spot(lat: 40.6726, lon: -74.0045))
        XCTAssertEqual(sunny.best, "skate")
        XCTAssertEqual(sunny.options[0].modes.count, 5)
        XCTAssertNotNil(sunny.context.weather)

        let rain = try await plan(95, weather: { $0.chance = 0.9; $0.millimeters = 2 })
        XCTAssertNotEqual(rain.best, "skate")
        XCTAssertEqual(rain.reason, "Keeps you out of the rain.")

        let ice = try await plan(95, weather: { $0.celsius = -3; $0.millimeters = 1 })
        XCTAssertEqual(ice.options.first?.skateMiles, 0)
        XCTAssertEqual(ice.reason, "Streets may be icy. Don’t skate.")
    }

    func testLowBatteryFallsBackToTransit() async throws {
        let low = try await plan(22)
        XCTAssertNotEqual(low.best, "skate")
        XCTAssertTrue(low.options.first?.battery?.oneWay.reach != .short)
        XCTAssertEqual(low.options.first { $0.kind == .skate }?.battery?.oneWay.reach, .short)
        // The skate stays visible, last, so the rider can see why.
        XCTAssertEqual(low.options.last?.kind, .skate)
    }

    func testMissingInputsStillPlan() async throws {
        let unknown = try await plan(nil, weather: nil)
        XCTAssertNil(unknown.context.weather)
        XCTAssertTrue(unknown.options.allSatisfy { $0.modes.isEmpty && $0.battery == nil })
        XCTAssertFalse(unknown.options.isEmpty)
        // With Apple Maps down, the bundled subway schedule still works.
        let offline = try await plan(80, weather: nil, failure: .offline)
        XCTAssertTrue(offline.options.allSatisfy { !$0.rides.isEmpty || $0.kind == .apple })
        // Apple's card stays, without a time, so Maps is still one tap away.
        XCTAssertEqual(offline.options.first { $0.kind == .apple }?.timeKnown, false)
        XCTAssertFalse(offline.options.isEmpty)
    }

    func testOutsideNewYork() async throws {
        let start = Spot(lat: 41.30, lon: -72.92), end = Spot(lat: 41.32, lon: -72.93)
        let away = try await plan(95, from: start, to: end)
        XCTAssertFalse(away.options.contains { !$0.rides.isEmpty })
        XCTAssertNil(away.options.first { $0.kind == .skate }?.quality)
        // Offline, Coast has nothing of its own here, but transit is worth a look, so Apple's row stays, tappable and
        // without minutes, instead of an error (S21 §3.7.2, testETAFailureNeverClearsThePlan).
        let offline = try await plan(95, failure: .offline, from: start, to: end)
        XCTAssertEqual(offline.options.map(\.kind), [.apple])
        XCTAssertEqual(offline.options.first?.timeKnown, false)
        XCTAssertNil(offline.best)
        XCTAssertEqual(offline.notes["apple"], TransitPair.noCoastTransit)
        do {
            _ = try await plan(95, failure: .offline, from: start, to: Spot(lat: 41.302, lon: -72.921))
            XCTFail("Too close for transit, so nothing to show")
        } catch { XCTAssertEqual(PlanFailure(error), .offline) }
        let far = try await plan(95, to: Spot(lat: 42.36, lon: -71.06))
        XCTAssertFalse(far.options.contains { $0.kind == .skate })
    }

    func testPreviewingAModeChangesTimeAndBatteryOnly() async throws {
        var plan = try await plan(95, from: Spot(lat: 40.6743, lon: -73.9701), to: Spot(lat: 40.6726, lon: -74.0045))
        let hyper = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertEqual(hyper.battery?.mode, 4)
        plan.update(rider(95), mode: 0, live: LiveTransit(), at: plan.updated)
        let beginner = try XCTUnwrap(plan.options.first { $0.kind == .skate })
        XCTAssertEqual(beginner.battery?.mode, 0)
        XCTAssertGreaterThan(beginner.minutes, hyper.minutes)
        XCTAssertGreaterThan(try XCTUnwrap(beginner.battery).oneWay.middle, try XCTUnwrap(hyper.battery).oneWay.middle)
        XCTAssertEqual(beginner.skateMiles, hyper.skateMiles)
    }

    func testExpiredTimetableIsReported() async throws {
        let expired = try await plan(95, at: date(1, 12, month: 7, year: 2027), on: PlanData.load(at: date(1, 12, month: 7, year: 2027)))
        XCTAssertFalse(expired.options.isEmpty)
        XCTAssertFalse(expired.options.contains { !$0.rides.isEmpty })
        XCTAssertTrue(expired.options.contains { $0.kind == .apple })
    }
}

final class PlanScoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)
    private let a = Spot(lat: 40.70, lon: -74), b = Spot(lat: 40.72, lon: -74)
    private let rider = PlanRider(mode: 2)

    private func move(_ miles: Double, walking: Bool = false, quality: RouteQuality? = nil) -> TransitStep {
        .move(TransitMove(from: a, to: b, toward: "X", miles: miles, minutes: 0, walking: walking, quality: quality))
    }
    private func stop(_ id: String, bus: Bool = false) -> TransitStop {
        TransitStop(index: 0, id: id, name: "Stop " + id, spot: a, accessible: true, bus: bus)
    }
    private func ride(_ route: String, _ from: String, _ to: String, wait: Double = 4, minutes: Double = 10, bus: Bool = false) -> TransitStep {
        .ride(TransitRide(route: route, toward: "End", from: stop(from, bus: bus), to: stop(to, bus: bus), path: [a, b],
                          scheduledWait: wait, scheduled: minutes, wait: wait, minutes: minutes))
    }
    private func option(_ id: String, _ steps: [TransitStep], live: LiveTransit = LiveTransit(), fares: Int = 0) -> TripOption {
        TripOption(id: id, kind: id == "skate" ? .skate : .transit, draft: Itinerary(steps: steps, extraFares: fares))
            .timed(rider, mode: nil, live: live, at: now)
    }
    private func train(_ route: String, _ calls: [(String, Double)]) -> LiveTrain {
        LiveTrain(route: route, calls: calls.map { .init(stop: $0.0, arrives: now + $0.1 * 60, departs: now + $0.1 * 60) })
    }
    private func live(_ name: String, _ trains: [LiveTrain], age: Double = 10) -> LiveTransit {
        var live = LiveTransit()
        live.set(SubwayFeed(updated: now - age, trains: trains), for: name)
        return live
    }

    func testRoughStreetsAndNightCountAgainstSkating() throws {
        let good = try XCTUnwrap(TripScore.cost(option("skate", [move(3, quality: .init(protectedLane: 1))]), .init()))
        let bad = try XCTUnwrap(TripScore.cost(option("skate", [move(3, quality: .init(poor: 0.5))]), .init()))
        XCTAssertGreaterThan(bad, good)
        XCTAssertGreaterThan(try XCTUnwrap(TripScore.cost(option("skate", [move(3)]), .init(dark: true))),
                             try XCTUnwrap(TripScore.cost(option("skate", [move(3)]), .init())))
    }

    func testIceRemovesSkating() {
        let ice = RideWeather(road: .ice, later: nil, celsius: -2, windMPH: 0, windFrom: 0)
        XCTAssertNil(TripScore.cost(option("skate", [move(1)]), .init(weather: ice)))
        XCTAssertNotNil(TripScore.cost(option("walk", [move(0.2, walking: true), ride("L", "A", "B")]), .init(weather: ice)))
    }

    func testSkatingInsteadOfAChangeIsExplained() throws {
        let usual = option("usual", [move(0.1), ride("L", "A", "B"), move(0), ride("6", "B", "C", wait: 5, minutes: 9), move(0.1)])
        let quick = option("quick", [move(0.1), ride("L", "A", "B"), move(0.8)])
        let saved = Int(usual.minutes - quick.minutes)
        XCTAssertGreaterThanOrEqual(saved, 5)
        XCTAssertEqual(TripScore.shortcut(quick, among: [usual, quick]), "Skip the 6. Skate from Stop B and save \(saved) min.")
        XCTAssertEqual(TripScore.reason(quick, among: [usual, quick], .init()), TripScore.shortcut(quick, among: [usual, quick]))
        XCTAssertEqual(TripScore.ranked([usual, quick], .init()).first?.id, "quick")
        XCTAssertNil(TripScore.shortcut(usual, among: [usual, quick]))
        let far = option("far", [move(0.1), ride("L", "A", "B"), move(4)])
        XCTAssertNil(TripScore.shortcut(far, among: [usual, far]), "No gain, so no claim")
    }

    /// A live train the timetable can't match has no known sign, so the step names the stop to get off
    /// rather than the planned ride's terminal.
    func testAnUnmatchedLiveTrainNamesTheExitNotTheOldSign() throws {
        let trip = option("q", [move(1), ride("Q", "A", "B")], live: live("gtfs-nqrw", [train("Q", [("A", 9), ("B", 20)])]))
        let ride = try XCTUnwrap(trip.rides.first)
        XCTAssertEqual(ride.source, .live)
        XCTAssertEqual(ride.toward, "")
        XCTAssertTrue(PlanStep.board(ride, now: now).hasPrefix("Board the Q to Stop B at Stop A"), PlanStep.board(ride, now: now))
    }

    func testLiveTimesPickTheTrainTheRiderCanCatch() throws {
        // Arrives at the platform about 5 minutes from now.
        let steps = [move(1), ride("Q", "A", "B")]
        let feed = live("gtfs-nqrw", [train("Q", [("A", 2), ("B", 8)]), train("Q", [("A", 9), ("B", 20)]),
                                      train("N", [("A", 10), ("B", 16)]), train("Q", [("B", 6), ("A", 12)])])
        let trip = option("q", steps, live: feed)
        XCTAssertEqual(trip.rides[0].route, "N", "Another line gets there first")
        XCTAssertEqual(trip.rides[0].departs, now + 600)
        XCTAssertEqual(trip.minutes, 16, accuracy: 0.01)
        XCTAssertTrue(trip.isLive)
        XCTAssertEqual(trip.draft.rides[0].route, "Q")
        XCTAssertEqual(option("q", steps, live: live("gtfs-nqrw", [train("Q", [("A", 30), ("B", 40)])])).leaveBy(from: now).map { $0 > now }, true)
    }

    // S27: a swapped-in express keeps its own stop count, and the local's terminal isn't claimed for it.
    // Delta audit R1: the stops ridden are the timetable's calls. The path is shape geometry, so without calls the
    // number is unknown and nothing shows one.
    func testSwappedTrainUsesItsOwnStops() throws {
        var timetabled = TransitRide(route: "Q", toward: "Coney Island", from: stop("A"), to: stop("D"),
                                     path: (0..<200).map { _ in a }, scheduledWait: 4, scheduled: 12, wait: 4, minutes: 12)
        XCTAssertNil(timetabled.stops, "200 shape points are not 199 stops")
        XCTAssertNil(timetabled.stopCount)
        timetabled.calls = ["A", "B", "C", "D"].enumerated().map {
            StopCall(stop: $1, name: "Stop " + $1, spot: a, arrives: now + Double($0) * 180, departs: now + Double($0) * 180)
        }
        XCTAssertEqual(timetabled.stopCount, "3 stops")
        let local = TransitStep.ride(timetabled)
        let steps = [move(1), local]
        let express = option("q", steps, live: live("gtfs-nqrw", [train("Q", [("A", 9), ("B", 12), ("C", 15), ("D", 20)]),
                                                                  train("N", [("Z", 5), ("A", 10), ("D", 16)])]))
        XCTAssertEqual(express.rides[0].route, "N")
        XCTAssertTrue(express.rides[0].swapped)
        XCTAssertEqual(express.rides[0].stops, 1)
        let same = option("q", steps, live: live("gtfs-nqrw", [train("Q", [("A", 9), ("B", 12), ("C", 15), ("D", 20)])]))
        XCTAssertFalse(same.rides[0].swapped)
        XCTAssertEqual(same.rides[0].stops, 3)
        XCTAssertEqual(option("q", steps).rides[0].stops, 3, "Schedule only")
    }

    func testStoppedLinesDropOutAndOldFeedsAreIgnored() {
        let steps = [move(0.5), ride("L", "A", "B")]
        let stopped = option("l", steps, live: live("gtfs-l", [train("L", [("B", 5), ("A", 12)])]))
        XCTAssertFalse(stopped.running)
        XCTAssertNil(TripScore.cost(stopped, .init()))
        let stale = option("l", steps, live: live("gtfs-l", [], age: 900))
        XCTAssertTrue(stale.running)
        XCTAssertFalse(stale.isLive)
        let gone = option("l", steps, live: live("gtfs-l", [train("L", [("A", 1), ("B", 5)])]))
        XCTAssertTrue(gone.running, "The next train may not be listed yet")
    }

    func testStaleBusVisitsFallBackToTheSchedule() {
        let steps = [move(0.5), ride("B61", "308214", "308215", bus: true)]
        let scheduled = option("bus", steps, live: LiveTransit()).rides[0].departs
        var feed = LiveTransit()
        // Bus Time lists the exit among the bus's onward calls, so it vouches for the trip (delta audit R1).
        let visits = [LiveBus(line: "B61", to: "X", at: (now + 720).timeIntervalSince1970, onward: [.init(stop: "308215")])]
        feed.set(visits, stop: "308214", fetched: now - 60)
        XCTAssertEqual(option("bus", steps, live: feed).rides[0].departs, now + 720)
        feed.set(visits, stop: "308214", fetched: now - 600)
        XCTAssertEqual(option("bus", steps, live: feed).rides[0].departs, scheduled, "Ten-minute-old visits are not live")
        XCTAssertNotEqual(scheduled, now + 720)
    }

    func testBusTimesAndAlerts() {
        var feed = LiveTransit()
        // Each B61 lists the exit among its onward calls, so it vouches for the trip (delta audit R1).
        let exit: [LiveBus.Onward] = [.init(stop: "308215")]
        feed.set([LiveBus(line: "B61", to: "X", at: (now + 60).timeIntervalSince1970, onward: exit),
                  LiveBus(line: "B63", to: "X", at: (now + 300).timeIntervalSince1970),
                  LiveBus(line: "B61", to: "X", at: (now + 720).timeIntervalSince1970, onward: exit)], stop: "308214", fetched: now)
        let steps = [move(0.5), ride("B61", "308214", "308215", bus: true)]
        let trip = option("bus", steps, live: feed)
        XCTAssertEqual(trip.rides[0].departs, now + 720)
        XCTAssertEqual(trip.minutes, 22, accuracy: 0.01)
        feed.set([], stop: "308214", fetched: now)
        XCTAssertTrue(option("bus", steps, live: feed).running)
        feed.alerts = [ServiceAlert(routes: ["6X"], header: "6 trains are delayed", kind: "Delays")]
        XCTAssertEqual(option("six", [ride("6", "A", "B")], live: feed).alert?.header, "6 trains are delayed")
        XCTAssertNil(option("l", [ride("L", "A", "B")], live: feed).alert)
    }

    func testFeedDecoding() throws {
        func field(_ number: Int, _ body: [UInt8]) -> [UInt8] { [UInt8(number << 3 | 2), UInt8(body.count)] + body }
        func number(_ number: Int, _ value: Int) -> [UInt8] {
            var value = value, bytes = [UInt8(number << 3)]
            while value > 127 { bytes.append(UInt8(value & 127 | 128)); value >>= 7 }
            return bytes + [UInt8(value)]
        }
        let time = Int(now.timeIntervalSince1970)
        let call = { (stop: String, at: Int) in field(2, field(2, number(2, at)) + field(3, number(2, at + 30)) + field(4, Array(stop.utf8))) }
        let skipped = field(2, field(4, Array("L07N".utf8)) + number(5, 1))
        let trip = field(3, field(1, field(1, Array("093150_L..N".utf8)) + field(5, Array("L".utf8))) + call("L08N", time + 60) + skipped + call("L06N", time + 300))
        let bytes = field(1, number(3, time)) + field(2, field(1, [49]) + trip)
        let feed = try XCTUnwrap(SubwayFeed(Data(bytes)))
        XCTAssertEqual(feed.updated, now)
        XCTAssertEqual(feed.trains.count, 1)
        XCTAssertEqual(feed.trains[0].calls.map(\.stop), ["L08", "L06"])
        XCTAssertEqual(feed.trains[0].calls.map(\.direction), ["N", "N"], "The platform says which way the train runs")
        XCTAssertEqual(feed.trains[0].trip, "093150_L..N")
        XCTAssertEqual(feed.trains[0].calls[0].departs, now + 90)
        for length in 0..<bytes.count { _ = SubwayFeed(Data(bytes.prefix(length))) }
        XCTAssertNil(SubwayFeed(Data([255, 255, 255])))
        XCTAssertNil(SubwayFeed(Data("<html>".utf8)))
    }
}

/// What the planner copies from the board session. Nothing here touches a radio.
@MainActor
final class PlanRiderTests: XCTestCase {
    private func store() throws -> UserDefaults {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return store
    }

    // S22: offline, the saved record says how many modes the board has.
    func testOfflineTwoModeBoardOffersBeginnerAndExpert() throws {
        let store = try store(), id = UUID()
        store.set(id.uuidString, forKey: "paired")
        let session = BoardSession(defaults: store)
        XCTAssertNil(PlanRider(session, saved: nil).modes, "Unknown before the board is ever read")
        var board = Snapshot.demo
        board.ingest(.modeCount, [2])
        session.prefs.controllerRecords[id.uuidString] = try XCTUnwrap(ControllerRecord(board))
        let rider = PlanRider(session, saved: nil)
        XCTAssertEqual(rider.modes, [0, 2])
        XCTAssertEqual(rider.energy?.modeCount, 3)

        let model = PlanModel(defaults: store)
        var five = rider
        five.modes = [0, 1, 2]
        model.update(five)
        model.preview(1)
        XCTAssertEqual(model.preview, 1)
        model.update(rider)
        XCTAssertNil(model.preview, "A preview of a mode the board lacks is dropped")
        model.update(five)
        model.preview(1)
        model.replan(rider)
        XCTAssertNil(model.preview, "Also when the view plans with the new rider first")
    }

    // S23: the session's last reading is newer than the planner's own saved level, so it wins, with its age.
    func testNewerSessionReadingBeatsAnOlderPlanCharge() throws {
        let store = try store(), id = UUID()
        store.set(id.uuidString, forKey: "paired")
        let read = Date.now.addingTimeInterval(-120)
        store.set(try JSONEncoder().encode(LastReading(board: id, battery: 25, miles: nil, date: read)), forKey: "lastReading")
        let session = BoardSession(defaults: store)
        let charge = try XCTUnwrap(PlanRider(session, saved: ChargeReading(percent: 90, date: .now.addingTimeInterval(-86400))).charge)
        XCTAssertEqual(charge.percent, 25)
        XCTAssertEqual(charge.date.timeIntervalSince1970, read.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertFalse(charge.isCurrent(at: .now), "Shown with its age")
        let typed = ChargeReading(percent: 60, date: .now, manual: true)
        XCTAssertEqual(PlanRider(session, saved: typed).charge, typed, "A newer typed level still wins")
    }
}

/// Planning and search races, with routes that wait until the test lets them through.
@MainActor
final class PlanModelTests: XCTestCase {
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
    private struct GatedRoutes: RouteSource {
        let gate: Gate
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            await gate.pass()
            return [PlannedRoute(path: [from, to], miles: from.miles(to: to) * 1.3, notices: [])]
        }
    }
    private struct NoForecast: ForecastSource {
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) { throw URLError(.notConnectedToInternet) }
    }

    // Outside New York, so no subway search runs.
    private let home = Spot(lat: 41.30, lon: -72.92), first = Spot(lat: 41.32, lon: -72.93), second = Spot(lat: 41.33, lon: -72.95)

    private func model(_ gate: Gate) throws -> PlanModel {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return PlanModel(planner: TripPlanner(routes: GatedRoutes(gate: gate), forecast: NoForecast(), live: NoLiveTimes()), defaults: store)
    }

    /// What PlanView does: plan when the phase becomes `.planning`.
    private func act(_ model: PlanModel, _ change: () -> Void) {
        let before = model.phase
        change()
        if model.phase == .planning, before != .planning { model.replan(model.rider) }
    }

    private func settle(_ done: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(20)
        while !done(), Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(done(), "Timed out")
    }

    /// Answers one timetable refresh with a newly activated timetable, then nothing new.
    private actor Timetables {
        private(set) var asked = 0
        func refresh() -> Bool {
            asked += 1
            return asked == 1
        }
    }

    /// A timetable activated while Plan is open plans the trip again on it. The refresh
    /// is asked for whatever the live source, here none.
    func testANewTimetablePlansTheOpenTripAgain() async throws {
        let gate = Gate(), timetables = Timetables()
        await gate.release()
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        var planner = TripPlanner(routes: GatedRoutes(gate: gate), forecast: NoForecast(), live: NoLiveTimes())
        planner.timetables = { await timetables.refresh() }
        let model = PlanModel(planner: planner, defaults: store)
        act(model) { model.start(from: PlanPlace(name: "Home", spot: home)) }
        act(model) { model.go(to: PlanPlace(name: "First", spot: first)) }
        try await settle { model.phase == .ready }
        let made = try XCTUnwrap(model.plan?.created)

        await model.load()
        let asked = await timetables.asked
        XCTAssertEqual(asked, 1, "Asked with no live relay")
        try await settle { model.phase == .ready && (model.plan?.created ?? made) > made }
        XCTAssertEqual(model.destination?.name, "First", "The same trip, on the new timetable")
        let again = try XCTUnwrap(model.plan?.created)
        await model.load()
        XCTAssertEqual(model.plan?.created, again, "Nothing new, no new plan")
    }

    /// Without a refresh hook the planner fetches nothing: tests and samples stay off the network.
    func testAPlannerFetchesNoTimetableUnlessAsked() async {
        let fetched = await TripPlanner(routes: GatedRoutes(gate: Gate()), forecast: NoForecast(), live: NoLiveTimes()).timetables()
        XCTAssertFalse(fetched)
    }

    // S24: a new destination while the last one is still planning shows the new route, never the old one.
    func testNewDestinationMidPlanReplacesTheOldRoute() async throws {
        let gate = Gate(), model = try model(gate)
        act(model) { model.start(from: PlanPlace(name: "Home", spot: home)) }
        act(model) { model.go(to: PlanPlace(name: "First", spot: first)) }
        XCTAssertEqual(model.phase, .planning)
        act(model) { model.go(to: PlanPlace(name: "Second", spot: second)) }
        await gate.release()
        try await settle { model.phase != .planning }
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.destination?.name, "Second")
        XCTAssertEqual(model.option?.paths.first?.spots.last, second)
    }

    // S24: a new start mid-plan, too.
    func testNewStartMidPlanReplacesTheOldRoute() async throws {
        let gate = Gate(), model = try model(gate)
        act(model) { model.start(from: PlanPlace(name: "Home", spot: home)) }
        act(model) { model.go(to: PlanPlace(name: "Second", spot: second)) }
        act(model) { model.start(from: PlanPlace(name: "First", spot: first)) }
        await gate.release()
        try await settle { model.phase != .planning }
        XCTAssertEqual(model.option?.paths.first?.spots.first, first)
    }

    // S25: cancelling while a result is looked up drops it. Nothing locates, plans or clears newer text.
    func testCancelledSearchNeitherLocatesNorPlans() async throws {
        let gate = Gate(), model = try model(gate)
        var answers = 0, looked = false
        model.choose(asStart: false, find: {
            await gate.pass()
            looked = true
            return PlanPlace(name: "First", spot: self.first)
        }, done: { _ in answers += 1 })
        XCTAssertTrue(model.resolving)
        model.close()
        XCTAssertFalse(model.resolving)
        await gate.release()
        try await settle { looked }
        XCTAssertEqual(answers, 0)
        XCTAssertNil(model.destination)
        XCTAssertEqual(model.phase, .empty)
        XCTAssertEqual(model.locator.state, .idle)
    }

    func testFoundSearchResultPlans() async throws {
        let gate = Gate(), model = try model(gate)
        act(model) { model.start(from: PlanPlace(name: "Home", spot: home)) }
        var problems: [String?] = []
        model.choose(asStart: false, find: { PlanPlace(name: "First", spot: self.first) }, done: { problems.append($0) })
        try await settle { !model.resolving }
        XCTAssertEqual(problems, [nil])
        XCTAssertEqual(model.destination?.name, "First")
        XCTAssertEqual(model.phase, .planning)
        model.choose(asStart: false, find: { nil }, done: { problems.append($0) })
        try await settle { !model.resolving }
        XCTAssertEqual(problems, [nil, "No results."])
    }
}

/// Weather is judged where the rider is outside, from the timed moves, and the plan keeps one way of each kind.
final class PlanExposureTests: XCTestCase {
    private let a = Spot(lat: 40.70, lon: -74), b = Spot(lat: 40.72, lon: -74)
    private let rider = PlanRider(mode: 2)

    private func skate(_ miles: Double) -> TransitStep { .move(TransitMove(from: a, to: b, toward: "X", miles: miles, minutes: 0)) }
    private func walk(_ miles: Double) -> TransitStep { .move(TransitMove(from: a, to: b, toward: "X", miles: miles, minutes: 0, walking: true)) }
    private func stop(_ id: String) -> TransitStop { TransitStop(index: 0, id: id, name: "Stop " + id, spot: a, accessible: true, bus: false) }
    private func ride(_ route: String, _ from: String, _ to: String, wait: Double = 3, minutes: Double = 10) -> TransitStep {
        .ride(TransitRide(route: route, toward: "End", from: stop(from), to: stop(to), path: [a, b],
                          scheduledWait: wait, scheduled: minutes, wait: wait, minutes: minutes))
    }
    private func option(_ id: String, _ steps: [TransitStep], live: LiveTransit = LiveTransit(), at now: Date) -> TripOption {
        TripOption(id: id, kind: id == "skate" ? .skate : .transit, draft: Itinerary(steps: steps, extraFares: 0))
            .timed(rider, mode: nil, live: live, at: now)
    }

    /// Hourly forecast from 6 hours before `now` to 8 after, on the hour, with rain likely in the hours starting at `rain`.
    private func hours(around now: Date, rain: [Date]) -> [WeatherHour] {
        let top = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
        return (-6...8).map { offset in
            let date = top + Double(offset) * 3600
            return rain.contains(date) ? WeatherHour(date: date, chance: 0.9, millimeters: 2, celsius: 10) : WeatherHour(date: date, celsius: 10)
        }
    }

    private func road(_ option: TripOption, _ hours: [WeatherHour], at now: Date) -> RideWeather.Road? {
        TripWindow(hours: hours, start: a, end: b, estimate: 600).context(for: option, at: now).weather?.road
    }

    private func hour(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    /// A long ride under the only wet hour: the street legs before and after are dry, so it's wet streets, not rain.
    func testRainOnlyWhileRidingIsWetStreetsAfter() throws {
        let now = hour("2026-12-20T06:50:00Z")
        let trip = option("transit", [walk(0.1), ride("L", "A", "B", wait: 3, minutes: 70), skate(1)], at: now)
        let rain = hour("2026-12-20T07:00:00Z")
        XCTAssertFalse(trip.outside.contains { $0.intersects(DateInterval(start: rain, duration: 3600)) }, "Outside only before and after")
        let hours = hours(around: now, rain: [rain])
        XCTAssertEqual(road(trip, hours, at: now), .wet, "Rain fell while riding: the streets after are wet")
        let verdict = TripScore.judge(trip, TripWindow(hours: hours, start: a, end: b, estimate: 600).context(for: trip, at: now))
        XCTAssertFalse(verdict.penalties.keys.contains { if case .rain = $0 { true } else { false } }, "No rain cost")
    }

    /// A ride on a run from the timetable, leaving at `departs`.
    private func timetabled(departs: Date) -> TransitStep {
        var ride = TransitRide(route: "L", toward: "End", from: stop("A"), to: stop("B"), path: [a, b],
                               scheduledWait: 3, scheduled: 10, wait: 3, minutes: 10)
        ride.scheduledDeparts = departs
        ride.scheduledArrives = departs + 10 * 60
        return .ride(ride)
    }

    /// Re-timed at the rider's own pace, the timetable's run is checked again: still caught, the wait is the run's
    /// own; missed, the way claims no exact arrival or departure. No frequency is made up from one wait (delta audit R1).
    func testTheTimetableRunIsCheckedAgainWhenTheTripIsRetimed() throws {
        let now = hour("2026-12-20T15:00:00Z")
        func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        let skated = option("transit", [skate(1)], at: now).minutes
        let leaves = now + (skated + 6) * 60
        let caught = option("transit", [skate(1), timetabled(departs: leaves)], at: now)
        XCTAssertEqual(caught.minutes, skated + 6 + 10, accuracy: 0.01, "The run's own wait, not the router's guess")
        XCTAssertEqual(PlanView.arrival(caught, at: now), "Arrive \(time(leaves + 10 * 60))")
        XCTAssertEqual(OptionCard.firstRide(caught, selected: false, updated: now), "L leaves Stop A at \(time(leaves)), timetable")

        let missed = option("transit", [skate(1), timetabled(departs: now + (skated - 1) * 60)], at: now)
        XCTAssertNil(PlanView.arrival(missed, at: now), "The planned run is gone: no exact arrival")
        XCTAssertEqual(OptionCard.firstRide(missed, selected: false, updated: now), "L from Stop A")
        let unknown = option("transit", [skate(1), ride("L", "A", "B")], at: now)
        XCTAssertEqual(OptionCard.firstRide(unknown, selected: false, updated: now), "L from Stop A", "No run, no frequency")
    }

    /// Arriving before the rain starts is dry, with the rain kept for the way home.
    func testRainAfterAnEarlyArrivalIsNoRain() throws {
        let now = hour("2026-12-20T07:52:00Z")
        let trip = option("skate", [skate(1)], at: now)
        XCTAssertLessThan(trip.minutes, 8)
        let rain = hour("2026-12-20T08:00:00Z")
        let weather = TripWindow(hours: hours(around: now, rain: [rain]), start: a, end: b, estimate: 900).context(for: trip, at: now).weather
        XCTAssertEqual(weather?.road, .dry, "There before it rains")
        XCTAssertEqual(weather?.later, rain)
    }

    /// Across midnight the hours run on; on the night the clocks go back, the second 1 AM is its own hour.
    func testExposureAcrossMidnightAndTheClockChange() throws {
        // 11:50 PM in New York, skating past midnight into rain.
        let late = hour("2026-12-20T04:50:00Z")
        let trip = option("skate", [skate(3)], at: late)
        XCTAssertGreaterThan(late + trip.minutes * 60, hour("2026-12-20T05:00:00Z"))
        XCTAssertEqual(road(trip, hours(around: late, rain: [hour("2026-12-20T05:00:00Z")]), at: late), .rain(hour("2026-12-20T05:00:00Z")))
        let after = TripWindow(hours: hours(around: late, rain: [hour("2026-12-20T06:00:00Z")]), start: a, end: b, estimate: 600)
            .context(for: trip, at: late).weather
        XCTAssertEqual(after?.road, .dry)
        XCTAssertEqual(after?.later, hour("2026-12-20T06:00:00Z"), "Rain at 1 AM is tonight's, for the way home")

        // 1:20 AM EDT on November 1, 2026. The ride runs through the clock change; rain falls in the second 1 AM (EST).
        let fallBack = hour("2026-11-01T05:20:00Z")
        let night = option("transit", [skate(1), ride("L", "A", "B", wait: 3, minutes: 100), skate(1)], at: fallBack)
        let repeated = hour("2026-11-01T06:00:00Z")
        XCTAssertEqual(TransitMap.calendar.component(.hour, from: repeated), 1, "The second 1 AM")
        XCTAssertFalse(night.outside.contains { $0.intersects(DateInterval(start: repeated, duration: 3600)) })
        XCTAssertEqual(road(night, hours(around: fallBack, rain: [repeated]), at: fallBack), .wet)
        XCTAssertEqual(road(night, hours(around: fallBack, rain: [hour("2026-11-01T05:00:00Z")]), at: fallBack), .rain(fallBack),
                       "The first 1 AM is the rain at the start")
    }

    /// A late connection moves the last leg: on time it is dry before the rain; delayed, the rain falls during the
    /// wait and the leg after has wet streets; delayed further, it skates in the rain.
    func testADelayedTransferMovesTheLastLeg() throws {
        let now = hour("2026-12-20T07:40:00Z"), rain = hour("2026-12-20T09:00:00Z")
        let steps = [skate(0.3), ride("L", "A", "B"), ride("6", "B", "C"), skate(1)]
        func feed(_ six: Double) -> LiveTransit {
            func train(_ route: String, _ calls: [(String, Double)]) -> LiveTrain {
                LiveTrain(route: route, calls: calls.map { .init(stop: $0.0, arrives: now + $0.1 * 60, departs: now + $0.1 * 60) })
            }
            var live = LiveTransit()
            live.set(SubwayFeed(updated: now - 10, trains: [train("L", [("A", 5), ("B", 15)])]), for: "gtfs-l")
            live.set(SubwayFeed(updated: now - 10, trains: [train("6", [("B", six), ("C", six + 10)])]), for: "gtfs")
            return live
        }
        let hours = hours(around: now, rain: [rain])
        let onTime = option("transit", steps, live: feed(20), at: now)
        XCTAssertEqual(onTime.rides.last?.departs, now + 20 * 60)
        let onTimeWeather = TripWindow(hours: hours, start: a, end: b, estimate: 600).context(for: onTime, at: now).weather
        XCTAssertEqual(onTimeWeather?.road, .dry)
        XCTAssertEqual(onTimeWeather?.later, rain)
        let waited = option("transit", steps, live: feed(150), at: now)
        XCTAssertEqual(waited.rides.last?.departs, now + 150 * 60)
        XCTAssertEqual(road(waited, hours, at: now), .wet, "It rained during the wait at B")
        let late = option("transit", steps, live: feed(85), at: now)
        XCTAssertEqual(road(late, hours, at: now), .rain(try XCTUnwrap(late.outside.last).start), "The last leg is in the rain")
    }

    // MARK: Distinct ways

    private func plan(_ options: [TripOption], at now: Date, weather: [WeatherHour] = []) -> TripPlan {
        var plan = TripPlan(detailed: options, compared: [], window: TripWindow(hours: weather, start: a, end: b, estimate: 600),
                            credit: nil, created: now, subwayExpired: false, busExpired: false)
        plan.update(rider, mode: nil, live: LiveTransit(), at: now)
        return plan
    }

    private func draft(_ id: String, _ steps: [TransitStep]) -> TripOption {
        TripOption(id: id, kind: id == "skate" ? .skate : .transit, draft: Itinerary(steps: steps, extraFares: 0))
    }

    /// The same lines with a change at another station are a different way; skating to the same lines is another
    /// kind of way. Neither is dropped as a repeat of the walking one.
    func testRepeatedLinesWithDifferentTransfersStay() throws {
        let now = hour("2026-12-20T17:00:00Z")
        let walkLG = draft("walk/L/G", [walk(0.2), ride("L", "A", "B"), ride("G", "B", "C"), walk(0.1)])
        let otherChange = draft("walk/L/G/D", [walk(0.2), ride("L", "A", "D", minutes: 12), ride("G", "D", "C"), walk(0.1)])
        let skateLG = draft("skate/L/G", [skate(0.5), ride("L", "A", "B", wait: 6), ride("G", "B", "C"), walk(0.1)])
        let shown = plan([walkLG, otherChange, skateLG], at: now).options.map(\.id)
        XCTAssertTrue(shown.contains("walk/L/G/D"), "Another transfer is another way: \(shown)")
        XCTAssertTrue(shown.contains("skate/L/G"), "The skate-and-ride way keeps its place: \(shown)")
        XCTAssertEqual(TripScore.family(skateLG), "mixed")
    }

    /// Before streets are asked for, one way of each kind is kept even when another kind fills the top four.
    func testTheShortlistKeepsOneOfEachKind() throws {
        let now = hour("2026-12-20T17:00:00Z")
        let subways = (0..<5).map { option("walk/\($0)", [walk(0.1), ride("L", "A", "B\($0)", minutes: 10 + Double($0))], at: now) }
        let bus = option("walk/bus", [walk(0.1), .ride(TransitRide(route: "B62", toward: "End", from: TransitStop(index: 0, id: "X", name: "X", spot: a, accessible: true, bus: true),
                                                                    to: TransitStop(index: 0, id: "Y", name: "Y", spot: b, accessible: true, bus: true), path: [a, b],
                                                                    scheduledWait: 5, scheduled: 30, wait: 5, minutes: 30))], at: now)
        let ranked = TripScore.ranked(subways + [bus], TripContext())
        XCTAssertEqual(ranked.last?.id, "walk/bus")
        let shortlist = TripScore.shortlist(ranked, count: 4)
        XCTAssertEqual(shortlist.count, 4)
        XCTAssertTrue(shortlist.contains { $0.id == "walk/bus" }, "The bus is kept: \(shortlist.map(\.id))")
        XCTAssertEqual(shortlist.map(\.id), ranked.map(\.id).filter { Set(shortlist.map(\.id)).contains($0) }, "In rank order")
    }

    /// Icy streets block every way with skating. Nothing blocked is recommended and no other kind is made up.
    func testWithEveryWayBlockedNothingIsInvented() throws {
        let now = hour("2026-12-20T17:00:00Z")
        let icy = (-6...6).map { WeatherHour(date: now + Double($0) * 3600 - 60, millimeters: 1, celsius: -3) }
        let plan = plan([draft("skate", [skate(2)]), draft("skate/L", [skate(1), ride("L", "A", "B")])], at: now, weather: icy)
        XCTAssertNil(plan.best)
        XCTAssertNil(plan.recommended)
        XCTAssertEqual(plan.options.map(\.id), ["skate"], "Only the skate, kept to say why")
        XCTAssertTrue(plan.isBlocked(try XCTUnwrap(plan.options.first)))
        XCTAssertFalse(plan.options.contains { $0.kind == .walk || $0.kind == .apple }, "No walk or Apple card is made up")
    }
}

/// Plan timing and step text on lane A's timetable fixtures.
final class PlanScheduleTests: XCTestCase {
    typealias F = TransitFixtures
    typealias W = TimetableWriter
    private let sunday: Int32 = 20261220
    private let rider = PlanRider(mode: 2)
    private let bryantPark = Spot(lat: 40.7536, lon: -73.9832)

    private func lMap() throws -> TransitMap { try F.laneA(["l-supplement"], at: F.at(sunday, "01:35")) }

    /// The router's L from Bedford Av to 14 St-Union Sq, reached by a walk of `walk` minutes, as a plan's transit way.
    private func lTrip(_ map: TransitMap, walk minutes: Double, at now: Date) throws -> TripOption {
        var query = TransitQuery(from: F.bedford, to: try F.spot(map, "L03"), date: now, skating: false, hops: false, mph: 3, reach: 0.4)
        query.maxRides = 1
        let ride = try XCTUnwrap(map.find(query)?.rides.first)
        let access = TransitMove(from: F.bedford, to: ride.from.spot, toward: "Bedford Av", miles: minutes / 60 * TransitOptions.walkingMPH,
                                 minutes: minutes, walking: true)
        return TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [.move(access), .ride(ride)], extraFares: 0))
    }

    /// A live northbound L at Bedford, `late` seconds behind the timetable, in lane A's trip-key form.
    private func train(_ bedford: String, late: Double = 60) -> LiveTrain {
        let leaves = F.at(sunday, bedford) + late
        return LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: leaves, departs: leaves), .init(stop: "L03", arrives: leaves + 540, departs: leaves + 540)],
                         trip: "AFA23GEN-L047-Sunday-00_\(F.key(W.seconds(bedford) - 1860, "N"))21R", start: "20261220")
    }

    /// Two buses on one line serve both stops and end at different places. A slower walk moves the ride to
    /// the second bus, so the step names that bus's sign, and with no sign known it names the stop to get off.
    func testANewRunBringsItsOwnSign() throws {
        let now = Date(timeIntervalSince1970: 1_797_440_400)
        let from = TransitStop(index: 0, id: "B1", name: "Bedford Av", spot: Spot(lat: 40.7177, lon: -73.9571), accessible: true, bus: true)
        let to = TransitStop(index: 1, id: "B2", name: "Grand St", spot: Spot(lat: 40.7110, lon: -73.9500), accessible: true, bus: true)
        func bus(_ minutes: Double, toward: String) -> RideDeparture {
            RideDeparture(departs: now + minutes * 60, arrives: now + (minutes + 8) * 60, source: .scheduled, route: "B62", toward: toward,
                          run: nil, calls: [], fetched: nil)
        }
        let live = LiveTransit(schedule: FixedSchedule([bus(3, toward: "Downtown Brooklyn"), bus(9, toward: "Long Island City"), bus(15, toward: "")]))
        let ride = TransitRide(route: "B62", toward: "Downtown Brooklyn", from: from, to: to, path: [from.spot, to.spot],
                               scheduledWait: 3, scheduled: 8, wait: 3, minutes: 8)
        func board(walking minutes: Double) throws -> String {
            let walk = TransitMove(from: from.spot, to: from.spot, toward: "Bedford Av", miles: minutes / 60 * 3, minutes: minutes, walking: true)
            let option = TripOption(id: "walk/B62", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride)], extraFares: 0))
            return PlanStep.board(try XCTUnwrap(option.timed(rider, mode: nil, live: live, at: now).rides.first), now: now)
        }
        let first = try board(walking: 2), second = try board(walking: 6), unsigned = try board(walking: 12)
        XCTAssertTrue(first.hasPrefix("Board the B62 toward Downtown Brooklyn at Bedford Av"), first)
        XCTAssertTrue(second.hasPrefix("Board the B62 toward Long Island City at Bedford Av"), second)
        XCTAssertTrue(unsigned.hasPrefix("Board the B62 to Grand St at Bedford Av"), unsigned)
    }

    func testSlowerStreetLegCatchesTheNextRun() throws {
        let map = try lMap(), live = LiveTransit(schedule: map), start = F.at(sunday, "01:35")
        let first = try XCTUnwrap(try lTrip(map, walk: 2, at: start).timed(rider, mode: nil, live: live, at: start).rides.first)
        let caught = try XCTUnwrap(first.scheduledDeparts)
        // Leave so that a 2 minute walk reaches the platform 2 minutes before that run.
        let now = start + (first.wait - 2) * 60
        let quick = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: live, at: now)
        XCTAssertEqual(quick.rides.first?.scheduledDeparts, caught)
        // Apple's street route makes the walk 4 minutes longer: that run has gone, so the ride takes the next one.
        let slower = try lTrip(map, walk: 6, at: now).timed(rider, mode: nil, live: live, at: now)
        let ride = try XCTUnwrap(slower.rides.first)
        XCTAssertEqual(ride.scheduledDeparts, caught + 12 * 60, "The next scheduled run, 12 minutes later")
        XCTAssertNil(ride.departs, "A timetable time is never a live one")
        XCTAssertEqual(ride.source, .scheduled)
        XCTAssertEqual(ride.wait, 10, accuracy: 0.01)
        XCTAssertEqual(slower.minutes - quick.minutes, 12, accuracy: 0.01, "4 more minutes of walking cost the 12 minute gap")
    }

    func testScheduledTimesNeverLightTheLiveBadge() throws {
        let map = try lMap(), now = F.at(sunday, "01:35")
        let scheduled = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: LiveTransit(schedule: map), at: now)
        let ride = try XCTUnwrap(scheduled.rides.first)
        XCTAssertNotNil(ride.scheduledDeparts)
        XCTAssertNil(ride.departs)
        XCTAssertFalse(scheduled.isLive)
        XCTAssertNil(OptionCard.liveMark(scheduled, at: now))
        XCTAssertEqual(PlanStep.source(ride, now: now), "Scheduled")

        // An alert on a scheduled ride is never "running live".
        var alerted = LiveTransit(schedule: map)
        alerted.set([ServiceAlert(routes: ["L"], header: "L trains are delayed", kind: "Delays")], fetched: now)
        let delayed = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: alerted, at: now)
        XCTAssertEqual(delayed.impacts.first?.live, false)
    }

    func testLiveTimesSayTheirAgeAndScheduledAfterFiveMinutes() throws {
        let map = try lMap(), now = F.at(sunday, "01:35")
        var live = LiveTransit(schedule: map)
        live.set(SubwayFeed(updated: now, trains: [train("01:45:30")]), for: "gtfs-l")
        let option = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: live, at: now)
        let ride = try XCTUnwrap(option.rides.first)
        XCTAssertEqual(ride.source, .live)
        XCTAssertEqual(ride.departs, F.at(sunday, "01:45:30") + 60)
        XCTAssertTrue(option.isLive)
        XCTAssertEqual(PlanStep.source(ride, now: now), "Live")
        XCTAssertEqual(PlanStep.source(ride, now: now + 190), "Live · 3 min ago")
        XCTAssertEqual(OptionCard.liveMark(option, at: now + 299), "Live")
        XCTAssertEqual(PlanStep.source(ride, now: now + 301), "Scheduled", "Over 5 minutes old is never called live")
        XCTAssertNil(OptionCard.liveMark(option, at: now + 301))
        // At exactly 5 minutes, as the guide and the feed itself count it, it is no longer live.
        let expiry = now + LiveTransit.staleAfter
        XCTAssertEqual(PlanStep.source(ride, now: expiry), "Scheduled", "Expired at 300 s, as in the guide")
        XCTAssertNil(OptionCard.liveMark(option, at: expiry))
        XCTAssertNotNil(TripTiming.age(RideDeparture(departs: ride.departs!, arrives: ride.departs! + 540, source: .live, route: "L", toward: "",
                                                     run: nil, calls: [], fetched: now), now: expiry), "The guide's own rule")
        // "Scheduled" goes with the run's own timetable time, never the old prediction.
        func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        XCTAssertEqual(ride.scheduledDeparts, F.at(sunday, "01:45:30"), "The same run, so its timetable time is known")
        XCTAssertEqual(PlanStep.board(ride, now: now), "Board the L toward \(ride.toward) at Bedford Av · \(time(F.at(sunday, "01:46:30")))")
        XCTAssertEqual(PlanStep.board(ride, now: now + 301), "Board the L toward \(ride.toward) at Bedford Av · \(time(F.at(sunday, "01:45:30")))")

        // A train the timetable doesn't have: its last prediction, as an estimate with its age.
        var added = LiveTransit(schedule: map)
        let extra = LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: F.at(sunday, "01:41"), departs: F.at(sunday, "01:41")),
                                                  .init(stop: "L03", arrives: F.at(sunday, "01:50"), departs: F.at(sunday, "01:50"))],
                              trip: "AFA23GEN-L047-Sunday-00_999999_L..N21R", start: "20261220")
        added.set(SubwayFeed(updated: now, trains: [extra]), for: "gtfs-l")
        let unknown = try XCTUnwrap(try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: added, at: now).rides.first)
        XCTAssertEqual(unknown.departs, F.at(sunday, "01:41"))
        XCTAssertNil(unknown.scheduledDeparts, "No timetable counterpart")
        XCTAssertEqual(PlanStep.source(unknown, now: now + 360), "Last seen 6 min ago")
        // Its sign is unknown too, so the step names the stop to get off.
        XCTAssertEqual(PlanStep.board(unknown, now: now + 360), "Board the L to 14 St-Union Sq at Bedford Av · about \(time(F.at(sunday, "01:41")))")
    }

    func testStepsNameTheBoardingAndTheStopToGetOff() throws {
        let map = try lMap(), now = F.at(sunday, "01:35")
        let option = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: LiveTransit(schedule: map), at: now)
        let ride = try XCTUnwrap(option.rides.first)
        let time = try XCTUnwrap(ride.scheduledDeparts).formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(PlanStep.board(ride, now: now), "Board the L toward \(ride.toward) at Bedford Av · \(time)")
        XCTAssertEqual(PlanStep.getOff(ride), "Get off at 14 St-Union Sq · 3 stops")
        XCTAssertFalse(ride.toward.isEmpty)
        // Without the timetable in LiveTransit, the search's run is named only while the re-timed trip still catches
        // it. Missed, the step names no time and the ride is an estimate.
        let unknown = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: LiveTransit(), at: now)
        XCTAssertEqual(try XCTUnwrap(unknown.rides.first).timetableDeparts, ride.scheduledDeparts)
        let late = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: LiveTransit(), at: now + 3600)
        let plain = try XCTUnwrap(late.rides.first)
        XCTAssertTrue(late.estimated)
        XCTAssertEqual(PlanStep.board(plain, now: now), "Board the L toward \(plain.toward) at Bedford Av")
        XCTAssertNil(PlanStep.source(plain, now: now))
    }

    func testNotRunningLineAddsOneBanQuery() throws {
        let map = try lMap(), now = F.at(sunday, "01:35")
        // The feed cancels the night's last two L runs, so no L leaves Bedford Av for the rider.
        var live = LiveTransit(schedule: map)
        let cancelled = ["01:45:30", "01:57:30"].map { train($0, late: 0) }
        live.set(SubwayFeed(updated: now, trains: [], cancelled: cancelled), for: "gtfs-l")
        let stopped = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: live, at: now)
        XCTAssertFalse(stopped.running)
        XCTAssertEqual(stopped.stopped, ["L"])
        XCTAssertEqual(TransitOptions.extraBan([stopped], after: []), ["L"], "One more search, without the L")
        XCTAssertNil(TransitOptions.extraBan([stopped], after: [["L"]]), "Never twice for the same lines")
        XCTAssertNil(TransitOptions.extraBan([try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: LiveTransit(schedule: map), at: now)],
                                             after: []), "Running lines ask for nothing more")
        let extra = TransitOptions.banning(["L"], map, from: F.bedford, to: F.unionSquare, at: now, skateMPH: 10)
        XCTAssertFalse(extra.contains { $0.draft.rides.contains { $0.line == "L" } }, "The extra search has no L")

        // A suspension where the rider would ride asks the same.
        var suspended = LiveTransit(schedule: map)
        suspended.set([ServiceAlert(routes: ["L"], header: "No L trains between Bedford Av and 8 Av", kind: "Suspended",
                                    stops: ["L08"])], fetched: now)
        let off = try lTrip(map, walk: 2, at: now).timed(rider, mode: nil, live: suspended, at: now)
        XCTAssertEqual(off.impacts.first?.kind, .suspended)
        XCTAssertEqual(TransitOptions.extraBan([off], after: []), ["L"])
    }

    /// §3.7.1 item 7: the timetable's own notes reach the plan, which shows them under the options.
    func testTimetableNotesReachThePlan() async throws {
        let date = F.at(20261227, "01:35")
        let map = try F.laneA(["l-supplement"], at: date)
        XCTAssertFalse(map.notes.isEmpty, "Compiled more than 72 hours before")
        var planner = TripPlanner(routes: StraightRoutes(), forecast: NoWeather(), live: NoLiveTimes())
        planner.maps = MapsPause()
        let data = PlanData(streets: nil, terrain: nil, transit: map, subwayExpired: false, busExpired: true)
        let plan = try await planner.plan(from: F.bedford, to: F.unionSquare, rider: rider, data: data, at: date)
        XCTAssertEqual(plan.dataNotes, map.notes)
        XCTAssertTrue(plan.busExpired)
    }

    private struct StraightRoutes: RouteSource {
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            [PlannedRoute(path: [from, to], miles: from.miles(to: to) * 1.3, notices: [])]
        }
    }
    private struct NoWeather: ForecastSource {
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) { throw URLError(.notConnectedToInternet) }
    }

    func testShortcutAndFastestStillWork() throws {
        let date = F.at(20261217, "12:00")
        let map = try F.laneA(["nyc-20261217-subway", "nyc-20261217-bus"], at: date), live = LiveTransit(schedule: map)
        let found = TransitOptions.search(map, from: F.bedford, to: bryantPark, at: date, skateMPH: 10)
        let timed = found.options.map { $0.timed(rider, mode: nil, live: live, at: date) }
        XCTAssertFalse(timed.isEmpty)
        XCTAssertTrue(timed.allSatisfy { !$0.isLive }, "Slice data is scheduled")
        var plan = TripPlan(detailed: found.options + [TripOption(id: "apple", kind: .apple)], compared: [],
                            window: TripWindow(hours: [], start: F.bedford, end: bryantPark, estimate: 1800),
                            credit: nil, created: date, subwayExpired: false, busExpired: false)
        // Asked from the plan's leave time, as checkApple does: a verdict needs both from the same time.
        (plan.apple, plan.appleAsked) = (.known(minutes: 5), date)
        plan.update(rider, mode: nil, live: live, at: date)
        let best = try XCTUnwrap(plan.recommended)
        XCTAssertEqual(best.kind, .transit)
        // Apple sits on top of Coast's quickest transit way, which it is compared with.
        let pair = try XCTUnwrap(plan.pair)
        let appleAt = try XCTUnwrap(plan.options.firstIndex { $0.kind == .apple })
        XCTAssertTrue(pair.appleFirst, "Apple 5 minutes is Faster, but never Recommended or Fastest")
        XCTAssertEqual(plan.options[appleAt + 1].id, pair.coast)
        if let id = plan.fastest {
            let fastest = try XCTUnwrap(plan.options.first { $0.id == id })
            XCTAssertNotEqual(fastest.kind, .apple)
            XCTAssertGreaterThanOrEqual(Int(best.minutes.rounded()) - Int(fastest.minutes.rounded()), 2)
        }
        let shortcuts = plan.options.compactMap { plan.shortcut($0) }
        for text in shortcuts { XCTAssertTrue(text.hasPrefix("Skip the ") || text.hasPrefix("Skate between trains"), text) }
        // The router skates from the L instead of changing to the 4, from another station, so the usual way and the
        // skip don't share a first stop here. Skipping the 4 from the usual trip's own Union Square stop still reads.
        let usual = try XCTUnwrap(timed.first { $0.draft.rides.map(\.line) == ["L", "4"] && $0.id.hasPrefix("skate/") })
        let first = try XCTUnwrap(usual.draft.rides.first)
        let skate = TransitMove(from: first.to.spot, to: bryantPark, toward: "", miles: first.to.spot.miles(to: bryantPark) * 1.3, minutes: 0)
        let skip = TripOption(id: "skip", kind: .transit, draft: Itinerary(steps: Array(usual.draft.steps.prefix { step in
            if case .ride = step { false } else { true } }) + [.ride(first), .move(skate)], extraFares: 0)).timed(rider, mode: nil, live: live, at: date)
        let saved = Int(usual.minutes - skip.minutes)
        XCTAssertGreaterThanOrEqual(saved, 2, "Skating from Union Square beats waiting for the 4")
        XCTAssertEqual(TripScore.shortcut(skip, among: [usual, skip]), "Skip the 4. Skate from 14 St-Union Sq and save \(saved) min.")
    }
}
