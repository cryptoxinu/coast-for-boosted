import Foundation

/// When a followed trip ends on its own. A value with no clock, Core
/// Location or UI of its own: fixes and times go in, a reason comes out, so tests drive it with made-up ones.
/// `TripSession` owns every side effect. It asks on each fix, and once more at `deadline`, the earliest time an end
/// could come with no new fix, so a phone in a pocket or a train underground still ends the trip. Nothing polls.
/// Saved with the trip, so a resume after Coast was killed checks the deadline first.
struct TripMonitor: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case arrived, headedAway, overdue, idle, tooLong

        /// After "Trip ended · ".
        var text: String {
            switch self {
            case .arrived: "You’ve arrived"
            case .headedAway: "You headed away"
            case .overdue: "Took much longer than planned"
            case .idle: "No movement"
            case .tooLong: "Trip ran too long"
            }
        }
    }

    /// What the guide knows now, passed with every question, so live delays and transit legs move the deadlines.
    struct Moment: Equatable, Sendable {
        var time: Date
        /// Seconds of delay live data has shown. Extends every deadline.
        var delay: TimeInterval = 0
        /// On a train or bus: its live or scheduled arrival at the stop to get off.
        var rideArrival: Date?
        /// On a train or bus, or at the station waiting for one. Never idle, never headed away.
        var transit = false
    }

    // MARK: Rules. Distances in meters, times in seconds, from the design.

    /// Fixes rougher than this say nothing about progress: the design's 50 m (request audit, 2026-12-17). Arrival's
    /// radius grows with accuracy up to `arriveCap`, so a rougher fix could only widen it past what the design meant.
    static let worstAccuracy = 50.0
    /// Arrived within max(40 m, accuracy) of the destination, never wider than 75 m.
    static let arriveMeters = 40.0
    static let arriveCap = 75.0
    /// Or within 150 m and slower than walking for 20 s. A walk is about 1.4 m/s; a rider looking for the door is
    /// slower, so a walk up the block still counts as on the way.
    static let nearMeters = 150.0
    static let slowSpeed = 0.8
    static let slowFor = 20.0
    /// Headed away: 400 m, or a quarter of the trip, past the nearest point so far, and still growing after 3 min.
    static let awayMeters = 400.0
    static let awayShare = 0.25
    static let awayFor = 180.0
    /// GPS wobble that doesn't count as turning back.
    static let wobble = 25.0
    /// Overdue: planned + max(7 min, 0.75 × planned), unless the remaining distance fell 150 m in the last 5 min.
    static let overdueMinimum = 420.0
    static let overdueShare = 0.75
    static let progressWindow = 300.0
    static let progressMeters = 150.0
    /// On a train or bus: its arrival plus 15 min.
    static let rideGrace = 900.0
    /// Idle: less than 50 m in 20 min, with a fix in the last 5 min to show it.
    static let idleWindow = 1200.0
    static let idleMeters = 50.0
    static let idleRecent = 300.0
    /// Too long: max(3 × planned, planned + 60 min), never past 6 h.
    static let tooLongFactor = 3.0
    static let tooLongExtra = 3600.0
    static let longest = 6 * 3600.0
    /// One sample every 10 s is enough to judge progress, and keeps a saved trip small.
    static let sampleEvery = 10.0

    let destination: Spot
    let started: Date
    /// Planned door-to-door seconds.
    let planned: TimeInterval
    /// Straight-line meters from the start to the destination.
    let straight: Double

    private struct Sample: Codable, Equatable, Sendable {
        let time: Date
        let spot: Spot
        let distance: Double
    }
    private var samples: [Sample]
    private var nearest: Double
    /// Where the distance last stopped falling: headed away counts its 3 min from here. Coming back from the
    /// farthest point since then by more than a wobble starts it again.
    private var trough: Sample
    private var peak: Double
    private var slowSince: Date?
    private var last: Sample?

    init(from origin: Spot, to destination: Spot, started: Date, planned: TimeInterval) {
        self.destination = destination
        self.started = started
        self.planned = max(60, planned)
        let first = Sample(time: started, spot: origin, distance: origin.meters(to: destination))
        straight = first.distance
        samples = [first]
        nearest = first.distance
        trough = first
        peak = first.distance
    }

    // MARK: Questions

    /// A new fix. Arrival and heading away need one; the clock rules are checked too.
    mutating func ingest(_ fix: TripFix, _ moment: Moment) -> Reason? {
        guard (0...Self.worstAccuracy).contains(fix.accuracy), fix.time > (last?.time ?? .distantPast) else { return check(moment) }
        let sample = Sample(time: fix.time, spot: fix.spot, distance: fix.spot.meters(to: destination))
        let speed = fix.speed >= 0 ? fix.speed
            : last.map { sample.spot.meters(to: $0.spot) / max(1, sample.time.timeIntervalSince($0.time)) } ?? .infinity
        record(sample)
        if moment.rideArrival == nil {
            if sample.distance <= min(Self.arriveCap, max(Self.arriveMeters, fix.accuracy)) { return .arrived }
            if sample.distance <= Self.nearMeters, speed < Self.slowSpeed {
                let since = slowSince ?? sample.time
                slowSince = since
                if sample.time.timeIntervalSince(since) >= Self.slowFor { return .arrived }
            } else {
                slowSince = nil
            }
        }
        if !moment.transit, sample.distance - nearest > max(Self.awayMeters, Self.awayShare * straight),
           sample.distance > trough.distance + Self.wobble, sample.time.timeIntervalSince(trough.time) >= Self.awayFor {
            return .headedAway
        }
        return check(moment)
    }

    /// The clock rules alone, for the deadline and a resume.
    func check(_ moment: Moment) -> Reason? {
        let now = moment.time
        if now >= tooLongAt(moment) { return .tooLong }
        if now >= overdueAt(moment), !progressing(at: now) { return .overdue }
        if idle(at: now, moment) { return .idle }
        return nil
    }

    /// The earliest time `check` could end the trip if no fix comes before it.
    func deadline(_ moment: Moment) -> Date {
        let due = overdueAt(moment)
        // Progress only lapses when a sample slides out of the 5 min window.
        let overdue = ([due] + samples.map { $0.time + Self.progressWindow }.filter { $0 > due }).sorted()
            .first { !progressing(at: $0) }
        let idle = moment.transit ? nil : samples.map { $0.time + Self.idleWindow }.filter { $0 > moment.time }.sorted()
            .first { idle(at: $0, moment) }
        return [tooLongAt(moment), overdue, idle].compactMap { $0 }.min()!
    }

    // MARK: Rules

    private func expected(_ moment: Moment) -> TimeInterval { planned + max(0, moment.delay) }

    private func tooLongAt(_ moment: Moment) -> Date {
        let planned = expected(moment)
        return started + min(Self.longest, max(Self.tooLongFactor * planned, planned + Self.tooLongExtra))
    }

    private func overdueAt(_ moment: Moment) -> Date {
        if let arrival = moment.rideArrival { return arrival + Self.rideGrace }
        let planned = expected(moment)
        return started + planned + max(Self.overdueMinimum, Self.overdueShare * planned)
    }

    /// The remaining distance fell by 150 m over the 5 min before `time`, by the samples up to then.
    private func progressing(at time: Date) -> Bool {
        guard let now = samples.last(where: { $0.time <= time }) else { return false }
        let then = samples.last { $0.time <= time - Self.progressWindow } ?? samples[0]
        return then.distance - now.distance >= Self.progressMeters
    }

    private func idle(at time: Date, _ moment: Moment) -> Bool {
        guard !moment.transit, let latest = samples.last(where: { $0.time <= time }), latest.distance > Self.nearMeters,
              time.timeIntervalSince(latest.time) <= Self.idleRecent,
              let anchor = samples.last(where: { $0.time <= time - Self.idleWindow }) else { return false }
        return samples.allSatisfy { $0.time < anchor.time || $0.time > time || $0.spot.meters(to: anchor.spot) < Self.idleMeters }
    }

    private mutating func record(_ sample: Sample) {
        if sample.distance <= trough.distance || sample.distance < peak - Self.wobble {
            trough = sample
            peak = sample.distance
        } else {
            peak = max(peak, sample.distance)
        }
        nearest = min(nearest, sample.distance)
        last = sample
        // One sample per 10 s, plus the newest, which replaces the one before it until 10 s have passed.
        if samples.count >= 2, sample.time.timeIntervalSince(samples[samples.count - 2].time) < Self.sampleEvery {
            samples[samples.count - 1] = sample
        } else {
            samples.append(sample)
        }
        // The windows look back 20 min. One sample older than that anchors them.
        let cutoff = sample.time - Self.idleWindow - Self.sampleEvery
        if let keep = samples.lastIndex(where: { $0.time <= cutoff }), keep > 0 { samples.removeFirst(keep) }
    }
}

/// When a wrong turn may ask Apple Maps for a new route (S22). Requests are spaced 20 s apart and capped at 12 a trip;
/// an offline request backs off, and a throttled one waits out the app's Maps pause, the same one Plan's requests
/// wait for (`MapsPause`). In between, a pointer back. Saved with the trip on each request and
/// failure. Whether the old route is still the way is decided when Apple's answer lands: distance alone
/// can't see a barrier.
struct RerouteGate: Codable, Equatable, Sendable {
    enum Decision: Equatable, Sendable { case pointer, reroute }

    /// Apple's way from here reaches the old route within this: a step back onto it.
    static let rejoinMeters = 60.0
    /// Rejoining is kept over a new route only when no slower than this.
    static let rejoinSlack = 30.0
    static let spacing = 20.0
    static let cap = 12
    /// Offline or timed out: 20 s, doubling, up to this.
    static let longestBackoff = 160.0

    private(set) var asked = 0
    private var last: Date?
    private var failures = 0
    private var retryAt: Date?

    var capped: Bool { asked >= Self.cap }

    func decide(now: Date) -> Decision {
        guard !capped else { return .pointer }
        if let last, now.timeIntervalSince(last) < Self.spacing { return .pointer }
        if let retryAt, now < retryAt { return .pointer }
        return .reroute
    }

    mutating func request(at now: Date) {
        asked += 1
        last = now
    }

    mutating func landed() {
        failures = 0
        retryAt = nil
    }

    /// A throttled request starts or extends `maps`, and the trip waits as long as it says, saved with the trip.
    mutating func failed(_ failure: PlanFailure, at now: Date, maps: MapsPause) {
        failures += 1
        retryAt = failure == .busy ? maps.throttled(at: now) : now + min(Self.longestBackoff, Self.spacing * pow(2, Double(failures - 1)))
    }
}
