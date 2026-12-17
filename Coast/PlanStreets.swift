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

/// NYC DOT bike routes and pavement ratings, packed by Tools/PlanData/build.py.
struct StreetMap: Sendable {
    let lines: [StreetKind: [[Spot]]]
    private struct Piece: Sendable { let kind: StreetKind; let a: Spot; let b: Spot }
    private struct Cell: Hashable, Sendable { let x: Int; let y: Int }
    private let grid: [Cell: [Piece]]
    private static let size = 0.002

    init(data: Data) throws {
        let raw = try JSONDecoder().decode([String: [String]].self, from: data)
        self.init(lines: Dictionary(uniqueKeysWithValues: StreetKind.allCases.map { kind in
            (kind, (raw[kind.rawValue] ?? []).map(Spot.decode).filter { $0.count > 1 })
        }))
    }

    init(lines: [StreetKind: [[Spot]]]) {
        self.lines = lines
        var grid: [Cell: [Piece]] = [:]
        for (kind, paths) in lines {
            for path in paths {
                for (a, b) in zip(path, path.dropFirst()) {
                    let piece = Piece(kind: kind, a: a, b: b)
                    for cell in Set(Spot.sample([a, b], every: 60).map(Self.cell)) { grid[cell, default: []].append(piece) }
                }
            }
        }
        self.grid = grid
    }

    private static func cell(_ spot: Spot) -> Cell { Cell(x: Int((spot.lon / size).rounded(.down)), y: Int((spot.lat / size).rounded(.down))) }

    /// Match only lanes that run the same way as the route, so crossing a bike lane doesn’t count.
    func quality(of path: [Spot]) -> RouteQuality? {
        let points = Spot.sample(path, every: 40)
        guard points.count > 1 else { return nil }
        var counts: [StreetKind: Double] = [:]
        for (a, b) in zip(points, points.dropFirst()) {
            let middle = Spot(lat: (a.lat + b.lat) / 2, lon: (a.lon + b.lon) / 2)
            counts[Self.surface(nearby(middle, bearing: a.bearing(to: b))), default: 0] += 1
        }
        let total = Double(points.count - 1)
        func share(_ kind: StreetKind) -> Double { (counts[kind] ?? 0) / total }
        return RouteQuality(greenway: share(.greenway), protectedLane: share(.protected), painted: share(.painted),
                            poor: share(.poor), unpaved: share(.avoid))
    }

    /// One kind per stretch. Unpaved first, then greenway (a separate path, so a poor rating nearby is the road's),
    /// then poor pavement, which applies to any lane painted or built on that road.
    static func surface(_ kinds: Set<StreetKind>) -> StreetKind {
        [.avoid, .greenway, .poor, .protected, .painted].first(where: kinds.contains) ?? .shared
    }

    private func nearby(_ spot: Spot, bearing: Double) -> Set<StreetKind> {
        let home = Self.cell(spot)
        var kinds: Set<StreetKind> = []
        for x in home.x - 1...home.x + 1 {
            for y in home.y - 1...home.y + 1 {
                for piece in grid[Cell(x: x, y: y)] ?? [] where !kinds.contains(piece.kind) {
                    let turn = abs(piece.a.bearing(to: piece.b) - bearing).truncatingRemainder(dividingBy: 180)
                    if min(turn, 180 - turn) < 30, Self.distance(spot, piece.a, piece.b) < 18 { kinds.insert(piece.kind) }
                }
            }
        }
        return kinds
    }

    private static func distance(_ p: Spot, _ a: Spot, _ b: Spot) -> Double {
        let kx = 111_320 * cos(p.lat * .pi / 180), ky = 110_540.0
        let ax = (a.lon - p.lon) * kx, ay = (a.lat - p.lat) * ky
        let dx = (b.lon - a.lon) * kx, dy = (b.lat - a.lat) * ky
        let length = dx * dx + dy * dy
        let t = length > 0 ? min(1, max(0, -(ax * dx + ay * dy) / length)) : 0
        return hypot(ax + t * dx, ay + t * dy)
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

    /// Ground data shows the river under these spans. Deck height is the published clearance.
    private static let bridges: [(middle: Spot, deck: Double)] = [
        (Spot(lat: 40.7064, lon: -73.9971), 39), (Spot(lat: 40.7037, lon: -73.9881), 41),
        (Spot(lat: 40.7148, lon: -73.9759), 41), (Spot(lat: 40.7557, lon: -73.9515), 40)
    ]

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

    /// Total climb and descent in metres, or nil when the route leaves the covered area.
    func climb(along path: [Spot]) -> (up: Double, down: Double)? {
        guard path.count > 1, path.allSatisfy(contains) else { return nil }
        let points = Spot.sample(path, every: 60)
        var heights = points.map(elevation)
        for bridge in Self.bridges {
            let near = points.indices.min { points[$0].meters(to: bridge.middle) < points[$1].meters(to: bridge.middle) }
            if let near, points[near].meters(to: bridge.middle) < 200 { heights[near] = bridge.deck }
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
        return (up, down)
    }
}
