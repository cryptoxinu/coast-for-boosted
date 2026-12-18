import Compression
import Foundation

/// A coordinate that can cross actors.
struct Spot: Hashable, Codable, Sendable {
    var lat: Double
    var lon: Double

    func miles(to other: Spot) -> Double { meters(to: other) / 1609.344 }
    func meters(to other: Spot) -> Double {
        let east = (other.lon - lon) * 111_320 * cos((lat + other.lat) / 2 * .pi / 180)
        return hypot(east, (other.lat - lat) * 110_540)
    }
    /// Metres to the nearest point of the segment from `a` to `b`.
    func meters(toSegment a: Spot, _ b: Spot) -> Double {
        let kx = 111_320 * cos(lat * .pi / 180), ky = 110_540.0
        let ax = (a.lon - lon) * kx, ay = (a.lat - lat) * ky
        let dx = (b.lon - a.lon) * kx, dy = (b.lat - a.lat) * ky
        let length = dx * dx + dy * dy
        let t = length > 0 ? min(1, max(0, -(ax * dx + ay * dy) / length)) : 0
        return hypot(ax + t * dx, ay + t * dy)
    }
    /// Degrees clockwise from north.
    func bearing(to other: Spot) -> Double {
        let east = (other.lon - lon) * cos(lat * .pi / 180)
        let angle = atan2(east, other.lat - lat) * 180 / .pi
        return angle < 0 ? angle + 360 : angle
    }

    static func length(_ path: [Spot]) -> Double { zip(path, path.dropFirst()).reduce(0) { $0 + $1.0.meters(to: $1.1) } }

    /// Evenly spaced points, always including both ends.
    static func sample(_ path: [Spot], every step: Double) -> [Spot] {
        guard let first = path.first, let last = path.last else { return [] }
        var result = [first]
        var carry = 0.0
        for (a, b) in zip(path, path.dropFirst()) {
            let length = a.meters(to: b)
            guard length > 0 else { continue }
            var at = step - carry
            while at < length {
                let t = at / length
                result.append(Spot(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t))
                at += step
            }
            carry = length - (at - step)
        }
        if result.last != last { result.append(last) }
        return result
    }

    /// Google’s encoded polyline format, five decimals.
    static func decode(_ text: String) -> [Spot] {
        var result: [Spot] = []
        var lat = 0, lon = 0, value = 0, shift = 0
        var isLatitude = true
        for byte in text.utf8 {
            let bits = Int(byte) - 63
            guard (0..<64).contains(bits), shift < 35 else { return [] }
            value |= (bits & 31) << shift
            shift += 5
            guard bits < 32 else { continue }
            let delta = value & 1 == 1 ? ~(value >> 1) : value >> 1
            if isLatitude { lat += delta } else {
                lon += delta
                result.append(Spot(lat: Double(lat) / 1e5, lon: Double(lon) / 1e5))
            }
            isLatitude.toggle()
            value = 0
            shift = 0
        }
        return result
    }
}

enum StreetKind: String, CaseIterable, Sendable {
    case greenway, protected, painted, shared, avoid, poor

    var title: String {
        switch self {
        case .greenway: "Greenway"
        case .protected: "Protected lane"
        case .painted: "Painted lane"
        case .shared: "Shared street"
        case .avoid: "Unpaved, boardwalk or sidewalk"
        case .poor: "Poor pavement"
        }
    }
}

/// What the skated part of a route runs on, as shares of its distance. The shares don't overlap: each stretch
/// counts once, surface first, so a poor stretch of a painted lane is poor pavement. A greenway is a separate
/// path, so it beats a poor rating that belongs to the road beside it. Anything unmatched is a shared street.
struct RouteQuality: Equatable, Sendable {
    var greenway = 0.0
    /// A protected lane that isn't a greenway.
    var protectedLane = 0.0
    var painted = 0.0
    /// NYC DOT rated it below 4 of 10.
    var poor = 0.0
    /// Unpaved, boardwalk, sidewalk or plaza.
    var unpaved = 0.0

    var shared: Double { max(0, 1 - greenway - protectedLane - painted - poor - unpaved) }
    /// Greenway or protected lane.
    var protected: Double { greenway + protectedLane }
    var lanes: Double { protected + painted }
    var rough: Double { poor + unpaved }

    func share(_ kind: StreetKind) -> Double {
        switch kind {
        case .greenway: greenway
        case .protected: protectedLane
        case .painted: painted
        case .shared: shared
        case .poor: poor
        case .avoid: unpaved
        }
    }

    /// Best surface first, the order the bar and legend use.
    static let order: [StreetKind] = [.greenway, .protected, .painted, .shared, .poor, .avoid]

    /// Whole percentages that add up to 100, largest remainder first. A kind that ends at 0% is left out.
    var percents: [(kind: StreetKind, percent: Int)] { percents(coverage: 1).known }

    /// Whole percentages of the whole skated distance when only `coverage` of it has street data. The kinds
    /// and the unknown rest add up to 100.
    func percents(coverage: Double) -> (known: [(kind: StreetKind, percent: Int)], unknown: Int) {
        let covered = min(1, max(0, coverage))
        let exact = Self.order.map { share($0) * covered * 100 } + [(1 - covered) * 100]
        var whole = exact.map { Int($0.rounded(.down)) }
        let missing = 100 - whole.reduce(0, +)
        let byRemainder = exact.indices.sorted { exact[$0] - Double(whole[$0]) > exact[$1] - Double(whole[$1]) }
        for index in byRemainder.prefix(max(0, missing)) { whole[index] += 1 }
        let known = zip(Self.order, whole).filter { $0.1 > 0 }.map { (kind: $0.0, percent: $0.1) }
        return (known, whole[whole.count - 1])
    }

    /// Legs weighted by their miles.
    static func blend(_ legs: [(quality: RouteQuality, miles: Double)]) -> RouteQuality? {
        let length = legs.reduce(0) { $0 + $1.miles }
        guard length > 0 else { return nil }
        return legs.reduce(RouteQuality()) { sum, leg in
            let w = leg.miles / length
            return RouteQuality(greenway: sum.greenway + leg.quality.greenway * w, protectedLane: sum.protectedLane + leg.quality.protectedLane * w,
                                painted: sum.painted + leg.quality.painted * w, poor: sum.poor + leg.quality.poor * w,
                                unpaved: sum.unpaved + leg.quality.unpaved * w)
        }
    }
}

/// Road quality, 0 to 100, for the skated part of a trip. A project choice.
///
///     score = 100·greenway + 92·protected + 72·painted + 52·shared + 10·poor + 0·unpaved
///             − min(30, 60 × max(0, poor miles + 1.5 × unpaved miles − 0.1))
struct RoadScore: Equatable, Sendable {
    enum Grade: String, Sendable { case great = "Great", good = "Good", fair = "Fair", rough = "Rough" }

    static let values: [StreetKind: Double] = [.greenway: 100, .protected: 92, .painted: 72, .shared: 52, .poor: 10, .avoid: 0]
    /// A block or two of bad pavement costs nothing extra.
    static let graceMiles = 0.1
    static let penaltyPerMile = 60.0
    static let maxPenalty = 30.0
    /// The advice line names rough surface from this length, about three short blocks, so one matched corner stays quiet.
    static let mentionMiles = 0.15

    let value: Int
    let poorMiles: Double
    let unpavedMiles: Double
    /// The share of the skated distance with street data. The score and rough miles come from that part only.
    let coverage: Double

    /// `miles` is the distance `quality` was measured on, which is `coverage` of the skated distance.
    init(_ quality: RouteQuality, miles: Double, coverage: Double = 1) {
        self.coverage = min(1, max(0, coverage))
        let base = RouteQuality.order.reduce(0) { $0 + quality.share($1) * (Self.values[$1] ?? 0) }
        poorMiles = quality.poor * miles
        unpavedMiles = quality.unpaved * miles
        let penalty = min(Self.maxPenalty, Self.penaltyPerMile * max(0, poorMiles + 1.5 * unpavedMiles - Self.graceMiles))
        value = Int(min(100, max(0, base - penalty)).rounded())
    }

    var grade: Grade {
        switch value {
        case 85...: .great
        case 70..<85: .good
        case 50..<70: .fair
        default: .rough
        }
    }

    var roughMiles: Double { poorMiles + unpavedMiles }

    /// One short line when the route has bad surface worth knowing about. Nil under `mentionMiles`.
    func advice(transit: Bool, distance: (Double) -> String) -> String? {
        guard roughMiles >= Self.mentionMiles else { return nil }
        let what = unpavedMiles > poorMiles ? "Unpaved or sidewalk" : "Rough pavement"
        let tail = grade == .rough && transit ? " Consider the transit option." : grade == .rough ? " Ride with care." : ""
        return "\(what) for \(distance(roughMiles))." + tail
    }

    /// "Road quality 86, Great. 60% greenway, 25% protected lane, 15% shared street."
    func spoken(_ quality: RouteQuality) -> String {
        let mix = quality.percents(coverage: coverage)
        let parts = mix.known.map { "\($0.percent)% \($0.kind.title.lowercased())" } + (mix.unknown > 0 ? ["\(mix.unknown)% no street data"] : [])
        return "Road quality \(value), \(grade.rawValue)." + (parts.isEmpty ? "" : " " + parts.joined(separator: ", ") + ".")
    }
}

/// Road safety, 0 to 100, for the skated part of a trip: how much of it runs beside traffic without a lane.
/// An exposure measure from street data, not crash risk. A project choice.
///
///     score = 100·separated + 88·painted lane on a quiet street + 80·quiet street + 50·painted lane on a busy street
///             + 15·busy street without a lane
struct RoadSafety: Equatable, Sendable {
    /// Greenway or protected lane, beside busy traffic or not.
    var separated = 0.0
    var quietLane = 0.0
    var busyLane = 0.0
    var busyNoLane = 0.0
    /// A quiet street without a lane, and any stretch with no match at all.
    var quiet: Double { max(0, 1 - separated - quietLane - busyLane - busyNoLane) }
    var busy: Double { busyLane + busyNoLane }

    /// Legs weighted by their miles.
    static func blend(_ legs: [(safety: RoadSafety, miles: Double)]) -> RoadSafety? {
        let length = legs.reduce(0) { $0 + $1.miles }
        guard length > 0 else { return nil }
        return legs.reduce(RoadSafety()) { sum, leg in
            let w = leg.miles / length
            return RoadSafety(separated: sum.separated + leg.safety.separated * w, quietLane: sum.quietLane + leg.safety.quietLane * w,
                              busyLane: sum.busyLane + leg.safety.busyLane * w, busyNoLane: sum.busyNoLane + leg.safety.busyNoLane * w)
        }
    }
}

struct SafetyScore: Equatable, Sendable {
    enum Grade: String, Sendable { case calm = "Calm", mixed = "Mixed", busy = "Busy" }

    let value: Int
    let safety: RoadSafety
    /// The share of the skated distance with street data, as for `RoadScore`.
    let coverage: Double

    init(_ safety: RoadSafety, coverage: Double = 1) {
        self.safety = safety
        self.coverage = min(1, max(0, coverage))
        let score = 100 * safety.separated + 88 * safety.quietLane + 80 * safety.quiet + 50 * safety.busyLane + 15 * safety.busyNoLane
        value = Int(min(100, max(0, score)).rounded())
    }

    var grade: Grade {
        switch value {
        case 80...: .calm
        case 55..<80: .mixed
        default: .busy
        }
    }

    /// One short line when the mix is worth knowing. Nil for an ordinary mix.
    var note: String? {
        if safety.busyNoLane >= 0.5 { return "Mostly busy roads without bike lanes." }
        if safety.busyNoLane >= 0.25 { return "Some busy roads without bike lanes." }
        if safety.separated >= 0.6 { return "Mostly protected lanes." }
        return nil
    }

    /// "Road safety 22, Busy. Mostly busy roads without bike lanes."
    var spoken: String { "Road safety \(value), \(grade.rawValue)." + (note.map { " " + $0 } ?? "") }
}

/// About 40 m of a route: its surface for road quality, and its lane and traffic for road safety.
struct Stretch: Equatable, Sendable {
    enum Lane: Equatable, Sendable { case separated, painted, none }
    let meters: Double
    let surface: StreetKind
    /// From the bike lanes only, so poor asphalt doesn't erase a lane.
    let lane: Lane
    /// Beside a truck route, a street posted 30 mph or more, or a Vision Zero priority corridor.
    let busy: Bool
}

/// NYC DOT bike routes, pavement ratings and busy roads, packed by Tools/PlanData/build.py.
struct StreetMap: Sendable {
    let lines: [StreetKind: [[Spot]]]
    /// Not drawn: it only feeds road safety.
    let busy: [[Spot]]
    private struct Piece: Sendable { let kind: StreetKind?; let a: Spot; let b: Spot }
    private struct Cell: Hashable, Sendable { let x: Int; let y: Int }
    private let grid: [Cell: [Piece]]
    private let busyGrid: [Cell: [Piece]]
    private static let size = 0.002

    init(data: Data) throws {
        let raw = try JSONDecoder().decode([String: [String]].self, from: data)
        func decode(_ key: String) -> [[Spot]] { (raw[key] ?? []).map(Spot.decode).filter { $0.count > 1 } }
        self.init(lines: Dictionary(uniqueKeysWithValues: StreetKind.allCases.map { ($0, decode($0.rawValue)) }), busy: decode("busy"))
    }

    init(lines: [StreetKind: [[Spot]]], busy: [[Spot]] = []) {
        self.lines = lines
        self.busy = busy
        grid = Self.index(lines.flatMap { kind, paths in paths.map { (kind, $0) } })
        busyGrid = Self.index(busy.map { (nil, $0) })
    }

    private static func index(_ paths: [(StreetKind?, [Spot])]) -> [Cell: [Piece]] {
        var grid: [Cell: [Piece]] = [:]
        for (kind, path) in paths {
            for (a, b) in zip(path, path.dropFirst()) {
                let piece = Piece(kind: kind, a: a, b: b)
                for cell in Set(Spot.sample([a, b], every: 60).map(Self.cell)) { grid[cell, default: []].append(piece) }
            }
        }
        return grid
    }

    private static func cell(_ spot: Spot) -> Cell { Cell(x: Int((spot.lon / size).rounded(.down)), y: Int((spot.lat / size).rounded(.down))) }

    /// The route in stretches of about 40 m. Lanes and busy roads match only when they run the same way as the
    /// route, so crossing one doesn't count. Empty for a path too short to sample.
    func stretches(of path: [Spot]) -> [Stretch] {
        let points = Spot.sample(path, every: 40)
        return zip(points, points.dropFirst()).map { a, b in
            let middle = Spot(lat: (a.lat + b.lat) / 2, lon: (a.lon + b.lon) / 2), bearing = a.bearing(to: b)
            let kinds = Set(nearby(middle, bearing: bearing, in: grid).compactMap(\.kind))
            let lane: Stretch.Lane = kinds.contains(.greenway) || kinds.contains(.protected) ? .separated : kinds.contains(.painted) ? .painted : .none
            return Stretch(meters: a.meters(to: b), surface: Self.surface(kinds), lane: lane, busy: !nearby(middle, bearing: bearing, in: busyGrid).isEmpty)
        }
    }

    /// Road quality and road safety in one pass over the stretches.
    func profile(of path: [Spot]) -> (quality: RouteQuality, safety: RoadSafety)? { Self.profile(stretches(of: path)) }

    static func profile(_ stretches: [Stretch]) -> (quality: RouteQuality, safety: RoadSafety)? {
        guard !stretches.isEmpty else { return nil }
        let total = Double(stretches.count)
        func share(_ test: (Stretch) -> Bool) -> Double { Double(stretches.filter(test).count) / total }
        let quality = RouteQuality(greenway: share { $0.surface == .greenway }, protectedLane: share { $0.surface == .protected },
                                   painted: share { $0.surface == .painted }, poor: share { $0.surface == .poor },
                                   unpaved: share { $0.surface == .avoid })
        let safety = RoadSafety(separated: share { $0.lane == .separated }, quietLane: share { $0.lane == .painted && !$0.busy },
                                busyLane: share { $0.lane == .painted && $0.busy }, busyNoLane: share { $0.lane == .none && $0.busy })
        return (quality, safety)
    }

    func quality(of path: [Spot]) -> RouteQuality? { profile(of: path)?.quality }

    /// One kind per stretch. Unpaved first, then greenway (a separate path, so a poor rating nearby is the road's),
    /// then poor pavement, which applies to any lane painted or built on that road.
    static func surface(_ kinds: Set<StreetKind>) -> StreetKind {
        [.avoid, .greenway, .poor, .protected, .painted].first(where: kinds.contains) ?? .shared
    }

    private func nearby(_ spot: Spot, bearing: Double, in grid: [Cell: [Piece]]) -> [Piece] {
        let home = Self.cell(spot)
        var found: [Piece] = []
        for x in home.x - 1...home.x + 1 {
            for y in home.y - 1...home.y + 1 {
                for piece in grid[Cell(x: x, y: y)] ?? [] {
                    let turn = abs(piece.a.bearing(to: piece.b) - bearing).truncatingRemainder(dividingBy: 180)
                    if min(turn, 180 - turn) < 30, spot.meters(toSegment: piece.a, piece.b) < 18 { found.append(piece) }
                }
            }
        }
        return found
    }
}

/// USGS 3DEP ground elevation on a grid of roughly 100 m.
struct Terrain: Sendable {
    private struct File: Decodable {
        let west, south, east, north: Double
        let columns, rows: Int
        let deflate: String
    }
    let west, south, east, north: Double
    private let columns, rows: Int
    private let cells: [UInt8]

    /// Deck height is the published clearance. Ground data shows the water under the East River and Newtown Creek
    /// spans, and reach is half the total length: Brooklyn, Manhattan, Williamsburg, Queensboro, Pulaski, Kosciuszko.
    /// The George Washington's deck runs level from bluff to bluff along `level`, its ends 1 km either side of
    /// midspan. Only the stretch of route that stays on that line is on the deck: the Hudson River Greenway
    /// passes under it at the water's edge. The line is the centre of the bridge's roadways in the bundled NYC data
    /// (PlanStreets.json `busy`, NYC DOT truck routes): a least-squares fit through the twelve span pieces between
    /// the Manhattan approach and the state line, which sit 7–10 m either side of it, bearing 284.7°. The NYC data
    /// stops at the state line, so the New Jersey half is the same line continued. The bike path in the same data
    /// runs 16 m north of it.
    private static let bridges: [(middle: Spot, deck: Double, reach: Double, level: (Spot, Spot)?)] = [
        (Spot(lat: 40.7064, lon: -73.9971), 39, 917, nil), (Spot(lat: 40.7037, lon: -73.9881), 41, 1045, nil),
        (Spot(lat: 40.7148, lon: -73.9759), 41, 1114, nil), (Spot(lat: 40.7557, lon: -73.9515), 40, 1135, nil),
        (Spot(lat: 40.7392, lon: -73.9525), 12, 430, nil), (Spot(lat: 40.7277, lon: -73.9291), 27, 918, nil),
        (Spot(lat: 40.8517, lon: -73.9527), 65, 1000, (Spot(lat: 40.84940, lon: -73.94121), Spot(lat: 40.85395, lon: -73.96419)))
    ]
    /// How far a route point may sit from a level deck's centre line and still be on it: half the deck, the walkway
    /// and a sampling step's slack.
    private static let deckWidth = 50.0
    /// A route leaves a level deck only after this many sampled points in a row off its line, so one stray point
    /// (a jog in the route's geometry) doesn't drop the rest of the crossing to the river.
    private static let offDeckPoints = 2

    init?(data: Data) {
        guard let file = try? JSONDecoder().decode(File.self, from: data),
              let packed = Data(base64Encoded: file.deflate) else { return nil }
        let size = file.columns * file.rows
        guard size > 0, size < 4_000_000 else { return nil }
        var cells = [UInt8](repeating: 255, count: size)
        let written = packed.withUnsafeBytes { source in
            compression_decode_buffer(&cells, size, source.bindMemory(to: UInt8.self).baseAddress!, packed.count,
                                      nil, COMPRESSION_ZLIB)
        }
        guard written == size else { return nil }
        (west, south, east, north) = (file.west, file.south, file.east, file.north)
        (columns, rows) = (file.columns, file.rows)
        self.cells = cells
    }

    func contains(_ spot: Spot) -> Bool {
        (west..<east).contains(spot.lon) && (south..<north).contains(spot.lat)
    }

    func elevation(at spot: Spot) -> Double? {
        guard contains(spot) else { return nil }
        let x = (spot.lon - west) / (east - west) * Double(columns) - 0.5
        let y = (north - spot.lat) / (north - south) * Double(rows) - 0.5
        let left = Int(x.rounded(.down)), top = Int(y.rounded(.down))
        var total = 0.0, weight = 0.0
        for (dx, wx) in [(0, 1 - (x - Double(left))), (1, x - Double(left))] {
            for (dy, wy) in [(0, 1 - (y - Double(top))), (1, y - Double(top))] {
                let column = left + dx, row = top + dy
                guard (0..<columns).contains(column), (0..<rows).contains(row) else { continue }
                let value = cells[row * columns + column]
                if value != 255 { total += (Double(value) - 10) * wx * wy; weight += wx * wy }
            }
        }
        return weight > 0.3 ? total / weight : nil
    }

    /// Total climb and descent in metres, and the share of the route with known height. Off the grid or on
    /// water away from a known bridge, height is unknown.
    func climb(along path: [Spot]) -> (up: Double, down: Double, covered: Double)? {
        guard path.count > 1 else { return nil }
        let points = Spot.sample(path, every: 60)
        var heights = points.map(elevation)
        var known = heights.map { $0 != nil }
        for bridge in Self.bridges {
            // Each pass within 200 m of midspan is one crossing, so a leg over the bridge and back has two.
            var crossings: [Int] = []
            var nearest: Int?
            for index in points.indices {
                if points[index].meters(to: bridge.middle) < 200 {
                    if nearest.map({ points[index].meters(to: bridge.middle) < points[$0].meters(to: bridge.middle) }) ?? true { nearest = index }
                } else if let found = nearest {
                    crossings.append(found)
                    nearest = nil
                }
            }
            if let nearest { crossings.append(nearest) }
            guard !crossings.isEmpty else { continue }
            // Water under the deck is the bridge, so the route's height there is known.
            for index in points.indices where points[index].meters(to: bridge.middle) < bridge.reach { known[index] = true }
            for near in crossings {
                heights[near] = bridge.deck
                // On a level deck, the run of points around midspan that stays on the deck line, within reach, is raised.
                guard let (a, b) = bridge.level else { continue }
                for step in [-1, 1] {
                    var index = near + step, last = near, off = 0
                    while points.indices.contains(index), points[index].meters(to: bridge.middle) < bridge.reach {
                        if points[index].meters(toSegment: a, b) < Self.deckWidth { last = index; off = 0 } else { off += 1 }
                        if off >= Self.offDeckPoints { break }
                        index += step
                    }
                    for index in stride(from: near, through: last, by: step) {
                        heights[index] = max(heights[index] ?? bridge.deck, bridge.deck)
                    }
                }
            }
        }
        var up = 0.0, down = 0.0
        var anchor: Double?
        // Ignore wiggles under 3 m. They are grid noise, not hills.
        for height in heights.compactMap({ $0 }) {
            guard let last = anchor else { anchor = height; continue }
            guard abs(height - last) >= 3 else { continue }
            if height > last { up += height - last } else { down += last - height }
            anchor = height
        }
        return (up, down, Double(known.filter { $0 }.count) / Double(points.count))
    }
}
