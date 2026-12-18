import Foundation

/// What a trip adds to the owner's usual energy use. Climb and descent are metres for the whole leg.
struct TripConditions: Equatable, Sendable {
    var climb = 0.0
    var descent = 0.0
    var celsius: Double?
    var headwindMPH = 0.0
    /// False when part of the skating has no elevation data, so `climb` and `descent` may miss a hill.
    var hillsKnown = true
    /// Stops and restarts traffic adds to this leg. Only ever adds use, and never mirrors onto the way back.
    var extraRestarts = 0.0

    var reversed: TripConditions {
        TripConditions(climb: descent, descent: climb, celsius: celsius, headwindMPH: -headwindMPH, hillsKnown: hillsKnown)
    }
}

/// Battery points, with the uncertainty as a standard deviation of the logarithm.
struct TripUsage: Codable, Equatable, Sendable {
    var percent: Double
    var spread: Double

    /// One rate estimate drives every leg, so errors add up instead of averaging out.
    static func + (a: TripUsage, b: TripUsage) -> TripUsage {
        let total = a.percent + b.percent
        guard total > 0 else { return TripUsage(percent: 0, spread: max(a.spread, b.spread)) }
        return TripUsage(percent: total, spread: (a.percent * a.spread + b.percent * b.spread) / total)
    }
}

/// The only thing the planner needs from an energy model. A per-ride analysis can replace `RangeModel`.
protocol TripEnergy: Sendable {
    var modeCount: Int { get }
    /// `charge` is the level the trip starts from, so the charge bands it crosses apply. Nil uses a typical pack.
    func usage(miles: Double, mode: Int, conditions: TripConditions, charge: Double?) -> TripUsage?
}

/// A starting range the owner set by hand, and the mode it describes.
struct ChosenRange: Codable, Equatable, Sendable {
    let miles: Double
    let mode: Int
}

struct RangeEstimate: Equatable, Sendable {
    /// Miles left before the reserve, with the 80% band around it.
    let miles: Double
    let low: Double
    let high: Double
    /// Miles from 100% to empty.
    let full: Double
    /// The original Boosted app's figure from 100% to empty on stock wheels. Nil for an unknown pack.
    let rated: Double?
    /// The original app's figure at this charge and reserve, to set beside `miles`.
    let ratedLeft: Double?
    /// Recorded rides and passive trips the whole model learned from, across modes and wheels.
    let rides: Int
    let trips: Int
    let confidence: RangeModel.Confidence
    /// When the newest ride or passive trip the model learned from ended.
    let learned: Date?
}

/// Coast's one range model: a small Kalman filter over log(points per mile). It starts from the original
/// Boosted app's formula and learns a shared board offset, per-mode and per-wheel deviations, the charge level
/// and the cold, from recorded rides and passive trips.
struct RangeModel: TripEnergy, Equatable {
    enum Origin: Equatable, Sendable { case rides(Int), scaled(from: Int), otherSetups, rated, chosen }
    enum Confidence: String, Equatable, Sendable { case learning = "Learning", good = "Good", precise = "Precise" }
    struct Rate: Equatable, Sendable {
        let percentPerMile: Double
        /// What the model still doesn't know about log(points per mile).
        let variance: Double
        /// For a typical trip: the model's doubt plus the board's own trip-to-trip scatter.
        let spread: Double
        let origin: Origin
        /// What the samples added, counted in clean recorded rides of the reference length.
        let effective: Double
        var miles: Double { 100 / percentPerMile }
        var samples: Int { if case .rides(let count) = origin { count } else { 0 } }
        var confidence: Confidence {
            let doubt = variance.squareRoot()
            return doubt > 0.09 ? .learning : doubt > 0.045 ? .good : .precise
        }
    }

    /// The range formula decompiled from the original app. Its ratio is the pack against the SR pack,
    /// so in Eco a ratio of 1 gives the SR's rated 7 miles.
    enum Boosted {
        /// From the capacity count when it reads plausibly, else the model's rated range for its pack.
        static func ratio(capacity: UInt32?, model: BoardModel?, pack: Int? = nil) -> Double? {
            if let capacity, (1_500_000...8_000_000).contains(capacity) {
                return Double(capacity) / (capacity >= 3_000_000 ? 2_000_000 : 2_400_000)
            }
            return model?.ratedMiles(pack: pack).map { $0 / BoardModel.standardMiles }
        }

        /// Full-charge miles at the app's default riding style and no hills. Weight barely matters here:
        /// 70 lb moves Hyper by 1.4%, so Coast doesn't ask for it.
        static func miles(mode: Int, ratio: Double, pounds: Double = 170) -> Double {
            ratio * (9.307 - 1.0949 * Double(mode + 1) - 0.007478 * pounds * 10 / 100)
        }
    }

    // Priors and project choices. Spreads are log units.
    static let boardSpread = 0.15
    static let rideSpread = 0.12
    static let spreadPerMode = 0.12
    static let modeCorrelation = 0.6
    static let setupSpread = 0.10
    static let bandSpread = 0.05
    static let coldSpread = 0.5
    /// Extra doubt for every passive trip: charging between connections can't be seen.
    static let tripSpread = 0.18
    static let referenceMiles = 3.0
    /// Drift per square root of 30 days: the shared offset (pack aging, season) and, slower, the rest.
    static let boardAging = 0.02
    static let slowAging = 0.01
    /// Extra doubt at 0%, shrinking to none at 20%: the gauge may not be linear near empty.
    static let lowChargeSpread = 0.10
    /// Huber thresholds in standard deviations. Passive trips that look too efficient get the tight one.
    static let huber = 1.5
    /// Bounds on the learned scatter, so a run of identical rides can't claim perfection.
    static let leastScatter = 0.04
    /// Battery health compares against the first month only once that month has this many samples.
    static let firstMonthSamples = 5
    static let mostScatter = 0.35
    static let optimisticHuber = 0.75
    static let passes = 4
    /// 100% to 0% spends 30 points in each of the two lower charge bands.
    private static let fullShares = (mid: 0.3, low: 0.3)
    private static let mass = 88.0
    private static let rolling = 0.015 * mass * 9.81
    private static let drag = 0.5 * 1.2 * 0.55
    /// Average push spent speeding up again after stops.
    private static let restarts = 6.0
    /// Forecast wind is measured 10 m up in the open. Streets feel about a third of it.
    private static let streetWind = 0.35
    private static let typicalClimbPerMile = 8.0
    /// Extra doubt when part of the route has no elevation data: an unseen bridge is about this much of a trip.
    static let unknownHills = 0.1

    let rates: [Rate]
    let rated: [Double]?
    /// How far off past predictions were, as log(actual / predicted). Widens or narrows the band.
    var misses: [Double] = []
    /// Trip-to-trip scatter of log(points per mile) on a trip of the reference length, learned from residuals.
    let scatter: Double
    /// How strongly the cold curve applies. Starts at 1, the curve in `coldLoss`.
    let coldScale: Double
    let coldDoubt: Double
    /// Learned log corrections for 30–60% and below 30%, against above 60%.
    let bands: [Double]
    let rides: Int
    let trips: Int
    /// Today's range over the first month's, same mode and wheels, both in mild weather. Nil before 30 days and 8 samples, 5 in the first month.
    let health: Double?
    let learned: Date?
    private let packWh: Double
    /// Top speed per mode, for the air the rider pushes.
    private let topMPH: [Double]
    /// Wheel and pulley speed against stock, for the air the rider pushes.
    private let factor: Double
    /// The cold term of the weather the recent samples were ridden in. `rates` include it, so Board's range is for
    /// the conditions the rider has been riding in, and a forecast charges only the difference. A sample without a
    /// temperature counts as mild: the fit can't see its cold, so a forecast's cold is charged in full rather than
    /// risk promising a winter rider too much.
    let typicalCold: Double
    /// Full-charge miles per mode in mild weather: what a hand-set range describes, like the prior it replaces.
    let mildMiles: [Double]
    var modeCount: Int { rates.count }

    /// `chosen` is a starting range the rider set by hand. It describes the mode it names.
    /// `model` is the shown model, nil before one is detected. Top speeds follow `setup.model`.
    /// `now` ages the estimate to today; nil stops at the newest sample.
    init(history: [Ride], trips passive: [CalibrationTrip] = [], source: String, setup: Setup, modes: Int,
         current: Int? = nil, capacity: UInt32? = nil, model: BoardModel? = nil, pack: Int? = nil,
         chosen: ChosenRange? = nil, now: Date? = nil) {
        let speeds = setup.model.topMPH
        topMPH = speeds
        let count = min(max(0, modes), speeds.count)
        let known = Boosted.ratio(capacity: capacity, model: model, pack: pack)
        // An unknown pack counts as the small one, so a guess can't promise too much.
        let ratio = known ?? 1
        packWh = 95 * ratio
        factor = setup.factor
        rated = known.map { ratio in (0..<count).map { Boosted.miles(mode: $0, ratio: ratio) } }
        // Different gearing changes the mode's real top speed, and with it the air the rider pushes.
        func prior(_ mode: Int, _ wheels: Setup) -> Double {
            100 / Boosted.miles(mode: mode, ratio: ratio) * Self.force(speeds[mode], speed: wheels.factor) / Self.force(speeds[mode])
        }
        let anchor = count > 0 ? min(max(0, current ?? 2), count - 1) : 0
        let scale = chosen.flatMap { $0.miles > 0 && count > 0 ? 100 / $0.miles / prior(min(max(0, $0.mode), count - 1), setup) : nil } ?? 1

        // Rides and trips on today's parts count at today's calibration, so a calibration tweak keeps the learning.
        let samples = Self.samples(history.filter { $0.source == source }.map { $0.measured(for: setup) },
                                   trips: passive.filter { $0.source == source }.map { $0.measured(for: setup) })
            .filter { $0.mode < count }
        var setups = [setup]
        for sample in samples where !setups.contains(sample.setup) { setups.append(sample.setup) }
        let layout = Layout(modes: count, setups: setups.count)
        let fit = Fit(samples, layout: layout, setups: setups, scale: scale, now: now) { log(prior($0.mode, $0.setup)) }

        scatter = fit.scatter
        coldScale = fit.state.mean[layout.cold]
        coldDoubt = fit.state.cov[layout.cold * layout.size + layout.cold].squareRoot()
        bands = [fit.state.mean[layout.mid], fit.state.mean[layout.low]]
        rides = samples.filter { $0.kind == .ride }.reduce(0) { $0 + $1.count }
        trips = samples.filter { $0.kind == .trip }.reduce(0) { $0 + $1.count }
        learned = samples.last?.date
        let recent = Self.recentCold(samples, now: now)
        typicalCold = recent
        /// A typical trip in `mode` on today's setup, ridden in weather with this cold term.
        func typical(_ mode: Int, cold: Double = recent) -> [(Int, Double)] {
            [(0, 1), (layout.mode(mode), 1), (layout.setup(0), 1), (layout.mid, Self.fullShares.mid), (layout.low, Self.fullShares.low)]
                + (cold > 0 ? [(layout.cold, cold)] : [])
        }
        let here = (0..<count).map { mode in samples.filter { $0.mode == mode && $0.setup == setup }.reduce(0) { $0 + $1.count } }
        rates = (0..<count).map { mode in
            let h = typical(mode)
            let variance = fit.state.variance(h)
            let origin: Origin
            if here[mode] > 0 { origin = .rides(here[mode]) }
            else if let near = here.indices.filter({ here[$0] > 0 }).min(by: { abs($0 - mode) < abs($1 - mode) }) {
                origin = .scaled(from: near)
            } else { origin = samples.isEmpty ? (chosen == nil ? .rated : .chosen) : .otherSetups }
            let information = 1 / variance - 1 / fit.prior.variance(h)
            return Rate(percentPerMile: exp(log(prior(mode, setup)) + fit.state.value(h)), variance: variance,
                        spread: (variance + fit.scatter * fit.scatter).squareRoot(), origin: origin,
                        effective: max(0, information) * fit.scatter * fit.scatter)
        }
        mildMiles = (0..<count).map { mode in 100 / exp(log(prior(mode, setup)) + fit.state.value(typical(mode, cold: 0))) }
        // A month with few samples still leans on the prior, which would read as a change in the pack. Both are
        // compared in mild weather: what the fit learns about the cold is the season, not the pack.
        if samples.count >= 8, let first = samples.first?.date, let early = fit.early, count > 0,
           samples.filter({ $0.date.timeIntervalSince(first) <= 30 * 86400 }).count >= Self.firstMonthSamples {
            let h = typical(anchor, cold: 0)
            health = exp(early.value(h) - fit.state.value(h))
        } else { health = nil }
    }

    /// One observation of log(points per mile).
    struct Sample: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case ride, trip }
        let rate: Double
        let spent: Int
        var count = 1
        var kind = Kind.ride
        var date = Date.distantPast
        var mode = 0
        var setup = Setup()
        /// Points spent between 30 and 60%, and below 30%.
        var midPoints = 0.0
        var lowPoints = 0.0
        /// The most charge, in points, that could have been added unseen.
        var hidden = 0.0
        var celsius: Double?
        var miles: Double { Double(spent) / rate }
    }

    /// Oldest first. Rides and trips too short to measure alone are added together, per mode and wheels,
    /// until they use 10 points.
    static func samples(_ history: [Ride], trips: [CalibrationTrip] = []) -> [Sample] {
        struct Part { let kind: Sample.Kind; let mode: Int; let setup: Setup; let miles: Double; let initial: Int
                      let remaining: Int; let hidden: Double; let date: Date; let alone: Bool; let celsius: Double? }
        var parts: [Part] = history.flatMap { ride -> [Part] in
            let steady = !ride.interrupted && ride.clean && ride.duration > 0 && ride.miles / ride.duration * 3600 <= 45
            let celsius = ride.celsius.flatMap { Ride.temperatures.contains($0) ? $0 : nil }
            // A ride that changed mode teaches each mode from its own stretch.
            if let segments = ride.segments {
                guard steady else { return [] }
                return segments.indices.map { index in
                    let start = segments[index], next = segments.indices.contains(index + 1) ? segments[index + 1] : nil
                    let ticks = (next?.ticks ?? ride.ticks) - start.ticks, remaining = next?.battery ?? ride.remaining
                    let miles = ride.setup.miles(ticks: Double(ticks))
                    return Part(kind: .ride, mode: start.mode, setup: ride.setup, miles: miles, initial: start.battery,
                                remaining: remaining, hidden: 0, date: ride.end, alone: start.battery - remaining >= 10 && miles >= 0.5,
                                celsius: celsius)
                }
            }
            guard let mode = ride.mode else { return [] }
            let short = steady && (0..<10).contains(ride.spent) && ride.miles >= 0.2
            guard ride.eligible || short else { return [] }
            return [Part(kind: .ride, mode: mode, setup: ride.setup, miles: ride.miles, initial: ride.initial,
                         remaining: ride.remaining, hidden: 0, date: ride.end, alone: ride.eligible, celsius: celsius)]
        }
        parts += trips.map { trip in
            Part(kind: .trip, mode: trip.mode, setup: trip.setup, miles: trip.miles, initial: trip.initial,
                 remaining: trip.remaining, hidden: trip.hidden, date: trip.end, alone: trip.spent >= 10,
                 celsius: trip.celsius.flatMap { Ride.temperatures.contains($0) ? $0 : nil })
        }
        var result: [Sample] = []
        var pools: [(key: Part, parts: [Part])] = []
        func sample(_ group: [Part]) -> Sample? {
            let spent = group.reduce(0) { $0 + $1.initial - $1.remaining }, miles = group.reduce(0) { $0 + $1.miles }
            guard spent > 0, miles > 0, (1...25).contains(miles * 100 / Double(spent)), let first = group.first else { return nil }
            let shares = group.map { bandPoints(from: $0.initial, to: $0.remaining) }
            // A pool's temperature is its parts' average by points spent. A part without one counts as mild, as the fit treats it.
            let celsius = group.contains { $0.celsius != nil }
                ? group.reduce(0) { $0 + Double($1.initial - $1.remaining) * ($1.celsius ?? Self.mild) } / Double(spent) : nil
            return Sample(rate: Double(spent) / miles, spent: spent, count: group.count, kind: first.kind,
                          date: group.map(\.date).max() ?? first.date, mode: first.mode, setup: first.setup,
                          midPoints: shares.reduce(0) { $0 + $1.mid }, lowPoints: shares.reduce(0) { $0 + $1.low },
                          hidden: group.reduce(0) { $0 + $1.hidden }, celsius: celsius)
        }
        for part in parts.sorted(by: { $0.date > $1.date }) {
            if part.alone {
                if let one = sample([part]) { result.append(one) }
                continue
            }
            let found = pools.firstIndex { $0.key.kind == part.kind && $0.key.mode == part.mode && $0.key.setup == part.setup }
            if found == nil { pools.append((part, [])) }
            let index = found ?? pools.count - 1
            pools[index].parts.append(part)
            if pools[index].parts.reduce(0, { $0 + $1.initial - $1.remaining }) >= 10 {
                if let pooled = sample(pools[index].parts) { result.append(pooled) }
                pools[index].parts = []
            }
        }
        return result.sorted { $0.date < $1.date }
    }

    static func bandPoints(from initial: Int, to remaining: Int) -> (mid: Double, low: Double) {
        (Double(max(0, min(initial, 60) - max(remaining, 30))), Double(max(0, min(initial, 30) - max(remaining, 0))))
    }

    /// Push needed at the cruising speed of a mode with top speed `top`, in newtons. Only ratios of this are used.
    private static func force(_ top: Double, speed: Double = 1, headwind: Double = 0) -> Double {
        let air = max(0, top * 0.75 * 0.44704 * speed + headwind)
        return rolling + restarts + drag * air * air
    }

    /// One extra stop and restart at the mode's cruise on this setup: ½·m·v², through 75% drive efficiency, less 35% back from regen.
    private static func restartJoules(_ top: Double, speed factor: Double) -> Double {
        let speed = top * 0.75 * 0.44704 * factor
        return 0.5 * mass * speed * speed * (1 / 0.75 - 0.35)
    }

    /// Below this the cold starts to cost.
    static let mild = 20.0
    /// What the recent samples' weather costs, as `coldTerm`: their average by points spent over the 30 days before
    /// `now`, or before the newest sample when `now` is nil. A sample without a temperature counts as mild, and so
    /// does a month with no samples: after a long break, last winter's weather says nothing about today's.
    static func recentCold(_ samples: [Sample], now: Date? = nil) -> Double {
        guard let anchor = now ?? samples.last?.date else { return 0 }
        let recent = samples.filter { anchor.timeIntervalSince($0.date) <= 30 * 86400 }
        let points = recent.reduce(0.0) { $0 + Double($1.spent) }
        guard points > 0 else { return 0 }
        return recent.reduce(0.0) { $0 + Double($1.spent) * coldTerm($1.celsius) } / points
    }

    /// Capacity lost to cold: half of the generic −18 °C figure, because the pack starts warm and heats in use.
    static func coldLoss(_ celsius: Double?) -> Double {
        guard let celsius, celsius < mild else { return 0 }
        return min(0.25, 0.25 * (mild - celsius) / 38)
    }

    /// The cold curve in log units, the term the model scales by `coldScale`.
    static func coldTerm(_ celsius: Double?) -> Double { -log(1 - coldLoss(celsius)) }

    /// Trip-to-trip scatter partly averages out over distance, so a longer trip says more. The square root
    /// keeps one long ride from outvoting several ordinary ones.
    static func lengthFactor(_ miles: Double) -> Double { (referenceMiles / min(12, max(1, miles))).squareRoot() }

    /// A forecast's cold is charged against the weather the rates were learned in, `typicalCold`.
    func usage(miles: Double, mode: Int, conditions: TripConditions, charge: Double? = nil) -> TripUsage? {
        guard rates.indices.contains(mode), miles.isFinite, miles >= 0 else { return nil }
        let rate = rates[mode]
        let top = topMPH[mode]
        let wind = Self.force(top, speed: factor, headwind: conditions.headwindMPH * Self.streetWind * 0.44704) / Self.force(top, speed: factor)
        let cold = conditions.celsius.map { Self.coldTerm($0) - typicalCold } ?? 0
        let joulesPerPoint = packWh * 36
        let up = Self.mass * 9.81 / 0.75 / joulesPerPoint
        let down = Self.mass * 9.81 * 0.35 / joulesPerPoint
        let usual = miles * Self.typicalClimbPerMile
        // Learned rides already include ordinary hills. Charge only for the excess.
        let hills = max(0, conditions.climb * up - conditions.descent * down - usual * (up - down))
        let restarts = max(0, conditions.extraRestarts) * Self.restartJoules(top, speed: factor) / joulesPerPoint
        let typical = (miles * rate.percentPerMile * wind + hills + restarts) * exp(coldScale * cold)
        var percent = typical, empty = 0.0
        if let charge {
            // As Board's range does: the bands this trip spends, then the gauge's doubt near empty. Converges in a few steps.
            for _ in 0..<4 { percent = typical * exp(band(from: charge, to: charge - percent)) }
            empty = Self.lowChargeSpread * max(0, 20 - (charge - percent)) / 20
        }
        var doubt = rate.variance + scatter * scatter * Self.lengthFactor(miles) + pow(cold * coldDoubt, 2) + pow((wind - 1) / 3, 2)
        doubt += empty * empty + (conditions.hillsKnown ? 0 : Self.unknownHills * Self.unknownHills)
        return TripUsage(percent: percent, spread: settled(doubt.squareRoot()))
    }

    /// The learned charge-band correction, in log units, for charge spent from `top` down to `bottom`,
    /// against the typical full pack the rates describe.
    private func band(from top: Double, to bottom: Double) -> Double {
        // A trip that would run past empty spends only what is left.
        let bottom = max(0, bottom), used = top - bottom
        let mid = max(0, min(top, 60) - max(bottom, 30)), low = max(0, min(top, 30) - max(bottom, 0))
        let shares = used > 0 ? (mid: mid / used, low: low / used) : Self.fullShares
        return (shares.mid - Self.fullShares.mid) * bands[0] + (shares.low - Self.fullShares.low) * bands[1]
    }

    /// Past misses replace the assumed error as they add up.
    private func settled(_ spread: Double) -> Double {
        let recent = misses.suffix(10)
        guard recent.count >= 3 else { return spread }
        let squares = recent.reduce(0) { $0 + min(0.5, abs($1)) * min(0.5, abs($1)) }
        return ((3 * spread * spread + squares) / Double(3 + recent.count)).squareRoot()
    }

    /// Miles left above the reserve in one mode, for the dashboard, widgets and planner. Without `celsius`, in the
    /// weather of the recent rides, as `usage` without a forecast.
    func range(mode: Int, charge: Int, reserve: Int, celsius: Double? = nil) -> RangeEstimate? {
        guard rates.indices.contains(mode) else { return nil }
        let rate = rates[mode], cold = celsius.map { Self.coldTerm($0) - typicalCold } ?? 0
        let top = min(100, max(0, charge)), bottom = min(top, max(0, reserve))
        let usable = Double(top - bottom)
        // The learned charge-band corrections for the part of the pack this range uses.
        let miles = usable / (rate.percentPerMile * exp(band(from: Double(top), to: Double(bottom)) + coldScale * cold))
        let empty = Self.lowChargeSpread * Double(max(0, 20 - top)) / 20
        let doubt = rate.variance + scatter * scatter * Self.lengthFactor(miles) + pow(cold * coldDoubt, 2) + empty * empty
        let edge = exp(1.28 * settled(doubt.squareRoot()))
        return RangeEstimate(miles: miles, low: miles / edge, high: miles * edge, full: rate.miles,
                             rated: rated?[mode], ratedLeft: rated.map { $0[mode] * usable / 100 },
                             rides: rides, trips: trips, confidence: rate.confidence, learned: learned)
    }
}

/// Where each term sits in the filter's state: shared offset, modes, wheel setups, two charge bands, cold.
private struct Layout {
    let modes: Int
    let setups: Int
    var size: Int { 1 + modes + setups + 3 }
    func mode(_ index: Int) -> Int { 1 + index }
    func setup(_ index: Int) -> Int { 1 + modes + index }
    var mid: Int { 1 + modes + setups }
    var low: Int { mid + 1 }
    var cold: Int { mid + 2 }
}

/// A multivariate normal over the state, updated one scalar observation at a time.
private struct Gaussian {
    var mean: [Double]
    var cov: [Double]
    let size: Int

    func value(_ h: [(Int, Double)]) -> Double {
        var total = 0.0
        for (index, weight) in h { total += weight * mean[index] }
        return total
    }

    func variance(_ h: [(Int, Double)]) -> Double {
        var total = 0.0
        for (a, x) in h { for (b, y) in h { total += x * y * cov[a * size + b] } }
        return total
    }

    /// The Kalman update for one scalar observation. Buffers keep debug builds fast enough to test.
    mutating func update(_ h: [(Int, Double)], observed: Double, noise: Double) {
        let n = size, innovation = observed - value(h)
        var gain = [Double](repeating: 0, count: n)
        cov.withUnsafeMutableBufferPointer { c in
            gain.withUnsafeMutableBufferPointer { k in
                for (column, weight) in h { for row in 0..<n { k[row] += c[row * n + column] * weight } }
                var total = noise
                for (index, weight) in h { total += weight * k[index] }
                mean.withUnsafeMutableBufferPointer { m in
                    for row in 0..<n {
                        let scaled = k[row] / total
                        m[row] += scaled * innovation
                        for column in 0..<n { c[row * n + column] -= scaled * k[column] }
                    }
                }
            }
        }
    }

    /// Process noise: older knowledge fades with time instead of being dropped.
    mutating func age(days: Double, layout: Layout) {
        guard days > 0 else { return }
        let months = days / 30
        cov[0] += RangeModel.boardAging * RangeModel.boardAging * months
        let slow = RangeModel.slowAging * RangeModel.slowAging * months
        // Modes and setups sit together, from index 1.
        for index in 1...(layout.modes + layout.setups) { cov[index * size + index] += slow }
    }
}

private typealias Row = (h: [(Int, Double)], y: Double, fixed: Double, length: Double, trip: Bool)

/// Replays every sample oldest to newest, four times, reweighting outliers and relearning the scatter.
private struct Fit {
    let prior: Gaussian
    private(set) var state: Gaussian
    private(set) var early: Gaussian?
    private(set) var scatter = RangeModel.rideSpread

    init(_ samples: [RangeModel.Sample], layout: Layout, setups: [Setup], scale: Double, now: Date?,
         offset: (RangeModel.Sample) -> Double) {
        let n = layout.size
        var mean = [Double](repeating: 0, count: n), cov = [Double](repeating: 0, count: n * n)
        mean[0] = log(scale)
        mean[layout.cold] = 1
        cov[0] = RangeModel.boardSpread * RangeModel.boardSpread
        for a in 0..<layout.modes {
            for b in 0..<layout.modes {
                cov[layout.mode(a) * n + layout.mode(b)] = RangeModel.spreadPerMode * RangeModel.spreadPerMode *
                    pow(RangeModel.modeCorrelation, Double(abs(a - b)))
            }
        }
        for k in 0..<layout.setups { cov[layout.setup(k) * n + layout.setup(k)] = RangeModel.setupSpread * RangeModel.setupSpread }
        for index in [layout.mid, layout.low] { cov[index * n + index] = RangeModel.bandSpread * RangeModel.bandSpread }
        cov[layout.cold * n + layout.cold] = RangeModel.coldSpread * RangeModel.coldSpread
        prior = Gaussian(mean: mean, cov: cov, size: n)
        state = prior

        let rows: [Row] = samples.map { sample in
            let spent = Double(sample.spent)
            var h: [(Int, Double)] = [(0, 1), (layout.mode(sample.mode), 1), (layout.setup(setups.firstIndex(of: sample.setup) ?? 0), 1)]
            if sample.midPoints > 0 { h.append((layout.mid, sample.midPoints / spent)) }
            if sample.lowPoints > 0 { h.append((layout.low, sample.lowPoints / spent)) }
            if sample.celsius != nil, RangeModel.coldTerm(sample.celsius) > 0 { h.append((layout.cold, RangeModel.coldTerm(sample.celsius))) }
            // Two whole-number readings each round by up to half a point.
            let rounding = Double(sample.count) / 6 / (spent * spent)
            var quality = 0.0
            if sample.kind == .trip {
                let share = sample.hidden / spent
                let bias = share <= 0.1 ? 0 : log(1 + share) * log(1 + share) / 3
                quality = RangeModel.tripSpread * RangeModel.tripSpread + bias
            }
            return (h, log(sample.rate) - offset(sample), rounding + quality, RangeModel.lengthFactor(sample.miles), sample.kind == .trip)
        }
        var weights = [Double](repeating: 1, count: rows.count)
        let first = samples.first?.date
        // Start from a robust guess: each sample's deviation from the prior.
        if !rows.isEmpty {
            reweight(rows, residuals: rows.map { $0.y - prior.value($0.h) }, weights: &weights)
        }
        for pass in 0..<RangeModel.passes {
            var g = prior, last = first, monthOne: Gaussian?
            let variance = scatter * scatter
            for (index, row) in rows.enumerated() {
                let date = samples[index].date
                if let last { g.age(days: date.timeIntervalSince(last) / 86400, layout: layout) }
                if monthOne == nil, let first, date.timeIntervalSince(first) > 30 * 86400 { monthOne = g }
                g.update(row.h, observed: row.y, noise: (variance * row.length + row.fixed) / weights[index])
                last = date
            }
            state = g
            early = monthOne
            guard pass < RangeModel.passes - 1, !rows.isEmpty else { break }
            reweight(rows, residuals: rows.map { $0.y - g.value($0.h) }, weights: &weights)
        }
        if let now, let last = samples.last?.date { state.age(days: now.timeIntervalSince(last) / 86400, layout: layout) }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    /// Relearns the scatter and the Huber weights from residuals. The scatter uses a median, not a mean
    /// of squares, so the odd sample being judged can't widen its own allowance.
    private mutating func reweight(_ rows: [Row], residuals raw: [Double], weights: inout [Double]) {
        // Centred on their median, so a lone sample that disagrees with the prior isn't treated as an outlier:
        // only disagreement between samples is.
        let middle = Self.median(raw)
        let residuals = raw.map { $0 - middle }
        // Only recorded rides teach the scatter: a passive trip's extra doubt is an assumption, and subtracting
        // it from a residual would make the scatter look smaller than it is.
        let typical = rows.indices.filter { !rows[$0].trip }.map { index in
            (max(0, residuals[index] * residuals[index] - rows[index].fixed) / rows[index].length).squareRoot()
        }
        let robust = typical.isEmpty ? 0 : Self.median(typical) * 1.4826
        let n = Double(typical.count), pseudo = 2.0
        let blended = ((pseudo * RangeModel.rideSpread * RangeModel.rideSpread + n * robust * robust) / (pseudo + n)).squareRoot()
        scatter = min(RangeModel.mostScatter, max(RangeModel.leastScatter, blended))
        weights = rows.indices.map { index in
            let row = rows[index], r = residuals[index]
            let z = abs(r) / (scatter * scatter * row.length + row.fixed).squareRoot()
            let limit = row.trip && r < 0 ? RangeModel.optimisticHuber : RangeModel.huber
            return z <= limit ? 1 : limit / z
        }
    }
}

extension CalibrationTrip {
    /// This passive trip's miles at `setup`'s calibration, when it was ridden on the same parts, as `Ride.measured(for:)`.
    func measured(for setup: Setup) -> CalibrationTrip {
        guard self.setup.sameParts(as: setup), self.setup.calibration != setup.calibration, self.setup.calibration > 0 else { return self }
        var parts = self.setup
        parts.calibration = setup.calibration
        return CalibrationTrip(source: source, setup: parts, mode: mode, miles: miles * setup.calibration / self.setup.calibration,
                               initial: initial, remaining: remaining, start: start, end: end, hidden: hidden, celsius: celsius)
    }
}

/// Skating time from the mode's speed, traffic lights on the route, and how this rider compares.
struct SkatePace: Equatable, Sendable {
    // Project assumptions. NYC has about 15 to 20 blocks to the mile, so stops cost more than speed gains.
    static let cruise = 0.8
    static let streetDelay = 1.2
    static let openDelay = 0.2
    /// Wheel and pulley speed compared with stock.
    var factor = 1.0
    /// Below 1 is faster than the model.
    var scale = 1.0
    var rides = 0
    var topMPH = BoardModel.sharedTopMPH
    /// The share of a driver's congestion delay this rider loses too. See `SkatePace.seconds`.
    var alpha = SkatePace.trafficPrior
    /// The prior share. A Coast assumption.
    static let trafficPrior = 0.5

    init(factor: Double = 1, scale: Double = 1) { self.factor = factor; self.scale = scale }

    init(history: [Ride], source: String, setup: Setup) {
        factor = setup.factor
        topMPH = setup.model.topMPH
        let measured: [Ride] = history.map { $0.measured(for: setup) }
        let logs = measured.filter {
            $0.source == source && $0.setup == setup && $0.clean && !$0.interrupted && $0.segments == nil && $0.miles >= 0.5
                && $0.duration > 60 && $0.mode != nil
        }.sorted { $0.start > $1.start }.prefix(15).compactMap { ride -> Double? in
            let ratio = log(ride.duration / 60 / minutes(miles: ride.miles, quality: nil, mode: ride.mode ?? 2))
            // More than about twice the expected time means a stop along the way, not a slow rider.
            return abs(ratio) < 0.7 ? ratio : nil
        }
        rides = logs.count
        scale = exp(logs.reduce(0, +) / Double(logs.count + 2))
    }

    func minutes(miles: Double, quality: RouteQuality?, mode: Int) -> Double {
        let top = topMPH[min(max(0, mode), topMPH.count - 1)]
        let open = quality?.greenway ?? 0
        return miles * (60 / (min(24, top * factor) * Self.cruise) + open * Self.openDelay + (1 - open) * Self.streetDelay) * scale
    }
    func mph(mode: Int) -> Double { 60 / minutes(miles: 1, quality: nil, mode: mode) }
}

extension BoardSession {
    /// Rides from this board, newest first.
    var ownRides: [Ride] { prefs.rides.filter(owns).sorted { $0.start > $1.start } }

    /// Whether `ride` was recorded on this board.
    func owns(_ ride: Ride) -> Bool {
        guard let key = recordKey else { return false }
        return ride.source == key || ride.source.hasPrefix(key + "/")
    }
    /// Passive trips from this board, newest first.
    private var ownTrips: [CalibrationTrip] {
        guard let key = savedID?.uuidString, !demo else { return [] }
        return calibrationTrips.filter { $0.source.hasPrefix(key + "/") }.sorted { $0.end > $1.end }
    }
    /// The last reading, if it came from the saved board.
    private var savedReading: LastReading? { lastReading.flatMap { $0.board == savedID ? $0 : nil } }
    /// Offline, the pack ID can't be read: the one saved with the last reading, else the latest ride's or passive trip's.
    var rangeSource: String { connected ? source : savedReading?.source ?? ownRides.first?.source ?? ownTrips.first?.source ?? source }
    var lastRide: Ride? { ownRides.first }
    /// Offline, the mode the board last reported, else the latest ride's or passive trip's.
    var lastMode: Int? {
        board.selection ?? (connected ? nil : savedReading?.mode) ?? ownRides.first?.mode ?? ownTrips.first?.mode
    }

    /// The home screen's range: live, or from the last reading while the board is away, so the number
    /// doesn't vanish between connections. Nil while connected until battery and mode are read.
    var shownRange: (estimate: RangeEstimate, live: Bool)? {
        if let live = rangeEstimate { return (live, true) }
        guard !connected, let charge = lastReading?.battery, let mode = lastMode, modeSlots?.contains(mode) ?? true,
              let away = rangeModel.range(mode: mode, charge: charge, reserve: prefs.reserve) else { return nil }
        return (away, false)
    }
    /// What Wheel settings calls automatic: the mode the estimate is for and its mild-weather full-charge miles, inside
    /// the stepper's bounds. Saving it as a hand-set range then changes nothing, in any season.
    var automaticRange: ChosenRange {
        let model = rangeModel
        let mode = min(lastMode ?? 2, max(0, model.modeCount - 1))
        let miles = model.mildMiles.indices.contains(mode) ? model.mildMiles[mode] : 10
        return ChosenRange(miles: min(Preferences.chosenMiles.upperBound, max(Preferences.chosenMiles.lowerBound, miles)), mode: mode)
    }
    /// The mode numbers this board has, live or from its saved record, as in `Snapshot.modeValues`. Nil before either is known.
    var modeSlots: [Int]? {
        guard let count = board.byte(.modeCount) ?? baseline?.modeCount ?? prefs.shownModel?.modeCount else { return nil }
        return count == 2 ? [0, 2] : Array(0..<min(count, Snapshot.modes.count))
    }

    /// Built from what the phone already knows. Reading it never contacts the board. It carries this board's trip
    /// checks as misses, the way Plan does, so Board, the widget, the Watch and Plan show one band for one board.
    var rangeModel: RangeModel {
        var model = fittedRange
        model.misses = tripChecks.map(\.miss)
        return model
    }

    /// The fit replays every ride four times, so it is cached on its inputs and aged on the hour, not on every reading.
    private var fittedRange: RangeModel {
        let count = board.byte(.modeCount) ?? baseline?.modeCount
        // Two modes are Beginner and Expert, numbers 0 and 2, so the model needs three slots.
        let modes = count.map { $0 == 2 ? 3 : $0 } ?? ownRides.compactMap(\.mode).max().map { $0 + 1 }
            ?? prefs.shownModel?.modeCount ?? 3
        let inputs = RangeInputs(rides: prefs.rides, trips: calibrationTrips, source: rangeSource, setup: prefs.setup,
                                 modes: modes, current: lastMode, capacity: board.capacityCount,
                                 model: prefs.shownModel, pack: board.packCode ?? ownRides.first?.pack, chosen: prefs.chosenRange,
                                 hour: RangeInputs.hour(clock()))
        if let cached = rangeCache, cached.inputs == inputs { return cached.model }
        let model = RangeModel(history: inputs.rides, trips: inputs.trips, source: inputs.source, setup: inputs.setup,
                               modes: inputs.modes, current: inputs.current, capacity: inputs.capacity, model: inputs.model,
                               pack: inputs.pack, chosen: inputs.chosen, now: inputs.hour)
        rangeCache = (inputs, model)
        rangeFits += 1
        return model
    }
}

/// Everything `RangeModel` is built from. Equal inputs give an equal model, so it is built once.
struct RangeInputs: Equatable {
    let rides: [Ride]
    let trips: [CalibrationTrip]
    let source: String
    let setup: Setup
    let modes: Int
    let current: Int?
    let capacity: UInt32?
    let model: BoardModel?
    let pack: Int?
    let chosen: ChosenRange?
    /// The model ages by the day, so the start of the hour is close enough and keeps readings from refitting it.
    let hour: Date

    static func hour(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 3600).rounded(.down) * 3600)
    }
}
