import Foundation

/// What the skate clock knows about one leg's streets. Without it the clock is the plain pace model.
struct LegTiming: Equatable, Sendable {
    /// Metres climbed, when terrain covers the leg.
    var climb: Double?
}

/// A skated leg's time, in seconds, split by cause.
struct LegSeconds: Equatable, Sendable {
    /// The pace model: cruise, stops and the rider's scale.
    let base: Double
    var hill = 0.0
    var total: Double { base + hill }
    var minutes: Double { total / 60 }
}

extension SkatePace {
    /// Climbing costs 0.8 s per metre above an ordinary 8 m a mile, at most 10% of the riding time.
    static let hillSecondsPerMetre = 0.8
    static let ordinaryClimbPerMile = 8.0
    static let hillShare = 0.1

    /// The mode's cruising speed on this setup, before stops.
    func cruiseMPH(mode: Int) -> Double {
        let speeds = topMPH
        return min(24, speeds[min(max(0, mode), speeds.count - 1)] * factor) * Self.cruise
    }

    func seconds(miles: Double, quality: RouteQuality?, timing: LegTiming?, mode: Int) -> LegSeconds {
        let base = minutes(miles: miles, quality: quality, mode: mode) * 60
        guard let timing, miles > 0 else { return LegSeconds(base: base) }
        let run = 3600 * miles / cruiseMPH(mode: mode)
        let hill = timing.climb.map { climb in
            min(Self.hillShare * run, Self.hillSecondsPerMetre * max(0, climb - Self.ordinaryClimbPerMile * miles))
        } ?? 0
        return LegSeconds(base: base, hill: hill)
    }
}

/// What the plan predicted for one skate leg, kept with the trip's promise until its ride is saved.
struct LegPrediction: Codable, Equatable, Sendable {
    let miles: Double
    /// Pace-model seconds before the rider's scale, plus the hill.
    let base: Double
    /// Weighted car delay before the traffic share.
    let exposure: Double
    let predicted: Double
    let mode: Int
    let setup: Setup
    static let leastSeconds = 60.0
    static let milesTolerance = 0.15

    /// Nil unless the ride is this leg as planned: clean, one mode throughout, the same wheels, over a minute,
    /// and within 15% of the planned miles.
    func check(_ ride: Ride) -> TimingCheck? {
        guard ride.clean, !ride.interrupted, ride.segments == nil, ride.mode == mode, ride.setup.sameParts(as: setup),
              ride.duration > Self.leastSeconds, miles > 0, abs(ride.miles / miles - 1) <= Self.milesTolerance else { return nil }
        return TimingCheck(base: base, exposure: exposure, actual: ride.duration, predicted: predicted, date: ride.end, setup: setup)
    }
}

/// A skate leg's new way from where Coast rerouted it, timed as Plan times a leg (`RerouteRanking.way`).
struct LegReroute: Equatable, Sendable {
    /// Meters of the replaced route still ahead when Coast rerouted.
    let left: Double
    /// The new way's meters.
    let meters: Double
    let base: Double
    let exposure: Double
    let predicted: Double
}

extension LegPrediction {
    /// The leg as rerouted: the share of this prediction already ridden, then the new way. A rerouted ride is then
    /// compared with the way it took, not the way it left, and its 15% check holds it to that.
    func rerouted(_ way: LegReroute) -> LegPrediction {
        let done = miles > 0 ? min(1, max(0, 1 - way.left / 1609.344 / miles)) : 0
        return LegPrediction(miles: miles * done + way.meters / 1609.344, base: base * done + way.base, exposure: exposure * done + way.exposure,
                             predicted: predicted * done + way.predicted, mode: mode, setup: setup)
    }
}

/// A finished skate leg against its prediction, in seconds.
struct TimingCheck: Codable, Equatable, Sendable {
    /// Pace-model and hill seconds before the rider's scale.
    let base: Double
    /// Weighted car delay before the traffic share.
    let exposure: Double
    let actual: Double
    let predicted: Double
    let date: Date
    /// The pace is learned per wheel setup, so a check only teaches its own.
    let setup: Setup
    /// The trip was rerouted mid-leg (S22). Nil in older checks and unrerouted ones.
    var rerouted: Bool?

    /// The median miss over the last 10 legs, in whole minutes, with how many legs it covers. Needs 5.
    static func typicalError(_ checks: [TimingCheck]) -> (minutes: Int, legs: Int)? {
        let recent = checks.suffix(10)
        guard recent.count >= SkateFit.leastLegs else { return nil }
        let misses = recent.map { abs($0.actual - $0.predicted) }.sorted()
        let middle = (misses[(misses.count - 1) / 2] + misses[misses.count / 2]) / 2
        return (max(1, Int((middle / 60).rounded(.up))), recent.count)
    }

    /// "Skate times within 2 min lately (8 trips)"
    static func accuracy(_ checks: [TimingCheck]) -> String? {
        typicalError(checks).map { "Skate times within \($0.minutes) min lately (\($0.legs) trips)" }
    }
}

extension SkatePace {
    /// The all-ride pace, then the scale and traffic share fitted on this setup's timed legs.
    init(history: [Ride], source: String, setup: Setup, timing: [TimingCheck]) {
        self.init(history: history, source: source, setup: setup)
        // A calibration tweak changes measured miles, not how long a leg took, so checks on the same parts still count.
        (scale, alpha) = SkateFit.fit(timing.filter { $0.setup.sameParts(as: setup) }, scale: scale)
    }
}

/// Fits the rider's scale and traffic share together from timed legs, `actual ≈ scale × base + share × exposure`,
/// shrunk toward the priors. Fitting both at once keeps the traffic a past ride met from counting twice.
enum SkateFit {
    /// The joint scale replaces the all-ride scale from this many legs.
    static let leastLegs = 5
    /// Each prior counts as three legs: the median base for the scale, 60 s of exposure for the share.
    static let priorLegs = 3.0
    static let priorExposure = 60.0
    static let scales = 0.6...1.6
    static let shares = 0.0...1.0

    static func fit(_ checks: [TimingCheck], scale prior: Double) -> (scale: Double, share: Double) {
        let legs = Array(checks.suffix(30))
        guard !legs.isEmpty else { return (prior, SkatePace.trafficPrior) }
        let bases = legs.map(\.base).sorted()
        let middle = (bases[(bases.count - 1) / 2] + bases[bases.count / 2]) / 2
        let scaleWeight = priorLegs * middle * middle, shareWeight = priorLegs * priorExposure * priorExposure
        var bb = scaleWeight, be = 0.0, ee = shareWeight, ab = scaleWeight * prior, ae = shareWeight * SkatePace.trafficPrior
        for leg in legs {
            bb += leg.base * leg.base
            be += leg.base * leg.exposure
            ee += leg.exposure * leg.exposure
            ab += leg.actual * leg.base
            ae += leg.actual * leg.exposure
        }
        // Until enough legs, the scale stays the all-ride one and only the share learns.
        guard legs.count >= leastLegs else {
            return (prior, clamp((ae - prior * be) / ee, shares))
        }
        let determinant = bb * ee - be * be
        var share = clamp((bb * ae - be * ab) / determinant, shares)
        var scale = (ab - share * be) / bb
        if !scales.contains(scale) {
            scale = clamp(scale, scales)
            share = clamp((ae - scale * be) / ee, shares)
        }
        return (scale, share)
    }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : range.lowerBound
    }
}
