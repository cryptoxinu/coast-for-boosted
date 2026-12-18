import Foundation

struct TransitStop: Equatable, Sendable {
    let index: Int
    let id: String
    let name: String
    let spot: Spot
    let accessible: Bool
    let bus: Bool
}

struct TransitRide: Equatable, Sendable {
    /// A live feed can swap in another line that gets there sooner.
    var route: String
    /// The run's sign, "" when it isn't known. Each run taken brings its own.
    var toward: String
    let from: TransitStop
    let to: TransitStop
    let path: [Spot]
    /// Averages from the schedule.
    let scheduledWait: Double
    let scheduled: Double
    var wait: Double
    var minutes: Double
    /// Set from a live feed. Nil means the time comes from the schedule.
    var departs: Date?
    /// Stops on a line the live feed swapped in. The scheduled terminal and path belong to the old line then.
    var liveStops: Int?
    /// The run this ride takes, when it came from the timetable.
    var run: RunKey? = nil
    var source: TimeSource = .scheduled
    /// Boarding to alighting, inclusive. Every timetable result has them.
    var calls: [StopCall] = []
    var scheduledDeparts: Date? = nil
    var scheduledArrives: Date? = nil
    /// When the live source was current. Nil for scheduled times.
    var fetched: Date? = nil
    /// `scheduledDeparts`, once Plan's re-timing found the run still catchable. Nil when it was missed or there is
    /// none, and then no departure is claimed (delta audit R1).
    var timetableDeparts: Date? = nil
    /// The guide ruled out the run this ride had and none after it can be caught: it was cancelled, skips the stop or
    /// left before the rider reached the platform. Unlike a ride planned on averages, it has no time to board by.
    var unserved = false
    var swapped: Bool { liveStops != nil }
    /// Stops ridden, from the timetable's calls. A line the live feed swapped in keeps its own count. `path` is shape
    /// geometry, never counted, so without calls the number is unknown and nothing shows one (delta audit R1).
    var stops: Int? { liveStops ?? (calls.isEmpty ? nil : calls.count - 1) }
    /// "3 stops", or nil when the count is unknown.
    var stopCount: String? { stops.map { "\($0) stop\($0 == 1 ? "" : "s")" } }
    var bus: Bool { from.bus }
    /// "toward Long Island City", or "to Grand St", the stop to get off, when the sign is unknown or the live feed
    /// swapped in another line.
    var way: String { swapped || toward.isEmpty ? "to \(to.name)" : "toward \(toward)" }
    var line: String { TransitMap.name(route) }

}

struct TransitMove: Equatable, Sendable {
    let from: Spot
    let to: Spot
    let toward: String
    var miles: Double
    var minutes: Double
    /// Stairs and walking through a station, on top of `minutes`.
    var station = 0.0
    var inStation = false
    var walking = false
    var quality: RouteQuality?
    /// Set with `quality`, from the same street data.
    var safety: RoadSafety?
    /// Hills and busy corridors for the skate clock. Nil without street data, which keeps the plain pace.
    var timing: LegTiming?
    /// The Apple route this street leg was planned on, followed as accepted. Nil for a straight-line guess.
    var route: FrozenRoute?
    /// The station entrance this leg starts or ends at, when the timetable has one.
    var entrance: Entrance? = nil
    /// No street route confirmed this leg can be walked or skated.
    var unverified = false
    /// A street stretch long enough to need turns, with no route: its time is an estimate and the guide has no turns.
    var straightGuess: Bool { !inStation && route == nil && from.miles(to: to) > TripLeg.streetRouteMiles }
}

enum TransitStep: Equatable, Sendable { case move(TransitMove), ride(TransitRide) }

struct Itinerary: Equatable, Sendable {
    var steps: [TransitStep]
    /// Leaving the subway and entering again costs a second fare.
    let extraFares: Int
    var rides: [TransitRide] { steps.compactMap { if case .ride(let ride) = $0 { ride } else { nil } } }
    var moves: [TransitMove] { steps.compactMap { if case .move(let move) = $0 { move } else { nil } } }
    var minutes: Double {
        steps.reduce(0) { total, step in
            switch step {
            case .move(let move): total + move.minutes + move.station
            case .ride(let ride): total + ride.wait + ride.minutes
            }
        }
    }
    var signature: String { rides.map { "\($0.line):\($0.from.id):\($0.to.id)" }.joined(separator: "/") }
}

struct TransitQuery: Sendable {
    let from: Spot
    let to: Spot
    let date: Date
    var skating = true
    /// Skate between stations instead of changing trains.
    var hops = true
    var mph = 10.0
    /// Farthest street distance to the first stop and from the last one.
    var reach = 2.5
    var banned: Set<String> = []
    /// Options slower than this aren't worth building.
    var limit = 180.0
    /// Most rides in one trip.
    var maxRides = 3
}

/// Subway and local buses as one network, routed on exact timetable runs with RAPTOR (TransitRouter.swift).
/// Between rides the rider can change in the station, or skate or walk to another stop.
struct TransitMap: Sendable, ScheduleSource {
    let stops: [TransitStop]
    /// The timetable network.
    let network: TransitNetwork
    /// The loaded parts.
    let infos: [TimetableInfo]
    /// Notes about the data's age for Plan.
    let notes: [String]
    /// Planned changes older than this may be missing.
    static let staleData: TimeInterval = 72 * 3600

    /// New York time, the timetable's and the forecast's day.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    // Project assumptions, in minutes.
    private static let boardingCost = 3.0
    private static let fareCost = 3.0

    /// The timetable parts that cover `date`. Nil when none does.
    init?(parts: [Timetable], at date: Date) {
        let day = ServiceDay(containing: date)
        let parts = TransitPart.allCases.compactMap { part in parts.first { $0.part == part && $0.covers(day) } }
        guard !parts.isEmpty else { return nil }
        network = TransitNetwork(parts: parts)
        stops = network.stops
        infos = parts.map(\.info)
        notes = infos.filter { $0.part == .subway && date.timeIntervalSince($0.compiled) > Self.staleData }.map { info in
            "Subway planned changes may be missing (data from \(info.compiled.formatted(.dateTime.month(.abbreviated).day())))."
        }
    }

    /// The parts the store holds for `date`: downloaded, or else the bundled baseline.
    static func load(at date: Date) async -> TransitMap? {
        TransitMap(parts: await TimetableStore.shared.timetables(at: date), at: date)
    }

    /// Fetches newer parts from the timetable server when a check is due. True when a new part was activated.
    /// Without a configured server, or when it can't be reached, the current parts stay and nothing is shown.
    static func refreshIfDue(_ base: URL? = TimetableStore.configured) async -> Bool {
        guard let base else { return false }
        return await TimetableStore.shared.refreshIfDue(base: base, at: .now)
    }

    var generation: String { infos.map { "\($0.part.rawValue)-\($0.generation)" }.joined(separator: "/") }

    /// Whether `part` was loaded and still covers `date`.
    func covers(_ part: TransitPart, at date: Date) -> Bool {
        let day = ServiceDay(containing: date)
        return infos.contains { $0.part == part && $0.validFrom <= day && day <= $0.validThrough }
    }

    /// Each trip that arrives sooner with one more ride, fewest rides first. Empty when cancelled.
    func itineraries(_ query: TransitQuery) -> [Itinerary] {
        var search = TransitSearch(network: network, query: query)
        guard search.run() else { return [] }
        return search.winners.map(search.itinerary)
    }

    /// The best trip: the earliest at the door, counting 3 minutes for each ride and each extra fare.
    func find(_ query: TransitQuery) -> Itinerary? {
        itineraries(query).min { score($0) < score($1) }
    }

    /// The next scheduled runs of a ride's line between its two stops.
    func runs(for ride: TransitRide, after ready: Date, limit: Int) -> [RideDeparture] {
        network.runs(route: ride.route, from: ride.from.id, to: ride.to.id, bus: ride.bus, after: ready, limit: limit)
    }

    static func title(_ text: String) -> String {
        text == text.uppercased() ? text.capitalized : text
    }

    static func name(_ route: String) -> String {
        switch route {
        case "6X", "7X", "FX": String(route.prefix(1))
        case "GS", "FS", "H": "S"
        case "SI": "SIR"
        default: route
        }
    }

    private func score(_ trip: Itinerary) -> Double {
        trip.minutes + Self.boardingCost * Double(trip.rides.count) + Self.fareCost * Double(trip.extraFares)
    }
}
