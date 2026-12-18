import Foundation

/// The two timetable parts Coast routes on. Each part is published, checked and expired on its own.
enum TransitPart: String, Codable, Sendable, CaseIterable { case subway, bus }

/// A New York service date. GTFS time zero is local noon minus 12 hours, so on the two days a year the clocks
/// change, time zero isn't midnight and trip times still count real seconds from it.
struct ServiceDay: Hashable, Comparable, Codable, Sendable {
    /// yyyymmdd, as GTFS writes it: 20261220.
    let value: Int32

    init(value: Int32) { self.value = value }

    /// The New York calendar day holding `date`.
    init(containing date: Date) {
        let parts = Self.calendar.dateComponents([.year, .month, .day], from: date)
        value = Int32(parts.year! * 10_000 + parts.month! * 100 + parts.day!)
    }

    var year: Int { Int(value / 10_000) }
    var month: Int { Int(value / 100 % 100) }
    var day: Int { Int(value % 100) }

    private var noon: Date {
        Self.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    /// Time zero of this service day: noon in New York minus 12 hours.
    var origin: Date { noon.addingTimeInterval(-12 * 3600) }

    func adding(_ days: Int) -> ServiceDay {
        ServiceDay(containing: Self.calendar.date(byAdding: .day, value: days, to: noon)!)
    }

    /// Whole days from `self` to `other`.
    func days(to other: ServiceDay) -> Int {
        Self.calendar.dateComponents([.day], from: noon, to: other.noon).day!
    }

    static func < (a: ServiceDay, b: ServiceDay) -> Bool { a.value < b.value }

    /// New York time, the timetable's day.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    init(from decoder: Decoder) throws { value = try decoder.singleValueContainer().decode(Int32.self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// What one loaded timetable part covers.
struct TimetableInfo: Codable, Equatable, Sendable {
    let part: TransitPart
    /// The first 12 hex digits of the part's SHA-256.
    let generation: String
    let validFrom: ServiceDay
    let validThrough: ServiceDay
    /// The last day the MTA's planned changes reach. Nil when the part has none.
    let plannedThrough: ServiceDay?
    let compiled: Date
}

/// One scheduled run, findable again or matchable to live data.
struct RunKey: Hashable, Codable, Sendable {
    let part: TransitPart
    let generation: String
    let day: ServiceDay
    /// Index in that generation's trip table.
    let trip: UInt32
    /// FNV-1a 64 of the live key. Stable across generations.
    let match: UInt64
}

/// Where a ride's times come from. Shown as words, never only as color.
enum TimeSource: String, Codable, Sendable {
    /// Departure and arrival from a current feed.
    case live
    /// Live departure, scheduled arrival: a bus whose feed doesn't list the stop where the rider gets off.
    case liveBoarding
    /// Timetable only.
    case scheduled
}

/// One stop a run makes, with real times.
struct StopCall: Codable, Equatable, Sendable {
    /// GTFS stop id, or the parent station's for the subway.
    let stop: String
    let name: String
    let spot: Spot
    let arrives: Date
    let departs: Date
}

/// A way into or out of a station, from the MTA's entrance list.
struct Entrance: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case stairs, elevator, escalator, ramp, other }
    let spot: Spot
    let kind: Kind
    let entry: Bool
    let exit: Bool
}

/// One run the rider can take on a ride: when it leaves and arrives, and where those times come from.
struct RideDeparture: Equatable, Sendable {
    let departs: Date
    let arrives: Date
    let source: TimeSource
    /// GTFS route id, as `TransitRide.route`.
    let route: String
    let toward: String
    /// Nil for a live run the timetable doesn't have.
    let run: RunKey?
    /// Boarding to alighting, inclusive.
    let calls: [StopCall]
    /// When the live source was current. Nil for `.scheduled`.
    let fetched: Date?
}

/// Scheduled runs for re-timing a ride. `TransitMap` conforms; tests use a fixed list.
protocol ScheduleSource: Sendable {
    var generation: String { get }
    func runs(for ride: TransitRide, after ready: Date, limit: Int) -> [RideDeparture]
}
