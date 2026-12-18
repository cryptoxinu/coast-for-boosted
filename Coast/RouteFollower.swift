import Foundation

// Matches location fixes to the frozen route: progress, the next cue, arrival, GPS gaps, detours and
// rejoining. A value type with no clock or radio of its own, so fake fix sequences drive it in tests.
// Distances are Coast's first NYC choices; tune them on rides.

/// A turn or the arrival on the accepted route.
struct RouteCue: Codable, Equatable, Sendable {
    enum Turn: String, Codable, Sendable { case straight, slightLeft, left, sharpLeft, slightRight, right, sharpRight, uTurn, arrive }
    /// The Apple step it came from.
    let ordinal: Int
    /// Meters along the route where the maneuver is.
    let along: Double
    let turn: Turn
    /// Apple's instruction, kept as it was given.
    let text: String
}

enum CueStage: String, Codable, Sendable { case approach, now }

enum FollowEvent: Equatable, Sendable {
    case cue(RouteCue, CueStage)
    case offRoute, backOnRoute, uncertain, arrived
}

/// The route in local meters east and north of its first point, with distance along it at each vertex.
struct RouteIndex: Sendable {
    struct Match { let along: Double; let offset: Double }

    let path: [Spot]
    private let origin: Spot
    private let points: [SIMD2<Double>]
    private let cumulative: [Double]
    var length: Double { cumulative.last ?? 0 }

    init(_ path: [Spot]) {
        self.path = path
        origin = path.first ?? Spot(lat: 0, lon: 0)
        let scale = cos(origin.lat * .pi / 180)
        let origin = origin
        points = path.map { SIMD2(($0.lon - origin.lon) * 111_320 * scale, ($0.lat - origin.lat) * 110_540) }
        var total = 0.0, sums = [0.0]
        for (a, b) in zip(points, points.dropFirst()) {
            total += hypot(b.x - a.x, b.y - a.y)
            sums.append(total)
        }
        cumulative = sums
    }

    private func local(_ spot: Spot) -> SIMD2<Double> {
        SIMD2((spot.lon - origin.lon) * 111_320 * cos(origin.lat * .pi / 180), (spot.lat - origin.lat) * 110_540)
    }

    /// The nearest point of each segment between `low` and `high` meters along, nearest first.
    func matches(_ spot: Spot, from low: Double = 0, to high: Double = .infinity) -> [Match] {
        let p = local(spot)
        var found: [Match] = []
        for i in points.indices.dropLast() where cumulative[i + 1] >= low && cumulative[i] <= high {
            let a = points[i], b = points[i + 1], span = cumulative[i + 1] - cumulative[i]
            guard span > 0 else { continue }
            let d = b - a
            let t = min(1, max(0, ((p - a) * d).sum() / (span * span)))
            let along = min(high, max(low, cumulative[i] + t * span))
            let q = a + d * ((along - cumulative[i]) / span)
            found.append(Match(along: along, offset: hypot(p.x - q.x, p.y - q.y)))
        }
        return found.sorted { $0.offset < $1.offset }
    }

    func spot(at along: Double) -> Spot {
        guard let i = cumulative.indices.dropLast().last(where: { cumulative[$0] <= along }), i + 1 < path.count else {
            return along <= 0 ? path.first ?? origin : path.last ?? origin
        }
        let span = cumulative[i + 1] - cumulative[i]
        let t = span > 0 ? min(1, (along - cumulative[i]) / span) : 0
        let a = path[i], b = path[i + 1]
        return Spot(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t)
    }

    /// The line between two distances along it, for drawing the done and remaining parts.
    func slice(from low: Double, to high: Double) -> [Spot] {
        guard high > low else { return [] }
        let inside = path.indices.filter { cumulative[$0] > low && cumulative[$0] < high }.map { path[$0] }
        return [spot(at: low)] + inside + [spot(at: high)]
    }
}

struct RouteFollower: Sendable {
    enum Phase: Equatable, Sendable { case acquiring, following, uncertain, offRoute, arrived }

    /// Fixes rougher than this can't tell one street from the next.
    static let worstAccuracy = 25.0
    /// Fixes older than this describe where the rider was, not where they are.
    static let oldest = 6.0
    /// No good fix for this long pauses turns, as in a tunnel or under a bridge deck.
    static let silence = 8.0
    /// Close enough to the line to join or rejoin it.
    static let joinMeters = 20.0
    /// Farther than this, or twice the fix's accuracy, is a stray (S22). Two strays at least 8 s apart, while
    /// moving faster than 1.5 m/s and not closing on the line, are off route. A stop at a light never is.
    static let strayMeters = 35.0
    static let strayFor = 8.0
    static let movingSpeed = 1.5
    /// A cue counts as passed this far beyond its maneuver.
    static let passMeters = 5.0

    let index: RouteIndex
    let cues: [RouteCue]
    let walking: Bool
    private(set) var phase = Phase.acquiring
    private(set) var along = 0.0
    /// The newest fix that matched, for the map's dot.
    private(set) var fix: TripFix?
    /// Meters per second along the line, from the last two matches.
    private(set) var speed = 0.0
    private var lastTime: Date?
    private var lastGood: Date?
    private var furthest = 0.0
    private var joining: RouteIndex.Match?
    private var strays: [(time: Date, offset: Double, spot: Spot)] = []
    private var arriving = 0
    private var said: Set<String> = []

    init(route: FrozenRoute) {
        index = RouteIndex(route.path)
        walking = route.walking
        cues = Self.cues(route, index)
    }

    var remaining: Double { max(0, index.length - along) }
    var progress: Double { index.length > 0 ? min(1, along / index.length) : 0 }
    var next: RouteCue? { phase == .arrived ? nil : cues.first { $0.along > along + Self.passMeters } }
    var toNext: Double? { next.map { $0.along - along } }
    /// Turn prompts and haptics are given only while matched.
    var guiding: Bool { phase == .following && strays.isEmpty }

    // MARK: Fixes

    mutating func ingest(_ fix: TripFix, now: Date) -> [FollowEvent] {
        guard phase != .arrived else { return [] }
        let age = now.timeIntervalSince(fix.time)
        guard (-1...Self.oldest).contains(age), fix.time > lastTime ?? .distantPast else { return check(now: now) }
        lastTime = fix.time
        guard (0...Self.worstAccuracy).contains(fix.accuracy) else { return check(now: now) }
        let elapsed = lastGood.map { fix.time.timeIntervalSince($0) } ?? 0
        switch phase {
        case .acquiring, .offRoute, .uncertain: return join(fix, elapsed: elapsed)
        case .following: return follow(fix, elapsed: elapsed)
        case .arrived: return []
        }
    }

    /// Call when time passes without fixes. Says once that the line is uncertain.
    mutating func check(now: Date) -> [FollowEvent] {
        guard phase == .following, let lastGood, now.timeIntervalSince(lastGood) > Self.silence else { return [] }
        phase = .uncertain
        joining = nil
        strays = []
        return [.uncertain]
    }

    /// Two consistent fixes near the line join it. After a gap the search stays near where the rider was.
    private mutating func join(_ fix: TripFix, elapsed: Double) -> [FollowEvent] {
        let local = phase == .uncertain
        let window = local ? (along - 50, along + reach(elapsed, fix)) : (0, index.length)
        guard let best = pick(index.matches(fix.spot, from: window.0, to: window.1), near: local ? along : nil),
              best.offset <= max(Self.joinMeters, fix.accuracy) else { joining = nil; return [] }
        // Two in a row, moving forward along the line, so one lucky fix near a crossing doesn't count.
        guard let first = joining, best.along >= first.along - Self.passMeters, best.along - first.along <= reach(elapsed, fix) else {
            joining = best
            return []
        }
        let was = phase
        joining = nil
        phase = .following
        settle(best, fix, elapsed: elapsed)
        furthest = along
        // Turns behind the rider are passed, never spoken late.
        for cue in cues where cue.along <= along + Self.passMeters { said.formUnion(["\(cue.ordinal)a", "\(cue.ordinal)n"]) }
        return (was == .offRoute ? [.backOnRoute] : []) + cueEvents() + arrival(fix)
    }

    private mutating func follow(_ fix: TripFix, elapsed: Double) -> [FollowEvent] {
        let found = index.matches(fix.spot, from: max(0, along - 30), to: along + reach(elapsed, fix))
        guard let best = pick(found, near: along) else { return [] }
        if best.offset > max(Self.strayMeters, 2 * fix.accuracy) {
            let previous = strays.last
            // Heading back to the line: not a detour yet.
            if let previous, best.offset < previous.offset - Self.passMeters { strays = [] }
            strays.append((fix.time, best.offset, fix.spot))
            lastGood = fix.time
            let speed = fix.speed >= 0 ? fix.speed
                : previous.map { fix.spot.meters(to: $0.spot) / max(1, fix.time.timeIntervalSince($0.time)) } ?? 0
            guard strays.count >= 2, fix.time.timeIntervalSince(strays[0].time) >= Self.strayFor, speed > Self.movingSpeed else { return [] }
            return leave()
        }
        strays = []
        settle(best, fix, elapsed: elapsed)
        if along < furthest - Self.strayMeters { return leave() }
        furthest = max(furthest, along)
        return cueEvents() + arrival(fix)
    }

    private mutating func leave() -> [FollowEvent] {
        phase = .offRoute
        strays = []
        joining = nil
        arriving = 0
        return [.offRoute]
    }

    /// Nearest match, unless another part of the line far along it is about as near: two decks, a hairpin or
    /// parallel streets. Then the one nearest where the rider was, or none at all when there's nowhere to start.
    private func pick(_ found: [RouteIndex.Match], near: Double?) -> RouteIndex.Match? {
        guard let best = found.first else { return nil }
        let rivals = found.filter { $0.offset <= best.offset + 8 && abs($0.along - best.along) > 40 }
        guard !rivals.isEmpty else { return best }
        guard let near else { return found.filter { $0.offset <= best.offset + 8 }.min { $0.along < $1.along } }
        return ([best] + rivals).min { abs($0.along - near) < abs($1.along - near) }
    }

    /// How far along the line the rider could plausibly have gone since the last good fix.
    private func reach(_ elapsed: Double, _ fix: TripFix) -> Double {
        30 + max(0, elapsed) * (walking ? 4 : 13) + fix.accuracy
    }

    private mutating func settle(_ match: RouteIndex.Match, _ fix: TripFix, elapsed: Double) {
        if let lastGood = self.lastGood, phase == .following, elapsed >= 1, lastGood < fix.time {
            speed = max(0, match.along - along) / elapsed
        }
        along = match.along
        self.fix = fix
        lastGood = fix.time
    }

    // MARK: Cues

    /// About twelve seconds out, within limits that suit a board or a walk. Then once more at the corner.
    private var approachMeters: Double { walking ? min(35, max(12, speed * 12)) : min(100, max(30, speed * 12)) }
    private var nowMeters: Double { walking ? 8 : 15 }

    private mutating func cueEvents() -> [FollowEvent] {
        guard guiding else { return [] }
        for cue in cues where cue.along <= along + Self.passMeters { said.formUnion(["\(cue.ordinal)a", "\(cue.ordinal)n"]) }
        guard let cue = next else { return [] }
        let distance = cue.along - along
        // Arrival has its own event, so the arrive cue is said once, on approach.
        if distance <= nowMeters, cue.turn != .arrive, said.insert("\(cue.ordinal)n").inserted {
            said.insert("\(cue.ordinal)a")
            return [.cue(cue, .now)]
        }
        if distance <= approachMeters, said.insert("\(cue.ordinal)a").inserted { return [.cue(cue, .approach)] }
        return []
    }

    /// Two good fixes on the last stretch, near the routed end.
    private mutating func arrival(_ fix: TripFix) -> [FollowEvent] {
        guard phase == .following, remaining <= 20, fix.spot.meters(to: index.spot(at: index.length)) <= 25 else {
            arriving = 0
            return []
        }
        arriving += 1
        guard arriving >= 2 else { return [] }
        phase = .arrived
        return [.arrived]
    }

    // MARK: Building

    /// Each Apple step starts at its maneuver. Its first point is found on the line in order; a step that
    /// can't be placed makes no cue rather than a guessed one. The turn comes from the line's own bend there.
    static func cues(_ route: FrozenRoute, _ index: RouteIndex) -> [RouteCue] {
        var result: [RouteCue] = [], after = 0.0
        for (ordinal, step) in route.steps.enumerated() where ordinal > 0 && !step.instructions.isEmpty {
            guard let start = step.path.first,
                  let match = index.matches(start, from: after).filter({ $0.offset <= 15 }).min(by: { $0.along < $1.along }) else { continue }
            after = match.along
            let last = ordinal == route.steps.count - 1 && match.along >= index.length - 30
            result.append(RouteCue(ordinal: ordinal, along: match.along, turn: last ? .arrive : turn(index, at: match.along),
                                   text: step.instructions))
        }
        if result.last?.turn != .arrive {
            result.append(RouteCue(ordinal: route.steps.count, along: index.length, turn: .arrive, text: "Arrive"))
        }
        return result
    }

    static func turn(_ index: RouteIndex, at along: Double) -> RouteCue.Turn {
        let here = index.spot(at: along)
        let before = index.spot(at: max(0, along - 20)), after = index.spot(at: min(index.length, along + 20))
        guard before != here, after != here else { return .straight }
        var change = here.bearing(to: after) - before.bearing(to: here)
        if change > 180 { change -= 360 } else if change < -180 { change += 360 }
        switch abs(change) {
        case ..<20: return .straight
        case ..<45: return change > 0 ? .slightRight : .slightLeft
        case ..<135: return change > 0 ? .right : .left
        case ..<170: return change > 0 ? .sharpRight : .sharpLeft
        default: return .uTurn
        }
    }
}
