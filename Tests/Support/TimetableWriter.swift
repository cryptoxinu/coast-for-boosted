import Compression
import Foundation
@testable import Coast

/// Writes CTT1 parts for tests, so the reader and router can be tested
/// on small synthetic networks. Lane A's compiler is the real writer; its fixtures check the two agree.
struct TimetableWriter {
    struct Stop { var id: String; var name: String; var lat: Double; var lon: Double; var flags: UInt16 = 0 }
    struct Route { var name: String; var color: UInt32 = 0xFFFF_FFFF; var mode: UInt8 = 0 }
    struct Trip {
        /// Seconds from the GTFS day origin.
        var start: Int32
        /// Arrival and departure seconds from `start`, one pair per pattern stop.
        var times: [(arrives: Int, departs: Int)]
        var headsign: String
        var service: Int
        var flags: UInt16 = 0
        var key: UInt64 = 0
    }
    struct Pattern {
        var route: Int
        var direction: UInt8 = 0
        var stops: [Int]
        var flags: [UInt8]? = nil
        var headsign: String
        var trips: [Trip]
        var shape: Int? = nil
        /// Shape point index per pattern stop.
        var shapeIndex: [UInt32]? = nil
    }
    struct Transfer { var from: Int; var to: Int; var seconds: UInt16; var kind: UInt8 = 0 }
    struct EntranceRow { var stop: Int; var lat: Double; var lon: Double; var kind: UInt8 = 0; var entry = true; var exit = true }

    var part: UInt8 = 1
    var version: UInt16 = 1
    var firstDay: Int32
    var dayCount: Int
    var validFrom: Int32
    var validThrough: Int32
    var plannedThrough: Int32 = 0
    var stops: [Stop] = []
    var routes: [Route] = []
    /// Each service's active days, as indices from `firstDay`.
    var services: [Set<Int>] = []
    var patterns: [Pattern] = []
    var transfers: [Transfer] = []
    var entrances: [EntranceRow] = []
    /// Encoded polylines.
    var shapes: [String] = []
    var compiled = "2026-12-17T22:40:11Z"

    init(part: TransitPart = .subway, firstDay: Int32, dayCount: Int, validFrom: Int32? = nil, validThrough: Int32? = nil) {
        self.part = part == .subway ? 1 : 2
        self.firstDay = firstDay
        self.dayCount = dayCount
        self.validFrom = validFrom ?? firstDay
        self.validThrough = validThrough ?? ServiceDay(value: firstDay).adding(dayCount - 1).value
    }

    /// The service index for these service days.
    mutating func service(_ days: [Int32]) -> Int {
        let first = ServiceDay(value: firstDay)
        services.append(Set(days.map { first.days(to: ServiceDay(value: $0)) }))
        return services.count - 1
    }

    @discardableResult mutating func stop(_ id: String, _ name: String, _ lat: Double, _ lon: Double, bus: Bool = false) -> Int {
        stops.append(Stop(id: id, name: name, lat: lat, lon: lon, flags: bus ? 2 : 0))
        return stops.count - 1
    }

    @discardableResult mutating func route(_ name: String, bus: Bool = false) -> Int {
        routes.append(Route(name: name, mode: bus ? 3 : 0))
        return routes.count - 1
    }

    /// A trip starting at `start` seconds with each stop `gaps` seconds after the one before, dwelling `dwell`.
    static func trip(_ start: Int, gaps: [Int], dwell: Int = 0, headsign: String, service: Int, key: String? = nil, flags: UInt16 = 0) -> Trip {
        var times: [(arrives: Int, departs: Int)] = [(0, 0)]
        var clock = 0
        for gap in gaps {
            clock += gap
            times.append((clock, clock + dwell))
            clock += dwell
        }
        times[times.count - 1].departs = times[times.count - 1].arrives
        return Trip(start: Int32(start), times: times, headsign: headsign, service: service, flags: flags,
                    key: key.map(Timetable.fnv1a) ?? 0)
    }

    /// Seconds from "HH:MM:SS" or "HH:MM", hours past 24 allowed.
    static func seconds(_ text: String) -> Int {
        let parts = text.split(separator: ":").map { Int($0)! }
        return parts[0] * 3600 + parts[1] * 60 + (parts.count > 2 ? parts[2] : 0)
    }

    // MARK: Bytes

    private struct Strings {
        var bytes: [UInt8] = []
        var offsets: [UInt32] = [0]
        var index: [String: UInt32] = [:]
        mutating func add(_ text: String) -> UInt32 {
            if let known = index[text] { return known }
            bytes += Array(text.utf8)
            offsets.append(UInt32(bytes.count))
            index[text] = UInt32(offsets.count - 2)
            return index[text]!
        }
    }

    /// The inflated part. `edit` can change the section list before it is laid out, for corrupt fixtures.
    func data(edit: ((inout [(id: String, bytes: [UInt8], count: Int)]) -> Void)? = nil) -> Data {
        var strings = Strings()
        var stopBytes: [UInt8] = []
        let sortedTransfers = transfers.enumerated().sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }.map(\.element)
        for (index, stop) in stops.enumerated() {
            stopBytes += le(strings.add(stop.id)) + le(strings.add(stop.name))
            stopBytes += le(Int32((stop.lat * 1e6).rounded())) + le(Int32((stop.lon * 1e6).rounded()))
            stopBytes += le(stop.flags) + le(UInt16(0))
            stopBytes += le(UInt32(sortedTransfers.firstIndex { $0.from >= index } ?? sortedTransfers.count))
        }
        var routeBytes: [UInt8] = []
        for route in routes { routeBytes += le(strings.add(route.name)) + le(route.color) + [route.mode, 0, 0, 0] }
        let stride = ((dayCount + 7) / 8 + 3) / 4 * 4
        var serviceBytes: [UInt8] = []
        for days in services {
            var row = [UInt8](repeating: 0, count: stride)
            for day in days where day >= 0 && day < dayCount { row[day / 8] |= 1 << UInt8(day % 8) }
            serviceBytes += row
        }
        var patternBytes: [UInt8] = [], pstp: [UInt8] = [], pflg: [UInt8] = [], tripBytes: [UInt8] = [], keys: [UInt8] = []
        var prfv: [UInt8] = [], pshp: [UInt8] = []
        var stopCount = 0, tripCount = 0, profileCount = 0
        for pattern in patterns {
            patternBytes += le(UInt32(pattern.route)) + [pattern.direction, 0] + le(UInt16(pattern.stops.count))
            patternBytes += le(UInt32(stopCount)) + le(UInt32(tripCount)) + le(UInt32(pattern.trips.count))
            patternBytes += le(pattern.shape.map(UInt32.init) ?? 0xFFFF_FFFF) + le(strings.add(pattern.headsign)) + le(UInt32(0))
            pstp += pattern.stops.flatMap { le(UInt32($0)) }
            pflg += pattern.flags ?? [UInt8](repeating: 0, count: pattern.stops.count)
            pshp += (pattern.shapeIndex ?? [UInt32](repeating: 0, count: pattern.stops.count)).flatMap { le($0) }
            stopCount += pattern.stops.count
            for trip in pattern.trips {
                tripBytes += le(trip.start) + le(UInt32(profileCount)) + le(strings.add(trip.headsign))
                tripBytes += le(UInt16(trip.service)) + le(trip.flags)
                keys += le(trip.key)
                for time in trip.times { prfv += le(UInt16(time.arrives)) + le(UInt16(time.departs)) }
                profileCount += trip.times.count * 2
                tripCount += 1
            }
        }
        var xfer: [UInt8] = []
        for transfer in sortedTransfers {
            xfer += le(UInt32(transfer.from)) + le(UInt32(transfer.to)) + le(transfer.seconds) + [transfer.kind, 0]
        }
        var entr: [UInt8] = []
        for row in entrances.sorted(by: { $0.stop < $1.stop }) {
            entr += le(UInt32(row.stop)) + le(Int32((row.lat * 1e6).rounded())) + le(Int32((row.lon * 1e6).rounded()))
            entr += [row.kind, row.entry ? 1 : 0, row.exit ? 1 : 0, 0]
        }
        var shap: [UInt8] = [], shpo: [UInt8] = le(UInt32(0))
        for shape in shapes {
            shap += Array(shape.utf8)
            shpo += le(UInt32(shap.count))
        }
        let meta = Array("{\"sources\":[],\"compiled\":\"\(compiled)\",\"counts\":{},\"conflicts\":[]}".utf8)

        var sections: [(id: String, bytes: [UInt8], count: Int)] = [
            ("STRS", strings.bytes, strings.bytes.count),
            ("STRO", strings.offsets.flatMap { le($0) }, strings.offsets.count - 1),
            ("STOP", stopBytes, stops.count),
            ("SERV", serviceBytes, services.count),
            ("ROUT", routeBytes, routes.count),
            ("PATT", patternBytes, patterns.count),
            ("PSTP", pstp, stopCount),
            ("PFLG", pflg, stopCount),
            ("TRIP", tripBytes, tripCount),
            ("TKEY", keys, tripCount),
            ("PRFV", prfv, profileCount),
            ("XFER", xfer, transfers.count),
            ("META", meta, meta.count),
        ]
        if !entrances.isEmpty { sections.append(("ENTR", entr, entrances.count)) }
        if !shapes.isEmpty {
            sections += [("SHAP", shap, shap.count), ("SHPO", shpo, shapes.count), ("PSHP", pshp, stopCount)]
        }
        edit?(&sections)

        var header = Array("CTT1".utf8) + le(version) + le(UInt16(0)) + [part, 0, 0, 0]
        header += le(firstDay) + le(UInt16(dayCount)) + le(UInt16(0)) + le(validFrom) + le(validThrough) + le(plannedThrough)
        header += le(UInt32(sections.count)) + [UInt8](repeating: 0, count: 28)
        var offset = header.count + sections.count * 16
        var table: [UInt8] = [], body: [UInt8] = []
        for section in sections {
            table += Array(section.id.utf8) + le(UInt32(offset)) + le(UInt32(section.bytes.count)) + le(UInt32(section.count))
            let padded = section.bytes + [UInt8](repeating: 0, count: (4 - section.bytes.count % 4) % 4)
            body += padded
            offset += padded.count
        }
        return Data(header + table + body)
    }

    /// Raw DEFLATE, as compile.py writes `.ctt.z`.
    static func deflate(_ data: Data) -> Data {
        let capacity = data.count + 4096
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        output.count = written
        return output
    }

    /// Google's encoded polyline, 5 decimals.
    static func polyline(_ spots: [Spot]) -> String {
        var result = "", lastLat = 0, lastLon = 0
        func encode(_ value: Int) {
            var value = value < 0 ? ~(value << 1) : value << 1
            while value >= 0x20 {
                result.append(Character(UnicodeScalar(UInt8((0x20 | (value & 0x1F)) + 63))))
                value >>= 5
            }
            result.append(Character(UnicodeScalar(UInt8(value + 63))))
        }
        for spot in spots {
            let lat = Int((spot.lat * 1e5).rounded()), lon = Int((spot.lon * 1e5).rounded())
            encode(lat - lastLat)
            encode(lon - lastLon)
            (lastLat, lastLon) = (lat, lon)
        }
        return result
    }
}

private func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
