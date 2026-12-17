import XCTest
@testable import Coast

/// A synthetic board with known true rates, run through the real passive pipeline and range model.
final class RangeSimulationTests: XCTestCase {
    /// Deterministic random numbers, so every run sees the same boards.
    private struct SplitMix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform(_ low: Double = 0, _ high: Double = 1) -> Double {
            low + (high - low) * Double(next() >> 11) / Double(1 << 53)
        }
        mutating func chance(_ p: Double) -> Bool { uniform() < p }
        mutating func normal() -> Double {
            (-2 * log(max(1e-12, uniform()))).squareRoot() * cos(2 * .pi * uniform())
        }
    }

    struct Options {
        var days = 120
        var recorded = 0.2
        var hiddenStops = 0.12
        var destinationCharges = 0.25
    }

    struct Outcome {
        let model: RangeModel
        let truth: Double
        let heldOut: (inside: Int, total: Int)
        let store: PassiveCalibration
        /// Destination charges a link watched, and how many of them split the session.
        let watchedCharges: Int
        let splitCharges: Int
        /// Unwatched destination charges, and how many were flagged or split instead of counted.
        let hiddenCharges: Int
        let caughtCharges: Int
        /// Accepted trips whose bound was smaller than the charge really hidden in them.
        let brokenBounds: Int
    }

    private static let boosted = Setup(parts: Parts(mm: 105, teeth: 68))
    private static let caguama = Setup(parts: Parts(mm: 85, teeth: 68))
    private static let start = Date(timeIntervalSince1970: 1_780_000_000)
    // The board's truth, unknown to the model.
    private static let boardOffset = 0.12
    private static let modeOffsets = [0.05, -0.03, 0.0, 0.04, 0.08]
    private static let caguamaOffset = 0.06
    private static let agingPerYear = 0.08
    private static let tripScatter = 0.10

    private static func prior(_ mode: Int, _ setup: Setup) -> Double {
        RangeModel(history: [], source: "", setup: setup, modes: 5, model: .miniX).rates[mode].percentPerMile
    }

    /// Points per mile on a given day. Temperature isn't on any sample, so cold days are unexplained scatter.
    private static func trueRate(_ mode: Int, _ setup: Setup, day: Double, celsius: Double) -> Double {
        prior(mode, setup) * exp(boardOffset + agingPerYear * day / 365 + modeOffsets[mode] +
                                 (setup == caguama ? caguamaOffset : 0) + RangeModel.coldTerm(celsius))
    }

    /// The truth the model should learn today: mode 2 on stock wheels, averaged over the weather it saw.
    private static func typicalTruth(day: Double) -> Double {
        let cold = (0...50).map { exp(RangeModel.coldTerm(Double($0) / 2)) }.reduce(0, +) / 51
        return prior(2, boosted) * exp(boardOffset + agingPerYear * day / 365 + modeOffsets[2]) * cold
    }

    static func simulate(seed: UInt64, _ options: Options = Options()) -> Outcome {
        var rng = SplitMix(state: seed)
        var store = PassiveCalibration()
        var rides: [Ride] = []
        var ticks: UInt32 = 5_000_000
        var expected: RangeModel?
        var watched = 0, split = 0, hidden = 0, caught = 0, broken = 0
        var hiddenIn: [Date: Double] = [:]
        let source = "board/pack"

        func point(_ soc: Double, _ setup: Setup, _ mode: Int, _ date: Date, _ link: UUID) -> BoardPoint {
            BoardPoint(source: source, setup: setup, mode: mode, battery: Int(soc.rounded()), ticks: ticks,
                       discontinuity: false, date: date, link: link)
        }
        @discardableResult
        func commit(_ p: BoardPoint, charging: ChargeSighting? = nil) -> PassiveCalibration.Verdict? {
            let before = store.trips.count
            let verdict = store.commit(p, charging: charging, board: "board", rides: rides, expected: expected)
            if store.trips.count > before || (verdict == .trip && store.trips.count == PassiveCalibration.tripLimit),
               let trip = store.trips.last, let real = hiddenIn.filter({ $0.key > trip.start && $0.key < trip.end }).values.max(),
               trip.hidden < real {
                broken += 1
            }
            return verdict
        }

        for day in 0..<options.days {
            if day % 5 == 0 {
                expected = RangeModel(history: rides, trips: store.trips, source: source, setup: boosted, modes: 5, current: 2, model: .miniX)
            }
            let setup = (40..<60).contains(day) ? caguama : boosted
            var soc = rng.uniform(95, 100)
            var clock = start.addingTimeInterval(Double(day) * 86400 + 8 * 3600)
            let celsius = rng.uniform(0, 25)
            // Home: one link at departure, a background snapshot, then disconnect.
            var link = UUID()
            commit(point(soc, setup, 2, clock, link))
            for _ in 0..<(rng.chance(0.5) ? 2 : 1) {
                let mode = rng.chance(0.7) ? 2 : (rng.chance(0.67) ? 3 : 4)
                let charges = rng.chance(options.destinationCharges)
                let connectedThere = rng.chance(0.5)
                for leg in 0..<2 {
                    let miles = rng.uniform(1.5, 5)
                    let use = miles * trueRate(mode, setup, day: Double(day), celsius: celsius) *
                        exp(tripScatter * pow(3 / miles, 0.25) * rng.normal())
                    guard soc - use > 12 else { break }
                    let recorded = !charges && rng.chance(options.recorded)
                    let sameLink = !recorded && !charges && rng.chance(0.15)
                    if !sameLink { link = UUID() }
                    let departure = clock
                    if recorded || sameLink || !charges || connectedThere || leg == 0 {
                        commit(point(soc, setup, mode, departure, link))
                    }
                    let riding = miles / rng.uniform(9, 14) * 3600
                    var extra = 0.0
                    if !recorded, !sameLink, !charges, rng.chance(options.hiddenStops) {
                        // A short stop with a charger nobody saw.
                        let minutes = rng.uniform(15, 40)
                        extra = min(100 - (soc - use / 2), minutes * 1.1 * rng.uniform(0.3, 1))
                        clock += minutes * 60
                        hiddenIn[departure.addingTimeInterval(riding / 2)] = extra
                    }
                    ticks += UInt32(setup.ticks(miles: miles).rounded())
                    let initial = soc
                    soc = soc - use + extra
                    clock += riding
                    if recorded {
                        var board = Snapshot.demo
                        board.ingest(.modeCount, [5])
                        board.ingest(.mode, [UInt8(mode)])
                        board.ingest(.battery, [UInt8(Int(initial.rounded()))])
                        var ride = Ride(board: board, source: source, setup: setup, at: departure)!
                        ride.startTicks = ticks - UInt32(setup.ticks(miles: miles).rounded())
                        ride.ticks = ticks
                        ride.remaining = Int(soc.rounded())
                        ride.end = clock
                        rides.append(ride)
                    }
                    clock += 60
                    let arrival = sameLink ? link : UUID()
                    link = arrival
                    if leg == 0 && charges {
                        let minutes = rng.uniform(60, 240)
                        let added = min(100 - soc, minutes * rng.uniform(0.6, 1.0))
                        if connectedThere {
                            commit(point(soc, setup, mode, clock, link))
                            watched += 1
                            let seen = ChargeSighting(start: clock + 120, end: clock + minutes * 60)
                            soc += added
                            clock += minutes * 60 + 300
                            if commit(point(soc, setup, mode, clock, link), charging: seen) == .charged { split += 1 }
                        } else {
                            hidden += 1
                            hiddenIn[clock] = added
                            soc += added
                            clock += minutes * 60
                        }
                        continue
                    }
                    let verdict = commit(point(soc, setup, mode, clock, link))
                    if charges && !connectedThere && leg == 1, verdict != .trip || store.trips.last?.hidden ?? 0 >= hiddenIn.values.max() ?? 0 {
                        caught += 1
                    }
                    clock += rng.uniform(1, 8) * 3600
                }
            }
        }
        let end = start.addingTimeInterval(Double(options.days) * 86400)
        let model = RangeModel(history: rides, trips: store.trips, source: source, setup: boosted, modes: 5, current: 2, model: .miniX, now: end)
        // Held-out recorded rides today, in mode 2 on stock wheels, judged against the 80% band.
        var inside = 0
        let rate = model.rates[2]
        for _ in 0..<200 {
            let miles = rng.uniform(2, 6), celsius = rng.uniform(0, 25)
            let use = miles * trueRate(2, boosted, day: Double(options.days), celsius: celsius) *
                exp(tripScatter * pow(3 / miles, 0.25) * rng.normal())
            let top = rng.uniform(50, 100)
            let spent = Int(top.rounded()) - Int((top - use).rounded())
            guard spent > 0 else { continue }
            let doubt = (rate.variance + model.scatter * model.scatter * RangeModel.lengthFactor(miles)).squareRoot()
            if abs(log(Double(spent) / miles) - log(rate.percentPerMile)) <= 1.28 * doubt + 0.5 / Double(spent) { inside += 1 }
        }
        return Outcome(model: model, truth: typicalTruth(day: Double(options.days)), heldOut: (inside, 200), store: store,
                       watchedCharges: watched, splitCharges: split, hiddenCharges: hidden, caughtCharges: caught,
                       brokenBounds: broken)
    }

    private let seeds: [UInt64] = [1, 2, 3, 4, 5, 6]

    private func error(_ outcome: Outcome) -> Double { abs(log(outcome.model.rates[2].percentPerMile / outcome.truth)) }

    func testErrorFallsAsDataGrows() {
        let early = seeds.map { error(Self.simulate(seed: $0, Options(days: 6))) }.reduce(0, +) / Double(seeds.count)
        let later = seeds.map { error(Self.simulate(seed: $0, Options(days: 120))) }.reduce(0, +) / Double(seeds.count)
        print("Simulation: mean |log error| after 6 days \(early), after 120 days \(later)")
        XCTAssertLessThan(later, early)
        XCTAssertLessThan(later, 0.05)
    }

    func testEightyPercentBandsCoverAboutEightyPercent() {
        let outcomes = seeds.map { Self.simulate(seed: $0) }
        let coverage = Double(outcomes.reduce(0) { $0 + $1.heldOut.inside }) / Double(outcomes.reduce(0) { $0 + $1.heldOut.total })
        print("Simulation: 80% band coverage \(coverage)")
        XCTAssertTrue((0.70...0.90).contains(coverage), "\(coverage)")
    }

    func testHiddenChargesDoNotMakeItOptimistic() {
        // Passive only, the hardest case: no recorded ride to anchor it.
        var passive = Options()
        passive.recorded = 0
        var clean = passive
        clean.hiddenStops = 0
        clean.destinationCharges = 0
        var withHidden: [Double] = [], against: [Double] = []
        for seed in seeds {
            let dirty = Self.simulate(seed: seed, passive), honest = Self.simulate(seed: seed, clean)
            withHidden.append(log(dirty.model.rates[2].percentPerMile / dirty.truth))
            against.append(log(dirty.model.rates[2].percentPerMile / honest.model.rates[2].percentPerMile))
            XCTAssertEqual(dirty.brokenBounds, 0, "The hidden-charge bound must hold")
        }
        let bias = withHidden.reduce(0, +) / Double(seeds.count), relative = against.reduce(0, +) / Double(seeds.count)
        print("Simulation: passive-only bias against truth \(bias), against the same board with no hidden charges \(relative)")
        // Negative means fewer points per mile than true: an optimistic range.
        XCTAssertGreaterThan(bias, -0.03)
        XCTAssertGreaterThan(relative, -0.03)
    }

    func testATypicalChargingPatternSplitsAndFlags() {
        var watched = 0, split = 0, hidden = 0, caught = 0, suspected = 0
        for seed in seeds {
            let outcome = Self.simulate(seed: seed)
            watched += outcome.watchedCharges
            split += outcome.splitCharges
            hidden += outcome.hiddenCharges
            caught += outcome.caughtCharges
            suspected += outcome.store.charges.filter { $0.kind == .suspected }.count
            XCTAssertEqual(outcome.brokenBounds, 0)
        }
        print("Simulation: watched charges \(split)/\(watched) split, unwatched \(caught)/\(hidden) flagged, split or bounded")
        XCTAssertGreaterThan(watched, 20)
        XCTAssertEqual(split, watched, "Every watched charge starts a new session")
        XCTAssertGreaterThan(hidden, 20)
        XCTAssertEqual(caught, hidden)
        XCTAssertGreaterThan(suspected, 0)
    }

    func testRecordedRidesCarryMoreWeightThanTrips() {
        // The same board, once with its recorded rides, once with those legs only passive.
        var noRides = Options()
        noRides.recorded = 0
        let withRides = seeds.map { Self.simulate(seed: $0).model.rates[2].variance }
        let passiveOnly = seeds.map { Self.simulate(seed: $0, noRides).model.rates[2].variance }
        XCTAssertLessThan(withRides.reduce(0, +), passiveOnly.reduce(0, +))
    }
}
