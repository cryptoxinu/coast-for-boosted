import Foundation

/// Reads the few protobuf fields Coast needs. The feed is untrusted, so every length is checked.
struct ProtoReader {
    enum Value { case number(UInt64), bytes(ArraySlice<UInt8>) }
    private var rest: ArraySlice<UInt8>
    init(_ bytes: ArraySlice<UInt8>) { rest = bytes }

    private mutating func varint() -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 64, by: 7) {
            guard let byte = rest.popFirst() else { return nil }
            value |= UInt64(byte & 127) << shift
            if byte < 128 { return value }
        }
        return nil
    }

    /// The next field, or nil at the end or when the data is malformed.
    mutating func next() -> (field: Int, value: Value)? {
        while let key = varint() {
            let field = Int(truncatingIfNeeded: key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return nil }
                return (field, .number(value))
            case 2:
                guard let size = varint(), size <= UInt64(rest.count) else { return nil }
                let bytes = rest.prefix(Int(size))
                rest = rest.dropFirst(Int(size))
                return (field, .bytes(bytes))
            case 1, 5:
                let size = key & 7 == 1 ? 8 : 4
                guard rest.count >= size else { return nil }
                rest = rest.dropFirst(size)
            default: return nil
            }
        }
        return nil
    }
}

struct LiveTrain: Equatable, Sendable {
    struct Call: Equatable, Sendable {
        let stop: String
        let arrives: Date
        let departs: Date
        /// The platform's N or S, which says which way the train runs. Only alerts use it.
        var direction: String?
    }
    let route: String
    let calls: [Call]
    /// GTFS trip_id, so a late train can be told from the next one.
    var trip: String?
    /// GTFS-rt start_date, yyyymmdd: the service day the trip belongs to.
    var start: String?
    /// Stations the feed explicitly says this train now skips (SKIPPED stop updates), N or S removed.
    var skipped: Set<String> = []

    /// The part of an NYCT trip id that live and timetable ids share: `<origin hundredths>_<route>..<N|S>`.
    static func key(_ trip: String) -> String? {
        let bytes = Array(trip.utf8)
        func digit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
        func routeByte(_ byte: UInt8) -> Bool { digit(byte) || (65...90).contains(byte) }
        var index = 0
        while index + 6 < bytes.count {
            if (index == 0 || !digit(bytes[index - 1])), bytes[index..<index + 6].allSatisfy(digit), bytes[index + 6] == UInt8(ascii: "_") {
                var end = index + 7
                while end < bytes.count, routeByte(bytes[end]) { end += 1 }
                let route = end - index - 7
                var dots = end
                while dots < bytes.count, bytes[dots] == UInt8(ascii: ".") { dots += 1 }
                if (1...3).contains(route), dots > end, dots < bytes.count, bytes[dots] == UInt8(ascii: "N") || bytes[dots] == UInt8(ascii: "S") {
                    return String(decoding: bytes[index...dots], as: UTF8.self)
                }
            }
            index += 1
        }
        return nil
    }
}

/// One GTFS-realtime subway feed.
struct SubwayFeed: Equatable, Sendable {
    let updated: Date
    let trains: [LiveTrain]
    /// Trips the feed marks cancelled. Kept so their scheduled runs aren't offered.
    let cancelled: [LiveTrain]

    init(updated: Date, trains: [LiveTrain], cancelled: [LiveTrain] = []) {
        self.updated = updated
        self.trains = trains
        self.cancelled = cancelled
    }

    init?(_ data: Data) {
        var updated: Date?
        var trains: [LiveTrain] = [], cancelled: [LiveTrain] = []
        var reader = ProtoReader([UInt8](data)[...])
        while let (field, value) = reader.next() {
            guard case .bytes(let bytes) = value else { continue }
            if field == 1 {
                var header = ProtoReader(bytes)
                while let (field, value) = header.next() {
                    if field == 3, case .number(let time) = value { updated = Date(timeIntervalSince1970: Double(time)) }
                }
            } else if field == 2, let (train, isCancelled) = Self.train(bytes) {
                if isCancelled { cancelled.append(train) } else { trains.append(train) }
            }
        }
        guard let updated else { return nil }
        self.updated = updated
        self.trains = trains
        self.cancelled = cancelled
    }

    private static func string(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }

    /// A trip update, and whether the trip is cancelled.
    private static func train(_ entity: ArraySlice<UInt8>) -> (LiveTrain, Bool)? {
        var entity = ProtoReader(entity)
        while let (field, value) = entity.next() {
            guard field == 3, case .bytes(let bytes) = value else { continue }
            var update = ProtoReader(bytes), route = "", tripID: String?, start: String?, cancelled = false, calls: [LiveTrain.Call] = []
            var skipped: Set<String> = []
            while let (field, value) = update.next() {
                guard case .bytes(let bytes) = value else { continue }
                if field == 1 {
                    var trip = ProtoReader(bytes)
                    while let (field, value) = trip.next() {
                        if field == 1, case .bytes(let id) = value { tripID = string(id) }
                        if field == 3, case .bytes(let date) = value { start = string(date) }
                        if field == 5, case .bytes(let name) = value { route = string(name) }
                        // 3 is a cancelled trip.
                        if field == 4, case .number(3) = value { cancelled = true }
                    }
                } else if field == 2 {
                    switch call(bytes) {
                    case .call(let call): calls.append(call)
                    case .skipped(let stop): skipped.insert(stop)
                    case nil: break
                    }
                }
            }
            if cancelled { return tripID == nil ? nil : (LiveTrain(route: route, calls: [], trip: tripID, start: start), true) }
            return route.isEmpty || calls.isEmpty ? nil
                : (LiveTrain(route: route, calls: calls, trip: tripID, start: start, skipped: skipped), false)
        }
        return nil
    }

    private enum StopUpdate {
        case call(LiveTrain.Call)
        /// A station the train now passes without stopping.
        case skipped(String)
    }

    private static func call(_ bytes: ArraySlice<UInt8>) -> StopUpdate? {
        var update = ProtoReader(bytes), stop = "", times: [Int: Date] = [:], skips = false
        while let (field, value) = update.next() {
            switch (field, value) {
            case (4, .bytes(let name)): stop = string(name)
            case (2, .bytes(let event)), (3, .bytes(let event)):
                var event = ProtoReader(event)
                while let (part, value) = event.next() {
                    if part == 2, case .number(let time) = value, time > 0, time < 1 << 34 { times[field] = Date(timeIntervalSince1970: Double(time)) }
                }
            case (5, .number(1)): skips = true // SKIPPED
            default: break
            }
        }
        // Platforms end in N or S. The planner works with whole stations; alerts need the direction.
        let direction = stop.last.flatMap { $0 == "N" || $0 == "S" ? String($0) : nil }
        if direction != nil { stop.removeLast() }
        guard !stop.isEmpty else { return nil }
        if skips { return .skipped(stop) }
        guard let time = times[2] ?? times[3] else { return nil }
        return .call(LiveTrain.Call(stop: stop, arrives: time, departs: times[3] ?? time, direction: direction))
    }
}

struct LiveBus: Decodable, Equatable, Sendable {
    /// A later stop on the bus's run, from Bus Time's onward calls. MTA documents calls without a time.
    struct Onward: Decodable, Equatable, Sendable {
        let stop: String
        var at: Double?
    }
    let line: String
    let to: String
    let at: Double
    /// GTFS trip_id from Bus Time. Nil from an older relay.
    var trip: String?
    var dir: String?
    var onward: [Onward]?
    var departs: Date { Date(timeIntervalSince1970: at) }
}

struct ServiceAlert: Decodable, Equatable, Sendable {
    let routes: [String]
    let header: String
    /// MTA's Mercury alert type, which MTA says to treat as free text.
    let kind: String
    /// Stations the alert names, without N or S. Nil from an older relay, which then can't confirm a stop.
    var stops: [String]?
    /// When the alert's active period ends, seconds since 1970. Nil when it has no end or the relay is older.
    var until: Double?
    /// Stations among `stops` where the alert affects one direction only, "N" or "S". Nil from an older relay.
    var ways: [String: String]?

    /// Whether the alert reaches `station` for a train running `way`: nil when the direction can't be told.
    func reaches(_ station: String, way: String?) -> Bool? {
        guard stops?.contains(station) == true else { return false }
        guard let only = ways?[station] else { return true }
        return way.map { $0 == only }
    }

    /// Every station it names is affected only in the other direction.
    func spares(_ way: String?) -> Bool {
        guard let stops, !stops.isEmpty, let way, let ways else { return false }
        return stops.allSatisfy { ways[$0].map { $0 != way } ?? false }
    }
}

/// How an alert changes one ride. Costs are in `TripScore`.
struct ServiceImpact: Equatable, Sendable {
    enum Kind: Int, Comparable, Sendable {
        case changed, fewer, slow, suspended
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }
    let line: String
    let kind: Kind
    /// The ride has a live departure, so trains are running whatever the alert says.
    var live = false

    var label: String {
        switch kind {
        case .suspended: "\(line) suspended"
        case .slow: "\(line) delays"
        case .fewer: "Fewer \(line) trains"
        case .changed: "\(line) service change"
        }
    }

    static let suspensions: Set<String> = ["Suspended", "Planned - Suspended", "No Scheduled Service", "Part Suspended", "Planned - Part Suspended"]
    static let delays: Set<String> = ["Delays", "Expect Delays", "Severe Delays", "Some Delays"]
    static let changes: Set<String> = ["Reroute", "Planned - Reroute", "Planned - Express to Local", "Planned - Stops Skipped"]
}

/// What's running right now. Anything missing falls back to the schedule.
struct LiveTransit: Equatable, Sendable {
    enum Departure: Equatable, Sendable {
        case unknown
        /// The feed is current and nothing on it makes this trip.
        case notRunning
        case at(RideDeparture)
    }
    /// Two live states are the same when their scheduled runs come from the same timetable generation.
    private struct Schedule: Equatable, Sendable {
        let source: any ScheduleSource
        static func == (a: Schedule, b: Schedule) -> Bool { a.source.generation == b.source.generation }
    }
    private var timetable: Schedule?
    /// Scheduled runs for rides the feeds don't cover. Set by the planner and by a resumed trip.
    var schedule: (any ScheduleSource)? {
        get { timetable?.source }
        set { timetable = newValue.map(Schedule.init) }
    }
    private(set) var feeds: [String: SubwayFeed] = [:]
    private var calls: [String: [Place]] = [:]
    /// Bus visits by boarding stop, and when each stop's list was fetched.
    private(set) var buses: [String: [LiveBus]] = [:]
    private var busesFetched: [String: Date] = [:]
    var alerts: [ServiceAlert] = []
    /// When the alerts last arrived. After a failed fetch they last only `alertsLast` past this.
    private(set) var alertsFetched: Date?
    static let alertsLast: TimeInterval = 600
    private struct Place: Equatable, Sendable { let feed: String; let train: Int; let call: Int }
    /// A timetable run a current feed ruled out. It holds until the run reaches the ride's stop to
    /// get off, or until a newer feed or bus list for its line replaces the one that ruled it out.
    struct Exclusion: Codable, Equatable, Sendable {
        let key: RunKey
        /// The feed, or `bus/<stop>` for a stop's bus list, that ruled it out, and when that was fetched.
        let line: String
        let seen: Date
        let until: Date
    }
    /// Runs ruled out, held past their feed going stale and, through the resume file, a relaunch with no signal. Every
    /// update keeps them, as it keeps the timetable.
    var held: [Exclusion] = []

    init(schedule: (any ScheduleSource)? = nil) { self.schedule = schedule }

    static let staleAfter = 300.0
    /// Seconds to reach the doors, the router's own margin.
    static let margin = TransitNetwork.boardingMargin

    static func feed(_ route: String) -> String? {
        switch route {
        case "1", "2", "3", "4", "5", "6", "6X", "7", "7X", "GS": "gtfs"
        case "A", "C", "E", "H": "gtfs-ace"
        case "B", "D", "F", "FX", "M", "FS": "gtfs-bdfm"
        case "G": "gtfs-g"
        case "J", "Z": "gtfs-jz"
        case "N", "Q", "R", "W": "gtfs-nqrw"
        case "L": "gtfs-l"
        case "SI", "SS": "gtfs-si"
        default: nil
        }
    }

    mutating func set(_ feed: SubwayFeed, for name: String) {
        feeds[name] = feed
        for stop in calls.keys { calls[stop]?.removeAll { $0.feed == name } }
        for (train, item) in feed.trains.enumerated() {
            for (call, stop) in item.calls.enumerated() { calls[stop.stop, default: []].append(Place(feed: name, train: train, call: call)) }
        }
    }

    /// Whether an update brought anything new: a feed with a later timestamp, or bus visits, which every update
    /// fetches afresh. A failed fetch leaves the earlier feed in place, so this is how failures are told apart.
    func isNewer(than old: LiveTransit) -> Bool {
        !buses.isEmpty || feeds.contains { name, feed in old.feeds[name].map { feed.updated > $0.updated } ?? true }
    }

    mutating func set(_ alerts: [ServiceAlert], fetched: Date) {
        self.alerts = alerts
        alertsFetched = fetched
    }

    /// Drops alerts whose period has ended, and every alert once the last successful fetch is too old.
    mutating func expireAlerts(at now: Date) {
        if let fetched = alertsFetched, now.timeIntervalSince(fetched) > Self.alertsLast { alerts = [] }
        alerts.removeAll { $0.until.map { $0 <= now.timeIntervalSince1970 } ?? false }
    }

    /// Every update fetches bus visits afresh.
    mutating func dropBuses() { (buses, busesFetched) = ([:], [:]) }

    mutating func set(_ visits: [LiveBus], stop: String, fetched: Date) {
        buses[stop] = visits
        busesFetched[stop] = fetched
    }

    /// When Bus Time's list for `stop` was fetched. Nil before one.
    func busesFetched(at stop: String) -> Date? { busesFetched[stop] }

    /// A stop's visits, only while as fresh as a subway feed must be. Older ones fall back to the schedule.
    func visits(_ stop: String, at now: Date) -> [LiveBus]? {
        guard let fetched = busesFetched[stop], abs(now.timeIntervalSince(fetched)) < Self.staleAfter else { return nil }
        return buses[stop]
    }

    func isCurrent(_ name: String, at now: Date) -> Bool {
        feeds[name].map { abs(now.timeIntervalSince($0.updated)) < Self.staleAfter } ?? false
    }

    /// The timetable behind `schedule`, when it is one. It names stops and matches live trips to their runs.
    private var network: TransitNetwork? { (schedule as? TransitMap)?.network }
    /// With nothing leaving within this long, the line counts as not running.
    static let horizon: TimeInterval = 3 * 3600
    /// How long before a live run's departure its trip may have started, and how early a bus may run.
    static let tripSpan: TimeInterval = 6 * 3600
    static let early: TimeInterval = 3600

    /// The run a rider reaching the ride's first stop at `arrival` takes: whichever arrives first of the live trains
    /// or buses, on any line making the same trip, and the scheduled runs that aren't cancelled or already live. A
    /// current feed that doesn't list a run never proves it cancelled. Without a schedule, the older rules apply.
    func departure(for ride: TransitRide, after arrival: Date, now: Date) -> Departure {
        let ready = arrival + Self.margin
        let live = liveRuns(for: ride, now: now, ownRoute: false)
        let best = live.filter { $0.departs >= ready }.min { $0.arrives < $1.arrives }
        // Bus Time lists the buses on their way. A scheduled bus can't be told from a late one without a trip, so a
        // live bus that goes there wins.
        if ride.bus, let best { return .at(best) }
        if let schedule {
            let skipped = superseded(ride, now: now)
            let next = schedule.runs(for: ride, after: ready, limit: 8).first { run in
                run.run.map { !skipped.contains(Self.mark($0.day, $0.match)) } ?? true
            }
            if let next, next.departs.timeIntervalSince(ready) <= Self.horizon, next.arrives < best?.arrives ?? .distantFuture {
                return .at(next)
            }
            if let best { return .at(best) }
            if next != nil || !ride.calls.isEmpty { return .notRunning }
        }
        if let best { return .at(best) }
        guard !ride.bus, let own = Self.feed(ride.route), isCurrent(own, at: now) else { return .unknown }
        // Feeds look about half an hour ahead. A later train may exist, so only an empty line counts as stopped.
        let runs = liveRuns(for: ride, now: now, ownRoute: false).isEmpty == false
        return runs || ready.timeIntervalSince(now) > 1200 ? .unknown : .notRunning
    }

    /// The next few runs of the ride's own line the rider can catch, live first where a live run replaces its
    /// scheduled one. Runs within a minute of each other count once.
    func runs(for ride: TransitRide, after arrival: Date, now: Date, limit: Int = 3) -> [RideDeparture] {
        let ready = arrival + Self.margin
        let live = liveRuns(for: ride, now: now, ownRoute: true)
        var all = live.filter { $0.departs >= ready }
        if let schedule {
            let skipped = superseded(ride, now: now)
            all += schedule.runs(for: ride, after: ready, limit: limit + 4).filter { run in
                run.run.map { !skipped.contains(Self.mark($0.day, $0.match)) } ?? true
            }
        }
        var result: [RideDeparture] = []
        for run in all.sorted(by: { $0.departs < $1.departs }) {
            if let last = result.last, run.departs.timeIntervalSince(last.departs) < 60 {
                if run.source != .scheduled, last.source == .scheduled { result[result.count - 1] = run }
                continue
            }
            result.append(run)
        }
        return Array(result.prefix(limit))
    }

    /// Every live run between the ride's two stops, whenever it leaves. `ownRoute` leaves out other lines.
    private func liveRuns(for ride: TransitRide, now: Date, ownRoute: Bool) -> [RideDeparture] {
        if ride.bus {
            return (visits(ride.from.id, at: now) ?? []).compactMap { busRun($0, ride: ride) }
        }
        guard let own = Self.feed(ride.route), isCurrent(own, at: now) else { return [] }
        var result: [RideDeparture] = []
        for place in calls[ride.from.id] ?? [] where isCurrent(place.feed, at: now) {
            guard let train = feeds[place.feed]?.trains[place.train], !ownRoute || train.route == ride.route,
                  let last = train.calls.dropFirst(place.call + 1).firstIndex(where: { $0.stop == ride.to.id }),
                  train.calls[last].arrives > train.calls[place.call].departs else { continue }
            result.append(subwayRun(train, from: place.call, to: last, ride: ride, fetched: feeds[place.feed]?.updated))
        }
        return result
    }

    /// A live train from one call to another. The feed lists only the stops a train makes, so an express has fewer
    /// calls. A train whose key matches exactly one timetable run that day carries that run; others are added runs.
    private func subwayRun(_ train: LiveTrain, from first: Int, to last: Int, ride: TransitRide, fetched: Date?) -> RideDeparture {
        let span = max(1, last - first)
        let calls = (first...last).map { index in
            let call = train.calls[index], share = Double(index - first) / Double(span)
            if let network, let stop = network.stop(id: call.stop, bus: false) {
                let known = network.stops[stop]
                return StopCall(stop: call.stop, name: known.name, spot: known.spot, arrives: call.arrives, departs: call.departs)
            }
            let name = index == first ? ride.from.name : index == last ? ride.to.name : call.stop
            let spot = Spot(lat: ride.from.spot.lat + (ride.to.spot.lat - ride.from.spot.lat) * share,
                            lon: ride.from.spot.lon + (ride.to.spot.lon - ride.from.spot.lon) * share)
            return StopCall(stop: call.stop, name: name, spot: spot, arrives: call.arrives, departs: call.departs)
        }
        let departs = train.calls[first].departs
        // A train the timetable can't match has no known sign: the step names the stop to get off.
        var run: RunKey?, toward = ""
        if let key = train.trip.flatMap(LiveTrain.key) {
            let days = train.start.flatMap { Int32($0) }.map { [ServiceDay(value: $0)] } ?? Self.days(around: departs)
            if let found = match(key, part: .subway, days: days, near: departs), let network {
                let part = network.parts[found.part]
                run = RunKey(part: .subway, generation: part.generation, day: found.day, trip: UInt32(found.trip), match: part.key(found.trip))
                toward = part.string(part.trip(found.trip).headsign)
            }
        }
        return RideDeparture(departs: departs, arrives: train.calls[last].arrives, source: .live, route: train.route, toward: toward,
                             run: run, calls: calls, fetched: fetched)
    }

    /// A Bus Time visit as a run to the ride's last stop, or nil when the bus doesn't go there. With the timetable,
    /// the visit's trip must be a run calling at the alighting stop after the boarding stop, so a bus on a shorter
    /// branch of the same line never counts. On a loop the visit is the pass scheduled nearest it, and the exit must
    /// follow that pass. A trip the timetable doesn't know needs its own onward calls to list the stop after the
    /// boarding pass. Only a timed onward call makes the arrival live; an inferred one is labeled boarding-only.
    private func busRun(_ visit: LiveBus, ride: TransitRide) -> RideDeparture? {
        guard visit.line == ride.route else { return nil }
        let fetched = busesFetched[ride.from.id]
        let downstream = Self.downstream(visit, ride: ride)
        let onward = downstream?.arrives
        guard let network, let from = network.stop(id: ride.from.id, bus: true), let to = network.stop(id: ride.to.id, bus: true) else {
            // No timetable to check the trip against. A same-line visit could be a short turn or the other way, so
            // only Bus Time's own onward call at the exit vouches for it (delta audit R1).
            guard downstream != nil else { return nil }
            return RideDeparture(departs: visit.departs, arrives: onward ?? visit.departs + ride.scheduled * 60, source: onward == nil ? .liveBoarding : .live,
                                 route: ride.route, toward: TransitMap.title(visit.to), run: nil, calls: [], fetched: fetched)
        }
        if let trip = visit.trip {
            if let found = match(trip, part: .bus, days: Self.days(around: visit.departs), near: visit.departs),
               let pattern = network.pattern(part: found.part, trip: found.trip),
               let (first, last) = network.positions(pattern, trip: found.trip, day: found.day, from: from, to: to, near: visit.departs) {
                let scheduled = network.departure(TransitNetwork.Run(pattern: pattern, trip: found.trip, day: found.day, first: first, last: last,
                                                                     departs: visit.departs))
                let delay = visit.departs.timeIntervalSince(scheduled.departs)
                let calls = scheduled.calls.map {
                    StopCall(stop: $0.stop, name: $0.name, spot: $0.spot, arrives: $0.arrives + delay, departs: $0.departs + delay)
                }
                return RideDeparture(departs: visit.departs, arrives: onward ?? scheduled.arrives + delay, source: onward == nil ? .liveBoarding : .live,
                                     route: ride.route, toward: scheduled.toward, run: scheduled.run, calls: calls, fetched: fetched)
            }
            // Not a run known to call at both stops after this pass. Only Bus Time's own onward calls can vouch for it.
            guard downstream != nil else { return nil }
            return RideDeparture(departs: visit.departs, arrives: onward ?? visit.departs + ride.scheduled * 60, source: onward == nil ? .liveBoarding : .live,
                                 route: ride.route, toward: TransitMap.title(visit.to),
                                 run: nil, calls: [], fetched: fetched)
        }
        // An older relay sends no trip: the line, and a scheduled pattern toward the bus's destination that serves both stops.
        let destination = TransitMap.title(visit.to).lowercased()
        let serves = network.patterns(ofRoute: ride.route).contains { pattern in
            network.positions(Int(pattern), from: from, to: to) != nil
                && (destination.isEmpty || TransitMap.title(network.headsign(Int(pattern))).lowercased() == destination)
        }
        guard serves else { return nil }
        return RideDeparture(departs: visit.departs, arrives: visit.departs + ride.scheduled * 60, source: .liveBoarding, route: ride.route,
                             toward: TransitMap.title(visit.to), run: nil, calls: [], fetched: fetched)
    }

    private struct Downstream { let arrives: Date? }
    /// How far an onward call's time may be from the visit's and still be the same call, when an untimed pass could be it.
    private static let sameCall: TimeInterval = 120

    /// Bus Time's word that a visiting bus goes on to the ride's last stop: an onward call there after the visit's own
    /// pass, and its time when the call has one. Onward calls run in the bus's order and may start before the visit's
    /// stop, so a call before that pass, or timed no later than the visit, says nothing. When the boarding stop is
    /// listed, the pass is the call timed nearest the visit, or the only one. Repeated passes vouch for nothing when an
    /// untimed one could be the visit's.
    private static func downstream(_ visit: LiveBus, ride: TransitRide) -> Downstream? {
        guard let calls = visit.onward else { return nil }
        let passes = calls.indices.filter { calls[$0].stop == ride.from.id }
        var start = calls.startIndex
        if !passes.isEmpty {
            let timed = passes.compactMap { index in calls[index].at.map { (index, abs($0 - visit.at)) } }
            if let nearest = timed.min(by: { $0.1 < $1.1 }), timed.count == passes.count || nearest.1 <= sameCall { start = nearest.0 + 1 }
            else if passes.count == 1 { start = passes[0] + 1 }
            else { return nil }
        }
        for call in calls[start...] where call.stop == ride.to.id {
            guard let at = call.at else { return Downstream(arrives: nil) }
            if at > visit.at { return Downstream(arrives: Date(timeIntervalSince1970: at)) }
        }
        return nil
    }

    /// The timetable trip a live key names on one of `days`, starting at most `tripSpan` before `near` and
    /// `early` after it, so a trip that runs every day is matched once. Nil when none or more than one match, or
    /// the key is marked ambiguous: those trains become added runs.
    private func match(_ live: String, part: TransitPart, days: [ServiceDay], near: Date) -> (part: Int, trip: Int, day: ServiceDay)? {
        guard let network, let index = network.parts.firstIndex(where: { $0.part == part }) else { return nil }
        let timetable = network.parts[index]
        let found = network.trips(part: index, key: Timetable.fnv1a(live)).flatMap { trip in
            days.filter { day in
                let start = day.origin + TimeInterval(timetable.start(ofTrip: trip))
                return timetable.runs(service: timetable.service(ofTrip: trip), on: day)
                    && start <= near + Self.early && start >= near - Self.tripSpan
            }.map { (trip, $0) }
        }
        guard found.count == 1, !timetable.trip(found[0].0).ambiguous else { return nil }
        return (index, found[0].0, found[0].1)
    }

    /// Runs not to offer as scheduled: those a current feed cancels, and those a live train or bus stands for,
    /// including one that skips the rider's stop or has already passed it.
    private func superseded(_ ride: TransitRide, now: Date) -> Set<String> {
        var marks = Set<String>()
        for (name, feed) in feeds where isCurrent(name, at: now) {
            for train in feed.trains + feed.cancelled {
                guard let key = train.trip.flatMap(LiveTrain.key) else { continue }
                let days = train.start.flatMap { Int32($0) }.map { [ServiceDay(value: $0)] }
                    ?? Self.days(around: train.calls.first?.departs ?? now)
                for day in days { marks.insert(Self.mark(day, Timetable.fnv1a(key))) }
            }
        }
        if ride.bus {
            for visit in visits(ride.from.id, at: now) ?? [] {
                guard let trip = visit.trip else { continue }
                for day in Self.days(around: visit.departs) { marks.insert(Self.mark(day, Timetable.fnv1a(trip))) }
            }
        }
        for kept in held where holds(kept, now: now) { marks.insert(Self.mark(kept.key.day, kept.key.match)) }
        return marks
    }

    /// A held exclusion is in force until its run is done or a newer feed or bus list for its line, current or not,
    /// replaces the one that ruled it out.
    private func holds(_ kept: Exclusion, now: Date) -> Bool {
        let fetched = kept.line.hasPrefix("bus/") ? busesFetched[String(kept.line.dropFirst(4))] : feeds[kept.line]?.updated
        return kept.until > now && fetched.map { $0 <= kept.seen } ?? true
    }

    /// The held exclusions still in force, and the timetable runs of `rides` leaving after `after` that a current feed
    /// rules out: what the guide holds after each update and the resume file keeps.
    func exclusions(for rides: [TransitRide], after: Date, now: Date) -> [Exclusion] {
        var kept = held.filter { holds($0, now: now) }
        guard let schedule else { return kept }
        for ride in rides {
            let line = ride.bus ? "bus/\(ride.from.id)" : Self.feed(ride.route)
            let seen = ride.bus ? visits(ride.from.id, at: now).flatMap { _ in busesFetched[ride.from.id] }
                : line.flatMap { isCurrent($0, at: now) ? feeds[$0]?.updated : nil }
            guard let line, let seen else { continue }
            for run in schedule.runs(for: ride, after: after, limit: 12) where run.arrives > now {
                guard let key = run.run, !kept.contains(where: { $0.key == key }), rulesOut(key, for: ride, now: now) else { continue }
                kept.append(Exclusion(key: key, line: line, seen: seen, until: run.arrives))
            }
        }
        return kept
    }

    /// A current feed rules out the ride's own timetable run: it cancels it, or a live train or bus stands for it
    /// and no longer serves the rider. Missing or stale data never does.
    func excludes(_ ride: TransitRide, now: Date) -> Bool {
        guard let key = ride.run else { return false }
        return superseded(ride, now: now).contains(Self.mark(key.day, key.match))
    }

    /// A current feed rules this timetable run out for the ride: it cancels the run, or lists its train or bus without
    /// the ride's stops in order, so it skips the stop or has passed it. Missing or stale data never does.
    /// The train or bus is found by its own trip key, so one the timetable can't resolve to a single run still counts as
    /// serving the stop.
    func rulesOut(_ key: RunKey, for ride: TransitRide, now: Date) -> Bool {
        guard superseded(ride, now: now).contains(Self.mark(key.day, key.match)) else { return false }
        // Bus Time's trip is the GTFS trip itself; a subway feed's is keyed as the timetable keys it (`superseded`).
        if ride.bus { return !(visits(ride.from.id, at: now) ?? []).contains { $0.trip.map { Timetable.fnv1a($0) == key.match } ?? false } }
        func ours(_ trip: String?) -> Bool { trip.flatMap(LiveTrain.key).map { Timetable.fnv1a($0) == key.match } ?? false }
        let serves = (calls[ride.from.id] ?? []).contains { place in
            guard isCurrent(place.feed, at: now), let train = feeds[place.feed]?.trains[place.train], ours(train.trip) else { return false }
            return train.calls.dropFirst(place.call + 1).contains { $0.stop == ride.to.id }
        }
        return !serves
    }

    /// A current feed explicitly says the train awaited now skips the ride's boarding station: by its timetable run, or
    /// by its live trip when it has no run. Unlike a call gone missing, this can't mean the train left early with the
    /// rider aboard.
    func skipsBoarding(_ ride: TransitRide, run key: RunKey?, trip: String?, now: Date) -> Bool {
        guard !ride.bus else { return false }
        return feeds.contains { name, feed in
            isCurrent(name, at: now) && feed.trains.contains { train in
                guard train.skipped.contains(ride.from.id) else { return false }
                if let key {
                    guard let live = train.trip.flatMap(LiveTrain.key), Timetable.fnv1a(live) == key.match else { return false }
                    let days = train.start.flatMap { Int32($0) }.map { [ServiceDay(value: $0)] } ?? Self.days(around: now)
                    return days.contains(key.day)
                }
                return trip != nil && train.trip == trip
            }
        }
    }

    /// A current feed cancels this timetable run.
    func cancels(_ key: RunKey, now: Date) -> Bool {
        feeds.contains { name, feed in
            isCurrent(name, at: now) && feed.cancelled.contains { train in
                guard let live = train.trip.flatMap(LiveTrain.key), Timetable.fnv1a(live) == key.match else { return false }
                let days = train.start.flatMap { Int32($0) }.map { [ServiceDay(value: $0)] } ?? Self.days(around: now)
                return days.contains(key.day)
            }
        }
    }

    private static func mark(_ day: ServiceDay, _ match: UInt64) -> String { "\(day.value)-\(match)" }

    /// A trip seen at `date` belongs to that day's service or, after midnight, the day before.
    private static func days(around date: Date) -> [ServiceDay] {
        let day = ServiceDay(containing: date)
        return [day.adding(-1), day]
    }

    /// The next few trains or buses of the ride's own line the rider can catch from a stop they reach at
    /// `arrival`, soonest first. Other routes are left out, so a local's time never shows for the express.
    /// Empty when no current feed covers the leg, so the caller shows schedule times instead.
    func departures(for ride: TransitRide, after arrival: Date, now: Date, limit: Int = 3) -> [Date] {
        trains(for: ride, after: arrival, now: now, limit: limit).map(\.departs)
    }

    /// `departures`, with each train's GTFS trip where the feed gives one. Buses have none.
    func trains(for ride: TransitRide, after arrival: Date, now: Date, limit: Int = 3) -> [(departs: Date, trip: String?)] {
        let ready = arrival + Self.margin
        var times: [(departs: Date, trip: String?)] = []
        if ride.bus {
            // The same check as Plan's: a bus whose exit is vouched for, not any bus of the line (delta audit R1).
            times = liveRuns(for: ride, now: now, ownRoute: true).filter { $0.departs >= ready }.map { ($0.departs, nil) }
        } else {
            guard let own = Self.feed(ride.route), isCurrent(own, at: now) else { return [] }
            for place in calls[ride.from.id] ?? [] where isCurrent(place.feed, at: now) {
                guard let train = feeds[place.feed]?.trains[place.train] else { continue }
                let start = train.calls[place.call]
                // A train of the ride's own route (6X is not 6) that stops at both ends, in this direction.
                guard train.route == ride.route, start.departs >= ready, let end = train.calls.dropFirst(place.call + 1).first(where: { $0.stop == ride.to.id }),
                      end.arrives > start.departs else { continue }
                times.append((start.departs, train.trip))
            }
        }
        // Two feeds can list the same train. A minute apart is one choice for the rider.
        var result: [(departs: Date, trip: String?)] = []
        for time in times.sorted(by: { $0.departs < $1.departs }) where result.last.map({ time.departs.timeIntervalSince($0.departs) >= 60 }) ?? true {
            result.append(time)
            if result.count == limit { break }
        }
        return result
    }

    /// Where a trip stops at `stop`, from a current feed. Nil once the train has passed it or left the feed.
    func call(trip: String, at stop: String, now: Date) -> LiveTrain.Call? {
        for place in calls[stop] ?? [] where isCurrent(place.feed, at: now) {
            guard let train = feeds[place.feed]?.trains[place.train], train.trip == trip else { continue }
            return train.calls[place.call]
        }
        return nil
    }

    /// The worst alert on a subway ride. A stop-scoped alert counts in full only when it names where the ride
    /// boards or gets off, in the ride's direction; an older relay's alerts, without stops, only warn. An alert for
    /// the other direction only is left out, and one whose direction can't be matched only warns. Other alert types
    /// are left out.
    func impact(for ride: TransitRide) -> ServiceImpact? {
        guard !ride.bus else { return nil }
        let way = direction(of: ride)
        return alerts.compactMap { alert -> ServiceImpact.Kind? in
            guard alert.routes.contains(where: { Self.line($0) == Self.line(ride.route) }), !alert.spares(way) else { return nil }
            let ends = [ride.from.id, ride.to.id].map { alert.reaches($0, way: way) }
            // Nil when the alert names no stations, or may reach an end in a direction the feeds can't confirm.
            let here: Bool? = alert.stops == nil ? nil : ends.contains(true) ? true : ends.contains(nil) ? nil : false
            if ServiceImpact.suspensions.contains(alert.kind) {
                // Elsewhere on the line, or unconfirmed, trains may still run where the rider goes.
                return here == true ? .suspended : .changed
            }
            if here == false { return nil }
            if ServiceImpact.delays.contains(alert.kind) { return .slow }
            if alert.kind == "Reduced Service" { return .fewer }
            return ServiceImpact.changes.contains(alert.kind) && here == true ? .changed : nil
        }.max().map { ServiceImpact(line: ride.line, kind: $0) }
    }

    /// "N" or "S", from a train in any feed that calls where the ride boards and then where it gets off. Nil when
    /// no feed shows one, as with schedule times only.
    func direction(of ride: TransitRide) -> String? {
        let ways = Set((calls[ride.from.id] ?? []).compactMap { place -> String? in
            guard let train = feeds[place.feed]?.trains[place.train],
                  train.calls.dropFirst(place.call + 1).contains(where: { $0.stop == ride.to.id }) else { return nil }
            return train.calls[place.call].direction
        })
        return ways.count == 1 ? ways.first : nil
    }

    /// The first alert for any of these route ids worth a line on the card.
    func alert(for routes: [String]) -> ServiceAlert? {
        let lines = Set(routes.map(Self.line))
        return alerts.first { alert in
            !alert.kind.hasPrefix("Planned - Stops") && !alert.kind.hasPrefix("Station") && alert.routes.contains { lines.contains(Self.line($0)) }
        }
    }

    /// The route id an alert names, with an express run (6X, 7X, FX) counted as its line. Shuttles keep their own
    /// ids, so an alert on the Franklin shuttle never reaches the 42 St one, though both show as S.
    static func line(_ route: String) -> String {
        route.count == 2 && route.hasSuffix("X") ? String(route.dropLast()) : route
    }
}

protocol LiveSource: Sendable {
    func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit
}

struct NoLiveTimes: LiveSource {
    func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit { live }
}

/// Live times from the relay in Tools/Relay. It sends stop numbers for buses, never a location.
/// The subway feeds answer without a key, but MTA's terms (clause 1) forbid an app that serves them
/// "directly from MTA's server(s)", so the app never fetches api-endpoint.mta.info itself.
struct RelayTransit: LiveSource {
    let base: URL
    private let session: URLSession

    init(base: URL, session: URLSession? = nil) {
        self.base = base
        self.session = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            // The request limit restarts with every byte. This one bounds a slow download on weak signal.
            configuration.timeoutIntervalForResource = 12
            configuration.waitsForConnectivity = false
            return URLSession(configuration: configuration)
        }()
    }

    /// Set CoastTransitRelay in project.yml. Empty means schedule times only.
    static var configured: URL? {
        let text = UserDefaults.standard.string(forKey: "transitRelay") ?? Bundle.main.object(forInfoDictionaryKey: "CoastTransitRelay") as? String
        guard let text, let url = URL(string: text), url.scheme == "https" || url.host() == "localhost" else { return nil }
        return url
    }

    func get(_ path: String) async -> Data? {
        guard let (data, response) = try? await session.data(from: base.appending(path: "v1/" + path)),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 20_000_000 else { return nil }
        return data
    }

    func update(_ live: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        // A plan without trains or buses asks for nothing, not even alerts.
        guard !rides.isEmpty else { return live }
        let feeds = Set(rides.compactMap { $0.bus ? nil : LiveTransit.feed($0.route) })
        // The bus service allows few requests, so ask only about stops in the leading options.
        var stops: [String] = []
        for ride in rides where ride.bus && !stops.contains(ride.from.id) && stops.count < 4 { stops.append(ride.from.id) }
        var result = live
        result.dropBuses()
        enum Part: Sendable { case feed(String, SubwayFeed), bus(String, [LiveBus]), alerts([ServiceAlert]) }
        await withTaskGroup(of: Part?.self) { group in
            for name in feeds { group.addTask { await get("subway/" + name).flatMap(SubwayFeed.init).map { .feed(name, $0) } } }
            for stop in stops {
                group.addTask { await get("bus/" + stop).flatMap { try? JSONDecoder().decode([LiveBus].self, from: $0) }.map { .bus(stop, $0) } }
            }
            group.addTask { await get("alerts").flatMap { try? JSONDecoder().decode([ServiceAlert].self, from: $0) }.map { .alerts($0) } }
            for await part in group {
                switch part {
                case .feed(let name, let feed): result.set(feed, for: name)
                case .bus(let stop, let visits): result.set(visits, stop: stop, fetched: now)
                case .alerts(let alerts): result.set(alerts, fetched: now)
                case nil: break
                }
            }
        }
        result.expireAlerts(at: now)
        return result
    }
}
