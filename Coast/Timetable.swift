import Compression
import Foundation

/// Why a timetable part was refused. The part is never used, and nothing crashes.
struct TimetableError: Error, Equatable, CustomStringConvertible {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var description: String { reason }
}

/// The bytes of one part. Mapped from disk when they come from a file, so the pages stay clean and the system
/// can drop them under memory pressure. Never mutated after init, which makes sharing across threads safe.
final class TimetableBytes: @unchecked Sendable {
    private let data: NSData
    let base: UnsafeRawPointer
    let count: Int

    init(_ data: NSData) {
        self.data = data
        base = data.bytes
        count = data.length
    }

    @inline(__always) func u8(_ offset: Int) -> UInt8 { base.load(fromByteOffset: offset, as: UInt8.self) }
    @inline(__always) func u16(_ offset: Int) -> UInt16 { UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    @inline(__always) func u32(_ offset: Int) -> UInt32 { UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    @inline(__always) func i32(_ offset: Int) -> Int32 { Int32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: Int32.self)) }
    @inline(__always) func u64(_ offset: Int) -> UInt64 { UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    func slice(_ offset: Int, _ length: Int) -> Data { Data(bytes: base + offset, count: length) }
}

/// One CTT1 timetable part, validated once and then read in
/// place. Every index the router follows was checked here, so lookups don't check again.
struct Timetable: Sendable {
    struct Section: Sendable {
        let offset: Int
        let length: Int
        let count: Int
    }
    struct Stop: Equatable, Sendable {
        let id: String
        let name: String
        let spot: Spot
        let accessible: Bool
        let bus: Bool
    }
    struct Pattern: Equatable, Sendable {
        let route: Int
        let direction: Int
        let stopCount: Int
        let firstStop: Int
        let firstTrip: Int
        let tripCount: Int
        /// Nil when the pattern's trips have no shape.
        let shape: Int?
        let headsign: Int
    }
    struct Trip: Equatable, Sendable {
        /// Seconds from the GTFS day origin. Can pass 86,400.
        let start: Int32
        let profile: Int
        let headsign: Int
        let service: Int
        let flags: UInt16
        var ambiguous: Bool { flags & 1 != 0 }
        var approximateShape: Bool { flags & 2 != 0 }
    }
    struct Transfer: Equatable, Sendable {
        let from: Int
        let to: Int
        let seconds: Int
        /// 0 GTFS, 1 walk.
        let kind: Int
    }

    static let magic: [UInt8] = Array("CTT1".utf8)
    static let headerSize = 64
    static let required = ["STRS", "STRO", "STOP", "SERV", "ROUT", "PATT", "PSTP", "PFLG", "TRIP", "TKEY", "PRFV", "XFER", "META"]
    static let pickupForbidden: UInt8 = 1
    static let dropOffForbidden: UInt8 = 2
    static let interpolated: UInt8 = 4
    static let noShape: UInt32 = 0xFFFF_FFFF
    /// The latest a trip may start, in seconds from its service day's origin. Keeps every time the router adds in range.
    static let latestStart: Int32 = 3 * 86_400

    let bytes: TimetableBytes
    let part: TransitPart
    /// The first 12 hex digits of the compressed part's SHA-256, or a name for test parts.
    let generation: String
    let firstDay: ServiceDay
    let dayCount: Int
    let validFrom: ServiceDay
    let validThrough: ServiceDay
    let plannedThrough: ServiceDay?
    let compiled: Date
    let stopCount: Int
    let routeCount: Int
    let patternCount: Int
    let tripCount: Int
    let serviceCount: Int
    let transferCount: Int
    private let sections: [String: Section]
    private let serviceStride: Int
    // Section offsets, so lookups don't hash section names.
    private let atStrs: Int
    private let atStro: Int
    private let atStop: Int
    private let atServ: Int
    private let atRout: Int
    private let atPatt: Int
    private let atPstp: Int
    private let atPflg: Int
    private let atTrip: Int
    private let atTkey: Int
    private let atPrfv: Int
    private let atXfer: Int

    var info: TimetableInfo {
        TimetableInfo(part: part, generation: generation, validFrom: validFrom, validThrough: validThrough,
                      plannedThrough: plannedThrough, compiled: compiled)
    }

    func covers(_ day: ServiceDay) -> Bool { validFrom <= day && day <= validThrough }

    // MARK: Loading

    /// Raw DEFLATE, as compile.py writes it. The output is capped, so a hostile part can't fill memory.
    static let inflateLimit = 64 << 20

    /// Inflates a `.ctt.z` part. `expected` is the manifest's raw size when there is one.
    static func inflate(_ compressed: Data, expected: Int? = nil, limit: Int = inflateLimit) throws -> Data {
        guard !compressed.isEmpty else { throw TimetableError("empty part") }
        let capacity = min(limit, expected ?? limit) + 1
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { target in
            compressed.withUnsafeBytes { source in
                compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          source.bindMemory(to: UInt8.self).baseAddress!, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { throw TimetableError("not DEFLATE data") }
        guard written < capacity else { throw TimetableError("inflated part over its size limit") }
        if let expected, written != expected { throw TimetableError("inflated \(written) bytes, manifest says \(expected)") }
        output.count = written
        return output
    }

    /// Decodes and validates an inflated part held in memory.
    init(data: Data, generation: String) throws {
        try self.init(bytes: TimetableBytes(NSData(data: data)), generation: generation)
    }

    /// Maps an inflated part from disk and validates it.
    init(mapping url: URL, generation: String) throws {
        let data: NSData
        do { data = try NSData(contentsOf: url, options: .alwaysMapped) } catch { throw TimetableError("unreadable file") }
        try self.init(bytes: TimetableBytes(data), generation: generation)
    }

    /// Inflates a `.ctt.z` file and validates it.
    static func load(url: URL, generation: String) throws -> Timetable {
        let compressed: Data
        do { compressed = try Data(contentsOf: url) } catch { throw TimetableError("unreadable file") }
        return try Timetable(data: inflate(compressed), generation: generation)
    }

    private init(bytes: TimetableBytes, generation: String) throws {
        self.bytes = bytes
        self.generation = generation
        let size = bytes.count
        guard size >= Self.headerSize else { throw TimetableError("truncated header") }
        guard (0..<4).map({ bytes.u8($0) }) == Self.magic else { throw TimetableError("not a CTT1 part") }
        let version = bytes.u16(4)
        guard version >= 1, version <= 1 else { throw TimetableError("format version \(version) unsupported") }
        switch bytes.u8(8) {
        case 1: part = .subway
        case 2: part = .bus
        default: throw TimetableError("unknown part \(bytes.u8(8))")
        }
        firstDay = ServiceDay(value: bytes.i32(12))
        dayCount = Int(bytes.u16(16))
        guard dayCount > 0, dayCount <= 1000 else { throw TimetableError("day count \(dayCount) out of range") }
        guard Self.isDate(firstDay.value) else { throw TimetableError("bad first day") }
        validFrom = ServiceDay(value: bytes.i32(20))
        validThrough = ServiceDay(value: bytes.i32(24))
        guard Self.isDate(validFrom.value), Self.isDate(validThrough.value), validFrom <= validThrough else {
            throw TimetableError("validity dates out of order")
        }
        let planned = bytes.i32(28)
        guard planned == 0 || Self.isDate(planned) else { throw TimetableError("bad planned-through date") }
        plannedThrough = planned == 0 ? nil : ServiceDay(value: planned)

        let sectionCount = Int(bytes.u32(32))
        guard sectionCount <= 64, Self.headerSize + sectionCount * 16 <= size else { throw TimetableError("section table outside the file") }
        var sections: [String: Section] = [:]
        for index in 0..<sectionCount {
            let at = Self.headerSize + index * 16
            let id = String(decoding: (0..<4).map { bytes.u8(at + $0) }, as: UTF8.self)
            let offset = Int(bytes.u32(at + 4)), length = Int(bytes.u32(at + 8)), count = Int(bytes.u32(at + 12))
            guard offset <= size, length <= size - offset else { throw TimetableError("section \(id) outside the file") }
            guard offset % 4 == 0 else { throw TimetableError("section \(id) not aligned") }
            sections[id] = Section(offset: offset, length: length, count: count)
        }
        for id in Self.required where sections[id] == nil { throw TimetableError("missing section \(id)") }
        serviceStride = ((dayCount + 7) / 8 + 3) / 4 * 4

        // Element sizes. A section may be padded to 4 bytes after its last element.
        func sized(_ id: String, _ element: Int, extra: Int = 0) throws {
            guard let section = sections[id] else { return }
            let exact = (section.count + extra) * element
            guard section.length == exact || section.length == (exact + 3) / 4 * 4 else {
                throw TimetableError("section \(id) length \(section.length) doesn't match \(section.count) elements")
            }
        }
        try sized("STRS", 1)
        try sized("STRO", 4, extra: 1)
        try sized("STOP", 24)
        try sized("ENTR", 16)
        try sized("SERV", serviceStride)
        try sized("ROUT", 12)
        try sized("PATT", 32)
        try sized("PSTP", 4)
        try sized("PFLG", 1)
        try sized("TRIP", 16)
        try sized("TKEY", 8)
        try sized("PRFV", 2)
        try sized("XFER", 12)
        try sized("META", 1)
        try sized("SHAP", 1)
        try sized("SHPO", 4, extra: 1)
        try sized("PSHP", 4)
        self.sections = sections
        atStrs = sections["STRS"]!.offset
        atStro = sections["STRO"]!.offset
        atStop = sections["STOP"]!.offset
        atServ = sections["SERV"]!.offset
        atRout = sections["ROUT"]!.offset
        atPatt = sections["PATT"]!.offset
        atPstp = sections["PSTP"]!.offset
        atPflg = sections["PFLG"]!.offset
        atTrip = sections["TRIP"]!.offset
        atTkey = sections["TKEY"]!.offset
        atPrfv = sections["PRFV"]!.offset
        atXfer = sections["XFER"]!.offset
        stopCount = sections["STOP"]!.count
        routeCount = sections["ROUT"]!.count
        patternCount = sections["PATT"]!.count
        tripCount = sections["TRIP"]!.count
        serviceCount = sections["SERV"]!.count
        transferCount = sections["XFER"]!.count

        let meta = try JSONSerialization.jsonObject(with: bytes.slice(sections["META"]!.offset, sections["META"]!.count))
        compiled = ((meta as? [String: Any])?["compiled"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
        try validate()
    }

    private static func isDate(_ value: Int32) -> Bool {
        let month = value / 100 % 100, day = value % 100
        return value >= 2000_01_01 && value <= 2100_12_31 && (1...12).contains(month) && (1...31).contains(day)
    }

    /// Every index in range, every list in order. Run once at load, before anything trusts the part.
    private func validate() throws {
        let strings = sections["STRO"]!, text = sections["STRS"]!
        var previous = 0
        for index in 0...strings.count {
            let offset = Int(bytes.u32(strings.offset + index * 4))
            guard offset >= previous, offset <= text.count else { throw TimetableError("string offsets out of range") }
            previous = offset
        }
        func string(_ index: Int, _ what: String) throws {
            guard index < strings.count else { throw TimetableError("\(what) string index out of range") }
        }
        var lastXfer = 0
        for stop in 0..<stopCount {
            let at = atStop + stop * 24
            try string(Int(bytes.u32(at)), "stop id")
            try string(Int(bytes.u32(at + 4)), "stop name")
            let lat = Double(bytes.i32(at + 8)) / 1e6, lon = Double(bytes.i32(at + 12)) / 1e6
            guard (-90...90).contains(lat), (-180...180).contains(lon) else { throw TimetableError("stop coordinates out of range") }
            let first = Int(bytes.u32(at + 20))
            guard first >= lastXfer, first <= transferCount else { throw TimetableError("stop transfer index out of range") }
            lastXfer = first
        }
        var lastFrom = 0
        for index in 0..<transferCount {
            let transfer = transfer(index)
            guard transfer.from < stopCount, transfer.to < stopCount else { throw TimetableError("transfer stop index out of range") }
            guard transfer.from >= lastFrom else { throw TimetableError("transfers not sorted") }
            guard transfers(from: transfer.from).contains(index) else { throw TimetableError("transfer outside its stop's range") }
            lastFrom = transfer.from
        }
        for route in 0..<routeCount { try string(Int(bytes.u32(atRout + route * 12)), "route name") }
        let patternStops = sections["PSTP"]!.count
        guard sections["PFLG"]!.count == patternStops else { throw TimetableError("pattern flags don't match pattern stops") }
        let profiles = sections["PRFV"]!.count
        guard sections["TKEY"]!.count == tripCount else { throw TimetableError("trip keys don't match trips") }
        var stopSum = 0, tripSum = 0
        for index in 0..<patternCount {
            let pattern = pattern(index)
            guard pattern.route < routeCount else { throw TimetableError("pattern route index out of range") }
            try string(pattern.headsign, "pattern headsign")
            guard pattern.stopCount >= 2 else { throw TimetableError("pattern with fewer than two stops") }
            guard pattern.firstStop <= patternStops, pattern.stopCount <= patternStops - pattern.firstStop else {
                throw TimetableError("pattern stops out of range")
            }
            stopSum += pattern.stopCount
            guard pattern.firstTrip <= tripCount, pattern.tripCount <= tripCount - pattern.firstTrip else {
                throw TimetableError("pattern trips out of range")
            }
            for position in 0..<pattern.stopCount where patternStop(pattern, position) >= stopCount {
                throw TimetableError("pattern stop index out of range")
            }
            if let shape = pattern.shape {
                guard let offsets = sections["SHPO"], shape < offsets.count, sections["PSHP"]?.count == patternStops else {
                    throw TimetableError("pattern shape out of range")
                }
            }
            // Patterns hold the trips in order, so every trip is checked here and none is left outside.
            guard pattern.firstTrip == tripSum else { throw TimetableError("trips don't add up") }
            tripSum += pattern.tripCount
            var lastStart = Int32.min
            for trip in pattern.firstTrip..<(pattern.firstTrip + pattern.tripCount) {
                let record = self.trip(trip)
                guard (0...Self.latestStart).contains(record.start) else { throw TimetableError("trip start out of range") }
                guard record.start >= lastStart else { throw TimetableError("trips not sorted by start") }
                lastStart = record.start
                guard record.service < serviceCount else { throw TimetableError("trip service index out of range") }
                try string(record.headsign, "trip headsign")
                guard record.profile <= profiles, pattern.stopCount * 2 <= profiles - record.profile else {
                    throw TimetableError("trip profile out of range")
                }
                var last = 0
                for position in 0..<pattern.stopCount {
                    let arrival = profile(record, position, departure: false), departure = profile(record, position, departure: true)
                    guard arrival >= last, departure >= arrival else { throw TimetableError("trip times decrease") }
                    last = departure
                }
            }
        }
        guard stopSum == patternStops else { throw TimetableError("pattern stop counts don't add up") }
        guard tripSum == tripCount else { throw TimetableError("trips don't add up") }
        if let entrances = sections["ENTR"] {
            for index in 0..<entrances.count where Int(bytes.u32(entrances.offset + index * 16)) >= stopCount {
                throw TimetableError("entrance stop index out of range")
            }
        }
        if let offsets = sections["SHPO"], let shapes = sections["SHAP"] {
            var last = 0
            for index in 0...offsets.count {
                let offset = Int(bytes.u32(offsets.offset + index * 4))
                guard offset >= last, offset <= shapes.count else { throw TimetableError("shape offsets out of range") }
                last = offset
            }
        }
    }

    // MARK: Reading

    func string(_ index: Int) -> String {
        let offsets = atStro, text = atStrs
        let start = Int(bytes.u32(offsets + index * 4)), end = Int(bytes.u32(offsets + index * 4 + 4))
        return String(decoding: UnsafeRawBufferPointer(start: bytes.base + text + start, count: end - start), as: UTF8.self)
    }

    func stop(_ index: Int) -> Stop {
        let at = atStop + index * 24
        let flags = bytes.u16(at + 16)
        return Stop(id: string(Int(bytes.u32(at))), name: string(Int(bytes.u32(at + 4))),
                    spot: Spot(lat: Double(bytes.i32(at + 8)) / 1e6, lon: Double(bytes.i32(at + 12)) / 1e6),
                    accessible: flags & 1 != 0, bus: flags & 2 != 0)
    }

    /// Indices into the transfer list of the transfers leaving `stop`.
    func transfers(from stop: Int) -> Range<Int> {
        let at = atStop
        let start = Int(bytes.u32(at + stop * 24 + 20))
        let end = stop + 1 < stopCount ? Int(bytes.u32(at + (stop + 1) * 24 + 20)) : transferCount
        return start..<max(start, end)
    }

    func transfer(_ index: Int) -> Transfer {
        let at = atXfer + index * 12
        return Transfer(from: Int(bytes.u32(at)), to: Int(bytes.u32(at + 4)), seconds: Int(bytes.u16(at + 8)), kind: Int(bytes.u8(at + 10)))
    }

    func routeName(_ index: Int) -> String { string(Int(bytes.u32(atRout + index * 12))) }
    /// GTFS route_type: 0 tram, 1 subway, 3 bus.
    func routeMode(_ index: Int) -> Int { Int(bytes.u8(atRout + index * 12 + 8)) }
    func routeColor(_ index: Int) -> UInt32? {
        let color = bytes.u32(atRout + index * 12 + 4)
        return color == Self.noShape ? nil : color
    }

    func pattern(_ index: Int) -> Pattern {
        let at = atPatt + index * 32
        let shape = bytes.u32(at + 20)
        return Pattern(route: Int(bytes.u32(at)), direction: Int(bytes.u8(at + 4)), stopCount: Int(bytes.u16(at + 6)),
                       firstStop: Int(bytes.u32(at + 8)), firstTrip: Int(bytes.u32(at + 12)), tripCount: Int(bytes.u32(at + 16)),
                       shape: shape == Self.noShape ? nil : Int(shape), headsign: Int(bytes.u32(at + 24)))
    }

    @inline(__always) func patternStop(_ pattern: Pattern, _ position: Int) -> Int {
        Int(bytes.u32(atPstp + (pattern.firstStop + position) * 4))
    }

    @inline(__always) func patternFlags(_ pattern: Pattern, _ position: Int) -> UInt8 {
        bytes.u8(atPflg + pattern.firstStop + position)
    }

    func trip(_ index: Int) -> Trip {
        let at = atTrip + index * 16
        return Trip(start: bytes.i32(at), profile: Int(bytes.u32(at + 4)), headsign: Int(bytes.u32(at + 8)),
                    service: Int(bytes.u16(at + 12)), flags: bytes.u16(at + 14))
    }

    /// Seconds from the trip's start to its arrival or departure at a pattern position.
    @inline(__always) func profile(_ trip: Trip, _ position: Int, departure: Bool) -> Int {
        Int(bytes.u16(atPrfv + (trip.profile + position * 2 + (departure ? 1 : 0)) * 2))
    }

    /// Seconds from the GTFS day origin.
    @inline(__always) func departure(_ trip: Trip, _ position: Int) -> Int { Int(trip.start) + profile(trip, position, departure: true) }
    @inline(__always) func arrival(_ trip: Trip, _ position: Int) -> Int { Int(trip.start) + profile(trip, position, departure: false) }

    // Router lookups by trip index, without building a `Trip`.
    @inline(__always) func start(ofTrip trip: Int) -> Int { Int(bytes.i32(atTrip + trip * 16)) }
    @inline(__always) func service(ofTrip trip: Int) -> Int { Int(bytes.u16(atTrip + trip * 16 + 12)) }
    @inline(__always) func departure(trip: Int, _ position: Int) -> Int {
        let at = atTrip + trip * 16
        return Int(bytes.i32(at)) + Int(bytes.u16(atPrfv + (Int(bytes.u32(at + 4)) + position * 2 + 1) * 2))
    }
    @inline(__always) func arrival(trip: Int, _ position: Int) -> Int {
        let at = atTrip + trip * 16
        return Int(bytes.i32(at)) + Int(bytes.u16(atPrfv + (Int(bytes.u32(at + 4)) + position * 2) * 2))
    }

    func key(_ trip: Int) -> UInt64 { bytes.u64(atTkey + trip * 8) }

    /// Whether a service runs on a day. Days outside the part's calendar never run.
    func runs(service: Int, on day: ServiceDay) -> Bool {
        let index = firstDay.days(to: day)
        guard index >= 0, index < dayCount else { return false }
        return runs(service: service, dayIndex: index)
    }

    @inline(__always) func runs(service: Int, dayIndex: Int) -> Bool {
        bytes.u8(atServ + service * serviceStride + dayIndex / 8) & (1 << UInt8(dayIndex % 8)) != 0
    }

    /// Section names in file order, and one section's bytes without padding (for `META` and checks).
    var sectionOrder: [String] {
        let count = Int(bytes.u32(32))
        return (0..<count).map { index in String(decoding: (0..<4).map { bytes.u8(Self.headerSize + index * 16 + $0) }, as: UTF8.self) }
    }
    func sectionData(_ id: String) -> Data? { sections[id].map { bytes.slice($0.offset, $0.length) } }
    /// Shape `index`'s points, or nil past the last shape.
    func shapePoints(_ index: Int) -> [Spot]? {
        guard let offsets = sections["SHPO"], let text = sections["SHAP"], index < offsets.count else { return nil }
        let start = Int(bytes.u32(offsets.offset + index * 4)), end = Int(bytes.u32(offsets.offset + index * 4 + 4))
        return Self.polyline(UnsafeRawBufferPointer(start: bytes.base + text.offset + start, count: end - start))
    }

    func dayIndex(_ day: ServiceDay) -> Int? {
        let index = firstDay.days(to: day)
        return index >= 0 && index < dayCount ? index : nil
    }

    /// The entrances of a stop. Empty without entrance data.
    func entrances(of stop: Int) -> [Entrance] {
        guard let section = sections["ENTR"] else { return [] }
        var low = 0, high = section.count
        while low < high {
            let middle = (low + high) / 2
            if Int(bytes.u32(section.offset + middle * 16)) < stop { low = middle + 1 } else { high = middle }
        }
        var result: [Entrance] = []
        var index = low
        while index < section.count, Int(bytes.u32(section.offset + index * 16)) == stop {
            let at = section.offset + index * 16
            let kind: Entrance.Kind = switch bytes.u8(at + 12) {
            case 0: .stairs
            case 1: .elevator
            case 2: .escalator
            case 3: .ramp
            default: .other
            }
            result.append(Entrance(spot: Spot(lat: Double(bytes.i32(at + 4)) / 1e6, lon: Double(bytes.i32(at + 8)) / 1e6),
                                   kind: kind, entry: bytes.u8(at + 13) != 0, exit: bytes.u8(at + 14) != 0))
            index += 1
        }
        return result
    }

    /// The index in the pattern's shape of the point nearest a pattern stop. Nil without shapes.
    func shapePoint(_ pattern: Pattern, _ position: Int) -> Int? {
        guard pattern.shape != nil, let index = sections["PSHP"] else { return nil }
        return Int(bytes.u32(index.offset + (pattern.firstStop + position) * 4))
    }

    /// The shape points between two pattern positions, inclusive. Nil without a usable shape.
    func shape(_ pattern: Pattern, from first: Int, to last: Int) -> [Spot]? {
        guard let shape = pattern.shape, let points = shapePoints(shape), let a = shapePoint(pattern, first),
              let b = shapePoint(pattern, last), a <= b, b < points.count else { return nil }
        return Array(points[a...b])
    }

    /// Google's encoded polyline, 5 decimals.
    static func polyline(_ text: UnsafeRawBufferPointer) -> [Spot] {
        var points: [Spot] = [], index = 0, lat = 0, lon = 0
        func next() -> Int? {
            var result = 0, shift = 0
            while index < text.count {
                let byte = Int(text[index]) - 63
                index += 1
                guard byte >= 0, shift < 60 else { return nil }
                result |= (byte & 0x1F) << shift
                shift += 5
                if byte < 0x20 { return result & 1 != 0 ? ~(result >> 1) : result >> 1 }
            }
            return nil
        }
        while index < text.count {
            guard let dLat = next(), let dLon = next() else { break }
            lat &+= dLat
            lon &+= dLon
            // A point off the globe means a broken shape: keep what came before it.
            guard lat.magnitude <= 90 * 100_000, lon.magnitude <= 180 * 100_000 else { break }
            points.append(Spot(lat: Double(lat) / 1e5, lon: Double(lon) / 1e5))
        }
        return points
    }

    /// FNV-1a 64 of a live key, as compile.py stores it in TKEY.
    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
