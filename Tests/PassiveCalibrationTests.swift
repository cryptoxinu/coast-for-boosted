import XCTest
@testable import Coast

/// Passive calibration: guards, discharge sessions, charge bounds and the model's use of trips.
final class PassiveCalibrationTests: XCTestCase {
    private let setup = Setup(parts: Parts(mm: 105, teeth: 68))
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private let linkA = UUID(), linkB = UUID(), linkC = UUID()

    private func ticks(_ miles: Double, _ wheels: Setup? = nil) -> UInt32 {
        UInt32((wheels ?? setup).ticks(miles: miles).rounded())
    }

    private func point(_ battery: Int, miles: Double = 0, minutes: Double = 0, link: UUID, mode: Int = 2,
                       wheels: Setup? = nil, source: String = "board/pack", discontinuity: Bool = false,
                       base: UInt32 = 1_000_000) -> BoardPoint {
        BoardPoint(source: source, setup: wheels ?? setup, mode: mode, battery: battery, ticks: base + ticks(miles, wheels),
                   discontinuity: discontinuity, date: t0.addingTimeInterval(minutes * 60), link: link)
    }

    private func judge(_ a: BoardPoint, _ b: BoardPoint, rides: [Ride] = []) -> PassiveCalibration.Judgement {
        PassiveCalibration.judge(from: a, to: b, rides: rides, expected: nil, rate: ChargeRate())
    }

    private func trip(range: Double, spent: Int = 20, mode: Int = 2, daysAgo: Double = 1, hidden: Double = 0,
                      initial: Int = 90) -> CalibrationTrip {
        let end = t0.addingTimeInterval(-daysAgo * 86400)
        return CalibrationTrip(source: "board/pack", setup: setup, mode: mode, miles: range * Double(spent) / 100,
                               initial: initial, remaining: initial - spent, start: end.addingTimeInterval(-1800), end: end, hidden: hidden)
    }

    private func ride(range: Double, spent: Int = 20, mode: Int = 2, daysAgo: Double = 1) throws -> Ride {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [UInt8(mode)])
        board.ingest(.battery, [90])
        let start = t0.addingTimeInterval(-daysAgo * 86400 - 1800)
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: setup, at: start))
        let miles = range * Double(spent) / 100
        ride.ticks += ticks(miles)
        ride.remaining = ride.initial - spent
        ride.end = start.addingTimeInterval(miles / 12 * 3600)
        return ride
    }

    private func model(rides: [Ride] = [], trips: [CalibrationTrip] = []) -> RangeModel {
        RangeModel(history: rides, trips: trips, source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX)
    }

    // MARK: Guards

    func testATripBetweenTwoConnectionsIsAccepted() throws {
        guard case .trip(let trip) = judge(point(90, link: linkA), point(70, miles: 3, minutes: 20, link: linkB)) else {
            return XCTFail("Expected a trip")
        }
        XCTAssertEqual(trip.spent, 20)
        XCTAssertEqual(trip.miles, 3, accuracy: 0.001)
        // 20 minutes for 3 miles at most 19.9 mph in Expert on these wheels leaves about 11 idle minutes.
        XCTAssertGreaterThan(trip.hidden, 0)
        guard case .trip(let watched) = judge(point(90, link: linkA), point(70, miles: 3, minutes: 20, link: linkA)) else {
            return XCTFail("Expected a trip")
        }
        XCTAssertEqual(watched.hidden, 0, "One link watched the charging flag the whole time")
    }

    func testEveryRejection() throws {
        let a = point(90, link: linkA)
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, mode: 3)), .rejected(.modeChanged))
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, base: 900_000)), .rejected(.odometer), "Odometer reset")
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, discontinuity: true)), .rejected(.odometer))
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 6 * 60 + 1, link: linkB)), .rejected(.tooLong))
        XCTAssertEqual(judge(a, point(70, miles: 30, minutes: 20, link: linkB)), .rejected(.tooFast))
        XCTAssertEqual(judge(a, point(10, miles: 0.6, minutes: 30, link: linkA)), .rejected(.implausible))
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, wheels: Setup(parts: Parts(mm: 85, teeth: 68)))),
                       .rejected(.otherSetup))
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, source: "board/other")), .rejected(.otherSource))
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB, source: "board/—")), .rejected(.otherSource),
                       "A pack that stopped reporting is another bucket")
        var recorded = try ride(range: 6)
        recorded.start = t0.addingTimeInterval(300)
        recorded.end = t0.addingTimeInterval(900)
        XCTAssertEqual(judge(a, point(70, miles: 3, minutes: 30, link: linkB), rides: [recorded]), .rejected(.recorded))
        XCTAssertEqual(judge(a, point(89, miles: 0.01, minutes: 30, link: linkB)), .still)
        XCTAssertEqual(judge(a, point(88, miles: 0.4, minutes: 5, link: linkB)), .tooSmall)
        XCTAssertEqual(judge(a, point(89, miles: 2, minutes: 15, link: linkB)), .tooSmall, "Under 3 points")
    }

    func testChargingSplitsSessions() {
        var store = PassiveCalibration()
        XCTAssertEqual(store.add(point(90, link: linkA), board: "board", rides: [], expected: nil), .first)
        XCTAssertEqual(store.add(point(93, miles: 1, minutes: 30, link: linkB), board: "board", rides: [], expected: nil), .charged,
                       "Higher by more than the gauge's jitter")
        XCTAssertEqual(store.charges.last?.kind, .between)
        // A rise of one point is jitter, not a charge.
        XCTAssertEqual(store.add(point(94, miles: 1.3, minutes: 40, link: linkB), board: "board", rides: [], expected: nil), .tooSmall)
        let seen = ChargeSighting(start: t0.addingTimeInterval(50 * 60), end: t0.addingTimeInterval(80 * 60))
        XCTAssertEqual(store.commit(point(80, miles: 3, minutes: 90, link: linkC), charging: seen, board: "board", rides: [], expected: nil),
                       .charged, "The charging flag splits even when the battery reads lower")
        XCTAssertEqual(store.charges.last?.kind, .seen)
        XCTAssertEqual(try XCTUnwrap(store.charges.last?.minutes), 30, accuracy: 0.001)
        XCTAssertTrue(store.trips.isEmpty)
    }

    func testAVisitWithAConnectionThere() {
        // Home 90% → a friend's 60% → charge while connected → leave at 95% → home 70%.
        var store = PassiveCalibration()
        store.commit(point(90, link: linkA), charging: nil, board: "board", rides: [], expected: nil)
        XCTAssertEqual(store.commit(point(60, miles: 4.5, minutes: 25, link: linkB), charging: nil, board: "board", rides: [], expected: nil), .trip)
        let charge = ChargeSighting(start: t0.addingTimeInterval(30 * 60), end: t0.addingTimeInterval(65 * 60))
        XCTAssertEqual(store.commit(point(95, miles: 4.5, minutes: 70, link: linkB), charging: charge, board: "board", rides: [],
                                    expected: nil), .charged)
        XCTAssertEqual(store.commit(point(70, miles: 9, minutes: 95, link: linkC), charging: nil, board: "board", rides: [], expected: nil), .trip)
        XCTAssertEqual(store.trips.map(\.spent), [30, 25])
        XCTAssertEqual(store.charges.map(\.kind), [.seen])
        XCTAssertEqual(store.charges.first.map { [$0.from, $0.to] }, [60, 95])
    }

    func testAVisitWithoutAConnectionIsSuspected() throws {
        // Home 90% → 3 mi → three hours charging, unseen → 3 mi → home 70%.
        var store = PassiveCalibration()
        let expected = model()
        store.commit(point(90, link: linkA), charging: nil, board: "board", rides: [], expected: expected)
        let verdict = store.commit(point(70, miles: 6, minutes: 225, link: linkB), charging: nil, board: "board", rides: [], expected: expected)
        XCTAssertEqual(verdict, .suspected)
        XCTAssertTrue(store.trips.isEmpty)
        XCTAssertEqual(store.charges.last?.kind, .suspected)
        // A short visit that only might hide a charge still counts, with its bound attached.
        guard case .trip(let short) = PassiveCalibration.judge(from: point(90, link: linkA), to: point(60, miles: 4, minutes: 40, link: linkB),
                                                               rides: [], expected: expected, rate: ChargeRate()) else {
            return XCTFail("Expected a trip")
        }
        XCTAssertGreaterThan(short.hidden / Double(short.spent), 0.1)
    }

    func testSmallStretchesAddUpAndStillPointsMoveTheStart() {
        var store = PassiveCalibration()
        store.add(point(90, link: linkA), board: "board", rides: [], expected: nil)
        XCTAssertEqual(store.add(point(90, minutes: 60, link: linkB), board: "board", rides: [], expected: nil), .still)
        XCTAssertEqual(store.chains["board"]?.anchor.date, t0.addingTimeInterval(3600), "A still board restarts the stretch")
        XCTAssertEqual(store.add(point(88, miles: 0.4, minutes: 70, link: linkB), board: "board", rides: [], expected: nil), .tooSmall)
        XCTAssertEqual(store.add(point(85, miles: 0.8, minutes: 75, link: linkC), board: "board", rides: [], expected: nil), .trip)
        XCTAssertEqual(store.trips.first?.spent, 5)
        XCTAssertEqual(store.add(point(85, miles: 0.8, minutes: 75, link: linkC), board: "board", rides: [], expected: nil), .duplicate)
    }

    func testTripsArePooledAndCapped() {
        let short = (1...3).map { trip(range: 6, spent: 4, daysAgo: Double($0)) }
        let samples = RangeModel.samples([], trips: short)
        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.spent, 12)
        XCTAssertEqual(samples.first?.count, 3)
        XCTAssertEqual(samples.first?.kind, .trip)
        var store = PassiveCalibration()
        for index in 0..<70 {
            store.add(point(90, miles: Double(index) * 10, minutes: Double(index) * 400, link: UUID()), board: "board", rides: [], expected: nil)
            store.add(point(70, miles: Double(index) * 10 + 3, minutes: Double(index) * 400 + 30, link: UUID()), board: "board",
                      rides: [], expected: nil)
        }
        XCTAssertEqual(store.trips.count, PassiveCalibration.tripLimit)
        XCTAssertEqual(store.trips.last?.end, t0.addingTimeInterval((69 * 400 + 30) * 60), "Newest kept")
        XCTAssertEqual(store.charges.count, PassiveCalibration.chargeLimit)
    }

    func testOldPreferencesStillDecode() throws {
        var old = Preferences()
        old.rides = [try ride(range: 6)]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        json["calibration"] = nil
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(restored.calibration)
        XCTAssertEqual(restored.rides.count, 1)
        var current = restored
        current.calibration = PassiveCalibration(trips: [trip(range: 6)])
        let again = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(current))
        XCTAssertEqual(again.calibration, current.calibration)
    }

    // MARK: Charging

    func testChargeRateLearnsFromWatchedCharging() throws {
        var rate = ChargeRate()
        XCTAssertEqual(rate.minutesToFull(from: 20), 60 / 1.1 + 20 / 0.6, accuracy: 0.01)
        let readings = (0...60).map { ChargeHistory.Reading(date: t0.addingTimeInterval(Double($0) * 120), percent: 20 + $0, charging: true) }
        let cursor = rate.learn(readings, after: nil)
        XCTAssertEqual(rate.perMinute(at: 40), (1.1 * 20 + 60) / (20 + 120), accuracy: 0.001)
        XCTAssertEqual(rate.perMinute(at: 90), 0.6, "Nothing seen above 80% yet")
        let again = rate
        _ = rate.learn(readings, after: cursor)
        XCTAssertEqual(rate, again, "The same readings never count twice")
        let gap = [ChargeHistory.Reading(date: t0, percent: 20, charging: true),
                   ChargeHistory.Reading(date: t0.addingTimeInterval(3600), percent: 80, charging: true)]
        var fresh = ChargeRate()
        _ = fresh.learn(gap, after: nil)
        XCTAssertEqual(fresh, ChargeRate(), "An hour between readings isn't watched charging")
    }

    // MARK: The model

    func testRecordedRidesOutweighPassiveTrips() throws {
        // Swap which kind says 6 and which says 9, so the prior favours neither side.
        // Every sample covers 1.8 miles, so length can't tip the balance either.
        func mixed(rides rideRange: Double, trips tripRange: Double) throws -> Double {
            model(rides: try (1...5).map { try ride(range: rideRange, spent: Int(180 / rideRange), daysAgo: Double($0)) },
                  trips: (1...5).map { trip(range: tripRange, spent: Int(180 / tripRange), daysAgo: Double($0) + 0.5) }).rates[2].miles
        }
        // They disagree by 10%. Equal weight would land both mixes in the same place; rides alone, 10% apart.
        let ridesSayLess = try mixed(rides: 6, trips: 6.6), ridesSayMore = try mixed(rides: 6.6, trips: 6)
        let share = log(ridesSayMore / ridesSayLess) / log(1.1)
        print("Recorded rides' share of the pull against passive trips: \(share)")
        XCTAssertGreaterThan(share, 0.4, "\(ridesSayLess) vs \(ridesSayMore)")
        let rides = try (1...5).map { try ride(range: 6, spent: 30, daysAgo: Double($0)) }
        let trips = (1...5).map { trip(range: 9, spent: 30, daysAgo: Double($0) + 0.5) }
        let sameTrips = (1...5).map { trip(range: 6, spent: 30, daysAgo: Double($0) + 0.5) }
        XCTAssertLessThan(model(rides: rides).rates[2].variance, model(trips: sameTrips).rates[2].variance, "A ride says more than a trip")
        let counted = try XCTUnwrap(model(rides: rides, trips: trips).range(mode: 2, charge: 80, reserve: 15))
        XCTAssertEqual([counted.rides, counted.trips], [5, 5])
    }

    func testAPossibleHiddenChargeFadesTheTripSmoothly() {
        let truth = (1...6).map { trip(range: 6, daysAgo: Double($0)) }
        func pull(_ hidden: Double) -> Double { model(trips: truth + [trip(range: 12, daysAgo: 0.5, hidden: hidden)]).rates[2].miles }
        let clean = pull(0), some = pull(8), lots = pull(40)
        XCTAssertGreaterThan(clean, some)
        XCTAssertGreaterThan(some, lots)
        XCTAssertEqual(lots, model(trips: truth).rates[2].miles, accuracy: 0.1)
    }

    func testLowChargeWidensTheBand() throws {
        let m = model(rides: try (1...6).map { try ride(range: 6, daysAgo: Double($0)) })
        let high = try XCTUnwrap(m.range(mode: 2, charge: 60, reserve: 0)), low = try XCTUnwrap(m.range(mode: 2, charge: 10, reserve: 0))
        XCTAssertGreaterThan(low.high / low.low, high.high / high.low)
    }

    func testBatteryHealthComparesWithTheFirstMonth() throws {
        let early = try (0..<6).map { try ride(range: 6, daysAgo: Double(90 - $0 * 4)) }
        let late = try (0..<6).map { try ride(range: 5.4, daysAgo: Double(20 - $0 * 3)) }
        let health = try XCTUnwrap(model(rides: early + late).health)
        XCTAssertTrue((0.85...0.97).contains(health), "\(health)")
        XCTAssertNil(model(rides: Array(early.prefix(7))).health, "Too few samples")
        let thinMonth = try [ride(range: 6, daysAgo: 90)] + (0..<9).map { try ride(range: 6, daysAgo: Double(20 - $0 * 2)) }
        XCTAssertNil(model(rides: thinMonth).health, "One first-month ride still leans on the prior")
        XCTAssertNil(model(rides: try (0..<10).map { try ride(range: 6, daysAgo: Double($0)) }).health, "Less than a month")
        XCTAssertEqual(BatteryView.health(model(rides: early + late)), "\(Int((health * 100).rounded()))% of first month")
    }

    func testConfidenceWordsAndCounts() throws {
        let estimate = { (rides: [Ride], trips: [CalibrationTrip]) in try XCTUnwrap(self.model(rides: rides, trips: trips).range(mode: 2, charge: 80, reserve: 15)) }
        let none = try estimate([], [])
        XCTAssertEqual(BatteryView.calibration(none), "Not yet")
        XCTAssertEqual(none.confidence, .learning)
        let one = try estimate([try ride(range: 6)], [])
        XCTAssertEqual(BatteryView.calibration(one), "1 ride · Learning")
        let many = try estimate(try (1...4).map { try ride(range: 6, spent: 30, daysAgo: Double($0)) },
                                (1...11).map { trip(range: 6, spent: 25, daysAgo: Double($0) + 0.5) })
        XCTAssertEqual(BatteryView.calibration(many), "4 rides, 11 trips · Precise")
        // Effective sample size, in clean 3-mile rides: trips count for less than rides.
        let effective = model(rides: try (1...4).map { try ride(range: 6, spent: 30, daysAgo: Double($0)) },
                              trips: (1...11).map { trip(range: 6, spent: 25, daysAgo: Double($0) + 0.5) }).rates[2].effective
        XCTAssertTrue((2...15).contains(effective), "\(effective)")
        XCTAssertEqual(BatteryView.calibration(try estimate(try (1...2).map { try ride(range: 6, spent: 30, daysAgo: Double($0)) }, [])),
                       "2 rides · Good")
        // Passive trips carry more doubt, so three of them are still learning.
        let trips = try estimate([], (1...3).map { trip(range: 6, spent: 25, daysAgo: Double($0)) })
        XCTAssertEqual(BatteryView.calibration(trips), "3 trips · Learning")
        // Screens M4 and M5: the counts lead under "Learned from", and the footer is one plain line.
        XCTAssertEqual(BatteryView.footer(reserve: 15),
                       "Learns from your rides. Rated is Boosted’s original figure for stock wheels. Both stop at your 15% reserve.")
    }

    func testBuildingFromFiveHundredSamplesIsFast() throws {
        let rides = try (0..<350).map { try ride(range: 6 + Double($0 % 5) * 0.2, spent: 20 + $0 % 15, mode: [2, 3, 4][$0 % 3], daysAgo: Double($0) / 2) }
        let trips = (0..<150).map { trip(range: 6.5, spent: 15 + $0 % 10, mode: 2, daysAgo: Double($0) / 2 + 0.25, hidden: Double($0 % 4)) }
        XCTAssertEqual(RangeModel.samples(rides, trips: trips).count, 500)
        _ = model(rides: rides, trips: trips)
        let start = Date()
        for _ in 0..<5 { _ = model(rides: rides, trips: trips) }
        let each = Date().timeIntervalSince(start) / 5
        print("Range model build, 500 samples: \(each * 1000) ms")
        // The 10 ms budget is for optimized code. Unoptimized test builds run the same loops far slower.
        #if DEBUG
        let budget = 0.1
        #else
        let budget = 0.01
        #endif
        XCTAssertLessThan(each, budget, "\(each * 1000) ms")
    }

    // MARK: Session

    @MainActor
    func testAPassiveTripChangesTheShownRangeAndCounts() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        session.simulateConnection(board: .demo, id: UUID())
        let before = try XCTUnwrap(session.shownRange?.estimate)
        XCTAssertEqual([before.rides, before.trips], [0, 0])
        let source = session.source
        let trip = CalibrationTrip(source: source, setup: session.prefs.setup, mode: 2, miles: 2, initial: 90, remaining: 70,
                                   start: .now.addingTimeInterval(-3600), end: .now.addingTimeInterval(-1800), hidden: 0)
        session.prefs.calibration = PassiveCalibration(trips: [trip])
        let after = try XCTUnwrap(session.shownRange?.estimate)
        XCTAssertEqual([after.rides, after.trips], [0, 1])
        XCTAssertLessThan(after.miles, before.miles, "Ten miles a charge is less than the rated figure")
        XCTAssertEqual(session.rangeModel.rates[2].origin, .rides(1))
        let saved = try XCTUnwrap(store.data(forKey: "garage"))
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: saved).calibration?.trips, [trip], "Saved with the rest")
    }

    /// Forget board purges what passive calibration learned from that board (its trips, charge
    /// events, point chain and charge rate) and nothing else. The rate learned before rates were kept per board can't
    /// be told apart by board, so it goes too. After a restart, the same board paired again starts with nothing old,
    /// another board keeps its own, and the rider's recorded rides stay.
    @MainActor
    func testForgettingABoardPurgesItsPassiveLearningOnly() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let a = UUID(), b = UUID(), setup = Preferences().setup, now = Date.now
        let probe = BoardSession(defaults: store)
        probe.simulateConnection(board: .demo, id: a)
        let pack = String(probe.source.split(separator: "/").last ?? "")
        probe.disconnect(forget: false)
        func source(_ board: UUID) -> String { board.uuidString + "/" + pack }
        func trip(_ board: UUID) -> CalibrationTrip {
            CalibrationTrip(source: source(board), setup: setup, mode: 2, miles: 2, initial: 90, remaining: 70,
                            start: now.addingTimeInterval(-3600), end: now.addingTimeInterval(-1800), hidden: 0)
        }
        func charge(_ board: UUID) -> ChargeEvent {
            ChargeEvent(source: source(board), date: t0, from: 40, to: 90, minutes: 45, kind: .seen)
        }
        func chain(_ board: UUID) -> PointChain {
            let point = point(80, link: linkA, wheels: setup, source: source(board))
            return PointChain(anchor: point, last: point)
        }
        let watched = ChargeRate(points: [30, 10], minutes: [20, 20])
        var learned = PassiveCalibration(trips: [trip(a), trip(b)], charges: [charge(a), charge(b)], chargeRate: watched)
        learned.chains = [a.uuidString: chain(a), b.uuidString: chain(b)]
        learned.chargeRates = [a.uuidString: watched, b.uuidString: watched]
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [2])
        board.ingest(.battery, [90])
        let ridden = try XCTUnwrap(Ride(board: board, source: source(a), setup: setup, at: now.addingTimeInterval(-7200)))

        let session = BoardSession(defaults: store)
        session.simulateConnection(board: .demo, id: a)
        session.prefs.calibration = learned
        session.prefs.rides = [ridden]
        XCTAssertEqual(session.shownRange?.estimate.trips, 1, "A's passive trip counts before Forget")
        session.disconnect(forget: true)

        func check(_ session: BoardSession, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
            let kept = session.prefs.calibration
            XCTAssertEqual(kept?.trips, [trip(b)], name, file: file, line: line)
            XCTAssertEqual(kept?.charges, [charge(b)], name, file: file, line: line)
            XCTAssertEqual(kept?.chains.keys.sorted(), [b.uuidString], name, file: file, line: line)
            XCTAssertEqual(kept?.rate(for: a.uuidString), ChargeRate(), "A's charging is forgotten: \(name)", file: file, line: line)
            XCTAssertEqual(kept?.rate(for: b.uuidString), watched, "B keeps its own, rebuilt without the pool: \(name)",
                           file: file, line: line)
            XCTAssertEqual(session.prefs.rides, [ridden], "Recorded rides are the rider's: \(name)", file: file, line: line)
        }
        check(session, "at once")
        let restarted = BoardSession(defaults: store)
        check(restarted, "after a restart")
        restarted.simulateConnection(board: .demo, id: a)
        XCTAssertEqual(restarted.shownRange?.estimate.trips, 0, "Paired again, A's range has no old passive trip")
        restarted.disconnect(forget: false)
        let other = BoardSession(defaults: store)
        other.simulateConnection(board: .demo, id: b)
        XCTAssertEqual(other.shownRange?.estimate.trips, 1, "Another board keeps its passive trip")
    }

    /// A saved board that is away, with a last reading stored as `json`, and one passive trip from `source`.
    @MainActor
    private func awaySession(_ store: UserDefaults, id: UUID, source: String, json: String) -> BoardSession {
        store.set(id.uuidString, forKey: "paired")
        store.set(Data(json.utf8), forKey: "lastReading")
        var prefs = Preferences()
        let trip = CalibrationTrip(source: source, setup: prefs.setup, mode: 1, miles: 2, initial: 82, remaining: 62,
                                   start: t0.addingTimeInterval(-3600), end: t0.addingTimeInterval(-1800), hidden: 0)
        prefs.calibration = PassiveCalibration(trips: [trip])
        store.set(try? JSONEncoder().encode(prefs), forKey: "garage")
        let session = BoardSession(defaults: store)
        session.clock = { [t0] in t0 }
        return session
    }

    /// Review M4: offline range uses the mode and pack saved with the last reading, so passive trips count.
    @MainActor
    func testOfflineRangeUsesTheLastReadingsModeAndPack() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        let source = id.uuidString + "/44332211"
        let date = t0.addingTimeInterval(-600).timeIntervalSinceReferenceDate
        let session = awaySession(store, id: id, source: source,
                                  json: #"{"board":"\#(id.uuidString)","battery":60,"date":\#(date),"mode":1,"source":"\#(source)"}"#)
        XCTAssertFalse(session.connected)
        XCTAssertEqual(session.rangeSource, source)
        XCTAssertEqual(session.lastMode, 1)
        let away = try XCTUnwrap(session.shownRange)
        XCTAssertFalse(away.live)
        XCTAssertEqual(away.estimate.trips, 1, "The passive trip from this pack counts offline")
    }

    /// An older saved last reading has no mode or pack. With no recorded ride, the passive trips supply both.
    @MainActor
    func testAnOldLastReadingFallsBackToPassiveTrips() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        let source = id.uuidString + "/44332211"
        let date = t0.addingTimeInterval(-600).timeIntervalSinceReferenceDate
        let session = awaySession(store, id: id, source: source,
                                  json: #"{"board":"\#(id.uuidString)","battery":60,"miles":12.5,"date":\#(date)}"#)
        XCTAssertEqual(session.lastReading?.battery, 60, "Older saved data still decodes")
        XCTAssertNil(session.lastReading?.mode)
        XCTAssertEqual(session.rangeSource, source)
        XCTAssertEqual(session.lastMode, 1)
        XCTAssertEqual(session.shownRange?.estimate.trips, 1)
    }

    /// Review N7: readings that change nothing the model uses never refit it, and equal inputs compare equal.
    @MainActor
    func testTheRangeModelIsFittedOncePerHourForUnchangedInputs() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let id = UUID()
        let source = id.uuidString + "/—"  // A pack that reports no ID, so offline uses it with or without M4
        let date = t0.addingTimeInterval(-600).timeIntervalSinceReferenceDate
        let session = awaySession(store, id: id, source: source,
                                  json: #"{"board":"\#(id.uuidString)","battery":60,"date":\#(date),"mode":1,"source":"\#(source)"}"#)
        let hour = RangeInputs.hour(t0)
        session.clock = { hour.addingTimeInterval(60) }
        let first = session.rangeModel
        let fits = session.rangeFits
        for second in 61..<3600 where second.isMultiple(of: 7) {
            session.clock = { hour.addingTimeInterval(Double(second)) }
            XCTAssertEqual(session.rangeModel, first)
        }
        XCTAssertEqual(session.rangeFits, fits, "Same inputs within the hour: no refit")
        session.clock = { hour.addingTimeInterval(3600) }
        XCTAssertNotEqual(session.rangeModel, first, "The next hour ages the model")
        XCTAssertEqual(session.rangeFits, fits + 1)
        session.prefs.reserve += 5
        _ = session.rangeModel
        XCTAssertEqual(session.rangeFits, fits + 1, "The reserve isn't a model input")
        session.prefs.calibration?.trips.removeAll()
        _ = session.rangeModel
        XCTAssertEqual(session.rangeFits, fits + 2, "Changed trips refit")
    }
}

