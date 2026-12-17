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
    struct Call: Equatable, Sendable { let stop: String; let arrives: Date; let departs: Date }
    let route: String
    let calls: [Call]
}

/// One GTFS-realtime subway feed.
struct SubwayFeed: Equatable, Sendable {
    let updated: Date
    let trains: [LiveTrain]

    init(updated: Date, trains: [LiveTrain]) { self.updated = updated; self.trains = trains }

    init?(_ data: Data) {
        var updated: Date?
        var trains: [LiveTrain] = []
        var reader = ProtoReader([UInt8](data)[...])
        while let (field, value) = reader.next() {
            guard case .bytes(let bytes) = value else { continue }
            if field == 1 {
                var header = ProtoReader(bytes)
                while let (field, value) = header.next() {
                    if field == 3, case .number(let time) = value { updated = Date(timeIntervalSince1970: Double(time)) }
                }
            } else if field == 2, let train = Self.train(bytes) { trains.append(train) }
        }
        guard let updated else { return nil }
        self.updated = updated
        self.trains = trains
    }

    private static func string(_ bytes: ArraySlice<UInt8>) -> String { String(decoding: bytes, as: UTF8.self) }

    private static func train(_ entity: ArraySlice<UInt8>) -> LiveTrain? {
        var entity = ProtoReader(entity)
        while let (field, value) = entity.next() {
            guard field == 3, case .bytes(let bytes) = value else { continue }
            var update = ProtoReader(bytes), route = "", calls: [LiveTrain.Call] = []
            while let (field, value) = update.next() {
                guard case .bytes(let bytes) = value else { continue }
                if field == 1 {
                    var trip = ProtoReader(bytes)
                    while let (field, value) = trip.next() {
                        if field == 5, case .bytes(let name) = value { route = string(name) }
                        // 3 is a cancelled trip.
                        if field == 4, case .number(3) = value { return nil }
                    }
                } else if field == 2, let call = call(bytes) { calls.append(call) }
            }
            return route.isEmpty || calls.isEmpty ? nil : LiveTrain(route: route, calls: calls)
        }
        return nil
    }

    private static func call(_ bytes: ArraySlice<UInt8>) -> LiveTrain.Call? {
        var update = ProtoReader(bytes), stop = "", times: [Int: Date] = [:]
        while let (field, value) = update.next() {
            switch (field, value) {
            case (4, .bytes(let name)): stop = string(name)
            case (2, .bytes(let event)), (3, .bytes(let event)):
                var event = ProtoReader(event)
                while let (part, value) = event.next() {
                    if part == 2, case .number(let time) = value, time > 0, time < 1 << 34 { times[field] = Date(timeIntervalSince1970: Double(time)) }
                }
            case (5, .number(1)): return nil // Skipped stop
            default: break
            }
        }
        // Platforms end in N or S. The planner works with whole stations.
        if stop.hasSuffix("N") || stop.hasSuffix("S") { stop.removeLast() }
        guard !stop.isEmpty, let time = times[2] ?? times[3] else { return nil }
        return LiveTrain.Call(stop: stop, arrives: time, departs: times[3] ?? time)
    }
}

struct LiveBus: Decodable, Equatable, Sendable {
    let line: String
    let to: String
    let at: Double
    var departs: Date { Date(timeIntervalSince1970: at) }
}

struct ServiceAlert: Decodable, Equatable, Sendable {
    let routes: [String]
    let header: String
    let kind: String
}

/// What's running right now. Anything missing falls back to the schedule.
struct LiveTransit: Equatable, Sendable {
    enum Departure: Equatable, Sendable {
        case unknown
        /// The feed is current and nothing on it makes this trip.
        case notRunning
        case at(Date, minutes: Double, route: String, stops: Int)
    }
    private(set) var feeds: [String: SubwayFeed] = [:]
    private var calls: [String: [Place]] = [:]
    var buses: [String: [LiveBus]] = [:]
    var alerts: [ServiceAlert] = []
    private struct Place: Equatable, Sendable { let feed: String; let train: Int; let call: Int }

    static let staleAfter = 300.0
    /// Seconds to reach the doors. A train leaving the moment the rider arrives is a missed train.
    static let margin = 45.0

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

    func isCurrent(_ name: String, at now: Date) -> Bool {
        feeds[name].map { abs(now.timeIntervalSince($0.updated)) < Self.staleAfter } ?? false
    }

    /// The first train or bus to arrive, among every line that makes the same trip.
    func departure(for ride: TransitRide, after arrival: Date, now: Date) -> Departure {
        let ready = arrival + Self.margin
        if ride.bus {
            guard let visits = buses[ride.from.id] else { return .unknown }
            // Bus Time may not list a bus that hasn't left its terminal, so an empty list proves nothing.
            guard let next = visits.filter({ $0.line == ride.route && $0.departs >= ready }).min(by: { $0.at < $1.at }) else { return .unknown }
            return .at(next.departs, minutes: ride.scheduled, route: ride.route, stops: ride.stops)
        }
        guard let own = Self.feed(ride.route), isCurrent(own, at: now) else { return .unknown }
        var best: (departs: Date, arrives: Date, route: String, stops: Int)?
        var runs = false
        for place in calls[ride.from.id] ?? [] where isCurrent(place.feed, at: now) {
            guard let train = feeds[place.feed]?.trains[place.train] else { continue }
            let start = train.calls[place.call]
            guard let last = train.calls.dropFirst(place.call + 1).firstIndex(where: { $0.stop == ride.to.id }) else { continue }
            let end = train.calls[last]
            runs = true
            guard start.departs >= ready, end.arrives > start.departs, end.arrives < best?.arrives ?? .distantFuture else { continue }
            // The feed lists only the stops a train makes, so an express counts fewer.
            best = (start.departs, end.arrives, train.route, last - place.call)
        }
        if let best { return .at(best.departs, minutes: best.arrives.timeIntervalSince(best.departs) / 60, route: best.route, stops: best.stops) }
        // Feeds look about half an hour ahead. A later train may exist, so only an empty line counts as stopped.
        return runs || ready.timeIntervalSince(now) > 1200 ? .unknown : .notRunning
    }

    /// The next few trains or buses of the ride's own line the rider can catch from a stop they reach at
    /// `arrival`, soonest first. Other routes are left out, so a local's time never shows for the express.
    /// Empty when no current feed covers the leg, so the caller shows schedule times instead.
    func departures(for ride: TransitRide, after arrival: Date, now: Date, limit: Int = 3) -> [Date] {
        let ready = arrival + Self.margin
        var times: [Date] = []
        if ride.bus {
            times = (buses[ride.from.id] ?? []).filter { $0.line == ride.route && $0.departs >= ready }.map(\.departs)
        } else {
            guard let own = Self.feed(ride.route), isCurrent(own, at: now) else { return [] }
            for place in calls[ride.from.id] ?? [] where isCurrent(place.feed, at: now) {
                guard let train = feeds[place.feed]?.trains[place.train] else { continue }
                let start = train.calls[place.call]
                // A train of the ride's own route (6X is not 6) that stops at both ends, in this direction.
                guard train.route == ride.route, start.departs >= ready, let end = train.calls.dropFirst(place.call + 1).first(where: { $0.stop == ride.to.id }),
                      end.arrives > start.departs else { continue }
                times.append(start.departs)
            }
        }
        // Two feeds can list the same train. A minute apart is one choice for the rider.
        var result: [Date] = []
        for time in times.sorted() where result.last.map({ time.timeIntervalSince($0) >= 60 }) ?? true {
            result.append(time)
            if result.count == limit { break }
        }
        return result
    }

    func alert(for routes: [String]) -> ServiceAlert? {
        alerts.first { alert in
            !alert.kind.hasPrefix("Planned - Stops") && !alert.kind.hasPrefix("Station") && alert.routes.contains { routes.contains(TransitMap.name($0)) }
        }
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
        let feeds = Set(rides.compactMap { $0.bus ? nil : LiveTransit.feed($0.route) })
        // The bus service allows few requests, so ask only about stops in the leading options.
        var stops: [String] = []
        for ride in rides where ride.bus && !stops.contains(ride.from.id) && stops.count < 4 { stops.append(ride.from.id) }
        var result = live
        result.buses = [:]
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
                case .bus(let stop, let visits): result.buses[stop] = visits
                case .alerts(let alerts): result.alerts = alerts
                case nil: break
                }
            }
        }
        return result
    }
}

/// Newer schedules from the relay, checked once a day. The bundled copy is the fallback.
enum ScheduleStore {
    static let names = ["PlanSubway", "PlanBus"]
    private static func file(_ name: String) -> URL { URL.cachesDirectory.appending(path: "plan-\(name).json") }
    private static let checked = "plan.schedule.checked"

    /// The copy that stays valid longest.
    static func load(_ name: String, bundle: Bundle) -> TransitMap.File? {
        let files = [file(name), bundle.url(forResource: name, withExtension: "json")].compactMap { $0 }
        return files.compactMap { try? JSONDecoder().decode(TransitMap.File.self, from: Data(contentsOf: $0)) }
            .filter(\.valid).max { $0.through < $1.through }
    }

    /// True when a new schedule was saved.
    static func refresh(_ relay: RelayTransit, at now: Date, defaults: UserDefaults = .standard) async -> Bool {
        guard now.timeIntervalSince1970 - defaults.double(forKey: checked) > 86400 else { return false }
        var changed = false, complete = true
        for name in names {
            guard let data = await relay.get("schedule/\(name).json") else { complete = false; continue }
            guard let new = try? JSONDecoder().decode(TransitMap.File.self, from: data), new.valid, new.covers(now) else { continue }
            if data != (try? Data(contentsOf: file(name))) {
                do { try data.write(to: file(name), options: .atomic); changed = true } catch { complete = false }
            }
        }
        if complete { defaults.set(now.timeIntervalSince1970, forKey: checked) }
        return changed
    }
}
