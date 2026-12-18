import Foundation
@testable import Coast

/// Small synthetic timetables for cases lane A's compiled fixtures don't cover: the B46 with its own trip keys and the
/// 3 beside it, the 45 s boundary, corruption and random networks. Lane A's fixtures are read through `laneA`.
enum TransitFixtures {
    typealias W = TimetableWriter

    /// Local New York time on a service day, counted from its GTFS origin: "25:10" is 01:10 the next morning.
    static func at(_ day: Int32, _ time: String) -> Date {
        ServiceDay(value: day).origin.addingTimeInterval(TimeInterval(W.seconds(time)))
    }

    static func map(_ writers: [TimetableWriter], at date: Date) throws -> TransitMap {
        let parts = try writers.enumerated().map { try Timetable(data: $1.data(), generation: "fixture\($0)") }
        guard let map = TransitMap(parts: parts, at: date) else { throw TimetableError("no part covers the date") }
        return map
    }

    /// A map over lane A's compiled fixtures (Tests/Fixtures/Timetable).
    static func laneA(_ names: [String], at date: Date) throws -> TransitMap {
        guard let map = TransitMap(parts: try names.map(LaneAFixtures.timetable), at: date) else {
            throw TimetableError("no part covers the date")
        }
        return map
    }

    /// A lane A fixture with `flags` added to the trips that start at `start` seconds.
    static func flagging(_ name: String, start: Int, flags: UInt16) throws -> Timetable {
        var data = try Timetable.inflate(Data(contentsOf: LaneAFixtures.url(name)))
        func u32(_ at: Int) -> Int { Int(data[at]) | Int(data[at + 1]) << 8 | Int(data[at + 2]) << 16 | Int(data[at + 3]) << 24 }
        let table = (0..<u32(32)).map { 64 + $0 * 16 }
        guard let row = table.first(where: { String(decoding: data[$0..<($0 + 4)], as: UTF8.self) == "TRIP" }) else {
            throw TimetableError("no TRIP section")
        }
        for trip in 0..<u32(row + 12) where Int32(truncatingIfNeeded: UInt32(u32(u32(row + 4) + trip * 16))) == Int32(start) {
            let at = u32(row + 4) + trip * 16 + 14
            let value = (UInt16(data[at]) | UInt16(data[at + 1]) << 8) | flags
            data[at] = UInt8(value & 0xFF)
            data[at + 1] = UInt8(value >> 8)
        }
        return try Timetable(data: data, generation: "\(name)-flagged")
    }

    /// Where a stop of the map stands.
    static func spot(_ map: TransitMap, _ id: String, bus: Bool = false) throws -> Spot {
        let network = map.network
        return network.stops[try unwrap(network.stop(id: id, bus: bus), "stop \(id)")].spot
    }

    private static func unwrap<T>(_ value: T?, _ what: String) throws -> T {
        guard let value else { throw TimetableError("no \(what)") }
        return value
    }

    // MARK: Spots

    static let bedford = Spot(lat: 40.717304, lon: -73.956872)
    static let unionSquare = Spot(lat: 40.734789, lon: -73.990730)

    /// The NYCT live key: origin in hundredths of a minute, the route and the direction.
    static func key(_ start: Int, _ direction: String, route: String = "L") -> String {
        String(format: "%06d_%@..%@", start * 100 / 60, route, direction)
    }

    // MARK: B46 at Utica Av, with the 3

    static let utica = Spot(lat: 40.668000, lon: -73.932000)
    static let kingsPlaza = Spot(lat: 40.609500, lon: -73.920600)
    static let franklin = Spot(lat: 40.670682, lon: -73.958131)

    /// Avenue H and Kings Plaza buses share Utica Av and the next three stops.
    static func b46(validThrough: Int32? = nil) -> TimetableWriter {
        var w = W(part: .bus, firstDay: 20261217, dayCount: 20, validThrough: validThrough)
        let stops = [
            ("307026", "UTICA AV/EASTERN PKWY", utica.lat, utica.lon),
            ("307027", "UTICA AV/LINDEN BLVD", 40.6560, -73.9300),
            ("308799", "UTICA AV/CHURCH AV", 40.6450, -73.9290),
            ("306479", "UTICA AV/AV D", 40.6350, -73.9280),
            ("300001", "UTICA AV/AV H", 40.6260, -73.9270),
            ("300002", "FLATBUSH AV/AV J", 40.6180, -73.9250),
            ("300003", "KINGS PLAZA", kingsPlaza.lat, kingsPlaza.lon),
        ]
        for stop in stops { w.stop(stop.0, stop.1, stop.2, stop.3, bus: true) }
        let route = w.route("B46", bus: true)
        let days = w.service((17...31).map { 20261200 + $0 } + (1...5).map { 20270100 + $0 })
        let gaps = [300, 300, 300, 300]
        w.patterns.append(W.Pattern(route: route, stops: [0, 1, 2, 3, 4], headsign: "AVENUE H", trips: [
            W.trip(W.seconds("08:00"), gaps: gaps, headsign: "AVENUE H", service: days, key: "AVH-0800"),
            W.trip(W.seconds("08:20"), gaps: gaps, headsign: "AVENUE H", service: days, key: "AVH-0820"),
        ]))
        w.patterns.append(W.Pattern(route: route, stops: [0, 1, 2, 3, 5, 6], headsign: "KINGS PLAZA", trips: [
            W.trip(W.seconds("08:06"), gaps: gaps + [300], headsign: "KINGS PLAZA", service: days, key: "KP-0806"),
            W.trip(W.seconds("08:26"), gaps: gaps + [300], headsign: "KINGS PLAZA", service: days, key: "KP-0826"),
            W.trip(W.seconds("23:00"), gaps: gaps + [300], headsign: "KINGS PLAZA", service: days, key: "KP-2300"),
        ]))
        w.patterns.append(W.Pattern(route: route, direction: 1, stops: [6, 5, 3, 2, 1, 0], headsign: "WILLIAMSBURG BRIDGE", trips: [
            W.trip(W.seconds("08:00"), gaps: gaps + [300], headsign: "WILLIAMSBURG BRIDGE", service: days, key: "WB-0800"),
            W.trip(W.seconds("08:30"), gaps: gaps + [300], headsign: "WILLIAMSBURG BRIDGE", service: days, key: "WB-0830"),
        ]))
        return w
    }

    /// The 3 between Franklin Av and Crown Hts–Utica Av, both ways.
    static func three(validThrough: Int32? = nil) -> TimetableWriter {
        var w = W(part: .subway, firstDay: 20261217, dayCount: 20, validThrough: validThrough)
        w.stop("239", "Franklin Av", franklin.lat, franklin.lon)
        w.stop("248", "Nostrand Av", 40.669847, -73.950466)
        w.stop("250", "Crown Hts-Utica Av", 40.668897, -73.932942)
        let route = w.route("3")
        let days = w.service((17...31).map { 20261200 + $0 } + (1...5).map { 20270100 + $0 })
        let east = stride(from: W.seconds("07:30"), through: W.seconds("09:30"), by: 600).map {
            W.trip($0, gaps: [120, 150], headsign: "New Lots Av", service: days, key: key($0, "S", route: "3"))
        }
        let west = stride(from: W.seconds("07:30"), through: W.seconds("10:00"), by: 600).map {
            W.trip($0, gaps: [150, 120], headsign: "Harlem-148 St", service: days, key: key($0, "N", route: "3"))
        }
        w.patterns.append(W.Pattern(route: route, direction: 1, stops: [0, 1, 2], headsign: "New Lots Av", trips: east))
        w.patterns.append(W.Pattern(route: route, direction: 0, stops: [2, 1, 0], headsign: "Harlem-148 St", trips: west))
        for index in 0..<3 { w.transfers.append(.init(from: index, to: index, seconds: 180)) }
        return w
    }

    // MARK: Small cases

    /// Two lines meeting at X. Line A reaches X at 08:10; line B leaves X at 08:12 and 08:14.
    static func transfer() -> TimetableWriter {
        var w = W(part: .subway, firstDay: 20261217, dayCount: 10)
        w.stop("P", "P St", 40.700, -73.950)
        w.stop("X", "X Sq", 40.700, -73.930)
        w.stop("Q", "Q Av", 40.700, -73.910)
        let a = w.route("A"), b = w.route("B"), days = w.service((17...26).map { 20261200 + $0 })
        w.patterns.append(W.Pattern(route: a, stops: [0, 1], headsign: "X Sq", trips: [
            W.trip(W.seconds("08:00"), gaps: [600], headsign: "X Sq", service: days),
        ]))
        w.patterns.append(W.Pattern(route: b, stops: [1, 2], headsign: "Q Av", trips: [
            W.trip(W.seconds("08:12"), gaps: [300], headsign: "Q Av", service: days),
            W.trip(W.seconds("08:14"), gaps: [300], headsign: "Q Av", service: days),
        ]))
        for index in 0..<3 { w.transfers.append(.init(from: index, to: index, seconds: 180)) }
        return w
    }

    /// One bus line S1 → S2 → S3, with optional pickup and drop-off rules at S2.
    static func restricted(flags: [UInt8] = [0, 0, 0]) -> TimetableWriter {
        var w = W(part: .bus, firstDay: 20261217, dayCount: 10)
        w.stop("S1", "First St", 40.700, -73.990, bus: true)
        w.stop("S2", "Second St", 40.700, -73.970, bus: true)
        w.stop("S3", "Third St", 40.700, -73.950, bus: true)
        let route = w.route("X1", bus: true), days = w.service((17...26).map { 20261200 + $0 })
        w.patterns.append(W.Pattern(route: route, stops: [0, 1, 2], flags: flags, headsign: "THIRD ST", trips: [
            W.trip(W.seconds("08:00:45"), gaps: [300, 300], headsign: "THIRD ST", service: days),
            W.trip(W.seconds("08:20"), gaps: [300, 300], headsign: "THIRD ST", service: days),
        ]))
        return w
    }

    /// A seeded random subway network: stations 0.6 mi apart or more, so no hop is shorter than the 0.2 mi walk.
    static func random(seed: UInt64) -> TimetableWriter {
        var rng = SeededGenerator(seed: seed)
        var w = W(part: .subway, firstDay: 20261217, dayCount: 10)
        let size = 7
        for x in 0..<size {
            for y in 0..<size {
                w.stop("R\(x)\(y)", "Station \(x)-\(y)", 40.60 + Double(y) * 0.012, -74.00 + Double(x) * 0.015)
            }
        }
        let weekday = w.service([20261217, 20261218, 20261221, 20261222, 20261223])
        let weekend = w.service([20261219, 20261220, 20261226])
        for line in 0..<10 {
            let route = w.route("R\(line)")
            var stops: [Int] = [], position = (Int.random(in: 0..<size, using: &rng), Int.random(in: 0..<size, using: &rng))
            for _ in 0..<Int.random(in: 5...9, using: &rng) {
                let index = position.0 * size + position.1
                if !stops.contains(index) { stops.append(index) }
                if Bool.random(using: &rng) { position.0 = min(size - 1, max(0, position.0 + (Bool.random(using: &rng) ? 1 : -1))) }
                else { position.1 = min(size - 1, max(0, position.1 + (Bool.random(using: &rng) ? 1 : -1))) }
            }
            guard stops.count >= 2 else { continue }
            for (direction, order) in [stops, stops.reversed()].enumerated() {
                let gaps = (1..<order.count).map { _ in Int.random(in: 90...300, using: &rng) }
                let dwell = Int.random(in: 0...30, using: &rng)
                var trips: [W.Trip] = []
                for (service, headway) in [(weekday, Int.random(in: 240...900, using: &rng)), (weekend, Int.random(in: 600...1500, using: &rng))] {
                    trips += stride(from: W.seconds("05:00") + Int.random(in: 0...600, using: &rng), through: W.seconds("25:30"), by: headway).map {
                        W.trip($0, gaps: gaps, dwell: dwell, headsign: "Station end", service: service)
                    }
                }
                trips.sort { $0.start < $1.start }
                // Pickup only at the first stop and drop-off only at the last, now and then.
                var flags = [UInt8](repeating: 0, count: order.count)
                if Int.random(in: 0..<4, using: &rng) == 0 { flags[1] = Timetable.pickupForbidden }
                if Int.random(in: 0..<4, using: &rng) == 0 { flags[order.count - 2] |= Timetable.dropOffForbidden }
                w.patterns.append(W.Pattern(route: route, direction: UInt8(direction), stops: order, flags: flags, headsign: "Station end",
                                            trips: trips))
            }
        }
        for index in w.stops.indices { w.transfers.append(.init(from: index, to: index, seconds: UInt16(Int.random(in: 60...240, using: &rng)))) }
        for _ in 0..<15 {
            let a = Int.random(in: 0..<w.stops.count, using: &rng), b = Int.random(in: 0..<w.stops.count, using: &rng)
            if a != b { w.transfers.append(.init(from: a, to: b, seconds: UInt16(Int.random(in: 120...600, using: &rng)))) }
        }
        return w
    }
}

/// SplitMix64, so random fixtures are the same on every run.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
