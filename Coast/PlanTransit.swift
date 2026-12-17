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
    let toward: String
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
    var swapped: Bool { liveStops != nil }
    var stops: Int { liveStops ?? path.count - 1 }
    var bus: Bool { from.bus }
    var line: String { TransitMap.name(route) }

    /// Minutes the router adds to the average wait for getting aboard: 1 on the subway, 0.5 on a bus.
    static func boarding(bus: Bool) -> Double { bus ? 0.5 : 1 }
    /// The scheduled gap between departures. The average wait is half of it, plus `boarding`.
    var headway: Int { max(2, Int(((scheduledWait - Self.boarding(bus: bus)) * 2).rounded())) }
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
}

/// Subway and local buses as one network, with average waits from the MTA schedule.
/// Between rides the rider can change in the station, or skate or walk to another stop.
struct TransitMap: Sendable {
    struct Pattern: Decodable, Sendable {
        let r: String
        let h: String
        let s: [Int]
        let m: [Double]
        let n: [String: [Int]]
    }
    struct File: Decodable, Sendable {
        struct Stop: Decodable, Sendable {
            let id: String, name: String, lat: Double, lon: Double, ada: Int
            init(from decoder: Decoder) throws {
                var row = try decoder.unkeyedContainer()
                id = try row.decode(String.self)
                name = try row.decode(String.self)
                lat = try row.decode(Double.self)
                lon = try row.decode(Double.self)
                ada = try row.decode(Int.self)
            }
        }
        let through: String
        let holidays: [String: String]
        let stations: [Stop]
        let patterns: [Pattern]
        let transfers: [[Double]]

        func covers(_ date: Date) -> Bool { TransitMap.key(date) <= through }
        var valid: Bool {
            !stations.isEmpty && !patterns.isEmpty && patterns.allSatisfy { $0.s.count == $0.m.count && $0.s.allSatisfy(stations.indices.contains) }
                && transfers.allSatisfy { $0.count == 3 && stations.indices.contains(Int($0[0])) && stations.indices.contains(Int($0[1])) }
        }
    }
    private struct Line: Sendable {
        let route: Int
        let toward: String
        let stops: [Int]
        let offsets: [Double]
        let trips: [String: [Int]]
    }
    private struct Cell: Hashable, Sendable { let x: Int; let y: Int }

    let stops: [TransitStop]
    private let lines: [Line]
    private let routes: [String]
    private let serving: [[(line: Int, position: Int)]]
    private let links: [[(to: Int, minutes: Double)]]
    private let grid: [Cell: [Int]]
    private let holidays: [String: String]

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()
    // Project assumptions, in minutes.
    private static let stairs = 2.0
    private static let boardingCost = 3.0
    private static let fareCost = 3.0

    init?(subway: File?, bus: File?, at date: Date) {
        var stops: [TransitStop] = [], lines: [Line] = [], routes: [String: Int] = [:], links: [(Int, Int, Double)] = []
        for (file, isBus) in [(subway, false), (bus, true)] {
            guard let file, file.valid, file.covers(date) else { continue }
            let base = stops.count
            stops += file.stations.enumerated().map {
                TransitStop(index: base + $0.offset, id: $0.element.id, name: isBus ? Self.title($0.element.name) : $0.element.name,
                            spot: Spot(lat: $0.element.lat, lon: $0.element.lon), accessible: $0.element.ada == 1, bus: isBus)
            }
            for pattern in file.patterns {
                let route = routes[pattern.r] ?? routes.count
                routes[pattern.r] = route
                lines.append(Line(route: route, toward: isBus ? Self.title(pattern.h) : pattern.h, stops: pattern.s.map { $0 + base },
                                  offsets: pattern.m, trips: pattern.n))
            }
            links += file.transfers.map { (Int($0[0]) + base, Int($0[1]) + base, $0[2]) }
        }
        guard !stops.isEmpty else { return nil }
        self.stops = stops
        self.lines = lines
        self.routes = routes.sorted { $0.value < $1.value }.map(\.key)
        holidays = subway?.holidays ?? [:]
        var serving = [[(line: Int, position: Int)]](repeating: [], count: stops.count)
        for (index, line) in lines.enumerated() {
            for (position, stop) in line.stops.enumerated() { serving[stop].append((index, position)) }
        }
        self.serving = serving.map { $0.sorted { lines[$0.line].route < lines[$1.line].route } }
        var table = [[(to: Int, minutes: Double)]](repeating: [], count: stops.count)
        for (a, b, minutes) in links { table[a].append((b, minutes)) }
        self.links = table
        grid = Dictionary(grouping: stops.indices) { Self.cell(stops[$0].spot) }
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

    static func key(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", parts.year!, parts.month!, parts.day!)
    }

    private static func cell(_ spot: Spot) -> Cell { Cell(x: Int((spot.lon * 100).rounded(.down)), y: Int((spot.lat * 100).rounded(.down))) }

    /// Stops within a street distance. Streets add about 30% to the straight line.
    private func near(_ spot: Spot, miles: Double) -> [(stop: Int, miles: Double)] {
        let home = Self.cell(spot), span = Int((miles / 0.5).rounded(.up))
        var result: [(stop: Int, miles: Double)] = []
        for x in home.x - span...home.x + span {
            for y in home.y - span...home.y + span {
                for stop in grid[Cell(x: x, y: y)] ?? [] {
                    let distance = spot.miles(to: stops[stop].spot) * 1.3
                    if distance <= miles { result.append((stop, distance)) }
                }
            }
        }
        return result
    }

    /// Which timetable runs, worked out once per search.
    private struct Clock {
        let minute: Double
        let yesterday: String
        let today: String
        let tomorrow: String

        func trains(_ trips: [String: [Int]], at offset: Double) -> Int {
            let time = minute + offset
            if time < 0 { return trips[yesterday]?[Int((time + 1440) / 60)] ?? 0 }
            let hour = Int(time / 60)
            if hour >= 24 { return (trips[tomorrow]?[min(23, hour - 24)] ?? 0) + (hour < 30 ? trips[today]?[hour] ?? 0 : 0) }
            // Schedules count past midnight, so 1 AM can belong to yesterday's service.
            return (trips[today]?[hour] ?? 0) + (hour < 6 ? trips[yesterday]?[hour + 24] ?? 0 : 0)
        }
    }

    private func clock(_ date: Date) -> Clock {
        func service(_ days: Int) -> String {
            let day = Self.calendar.date(byAdding: .day, value: days, to: date) ?? date
            if let holiday = holidays[Self.key(day)] { return holiday }
            switch Self.calendar.component(.weekday, from: day) { case 1: return "U"; case 7: return "A"; default: return "W" }
        }
        let parts = Self.calendar.dateComponents([.hour, .minute], from: date)
        return Clock(minute: Double(parts.hour! * 60 + parts.minute!), yesterday: service(-1), today: service(0), tomorrow: service(1))
    }

    private enum Step { case start(miles: Double), ride(route: Int, line: Int, count: Int, wait: Double, minutes: Double), change(Double), hop(miles: Double) }
    private struct Label { let stop: Int; let minutes: Double; let cost: Double; let parent: Int; let step: Step; let fares: Int }

    /// The best trip with at most three rides.
    func find(_ query: TransitQuery) -> Itinerary? {
        let clock = clock(query.date)
        let banned = Set(routes.indices.filter { query.banned.contains(Self.name(routes[$0])) })
        func travel(_ miles: Double) -> Double { miles / query.mph * 60 }
        func stairs(_ stop: Int) -> Double { stops[stop].bus ? 0 : Self.stairs }

        var pool: [Label] = []
        var best = [Double](repeating: .infinity, count: stops.count)
        var frontier: [Int] = []
        func add(_ label: Label, to list: inout [Int]) {
            guard label.cost < best[label.stop] - 0.01, label.cost < query.limit else { return }
            best[label.stop] = label.cost
            pool.append(label)
            list.append(pool.count - 1)
        }

        // Buses stop on every other block, so keep only the closest stop on each bus line.
        var closest: [Int: (stop: Int, miles: Double)] = [:]
        for (stop, miles) in near(query.from, miles: query.reach) {
            if stops[stop].bus {
                guard miles <= (query.skating ? 0.8 : 0.4) else { continue }
                for (line, _) in serving[stop] where miles < closest[line]?.miles ?? .infinity { closest[line] = (stop, miles) }
            } else {
                let minutes = travel(miles) + Self.stairs
                add(Label(stop: stop, minutes: minutes, cost: minutes, parent: -1, step: .start(miles: miles), fares: 0), to: &frontier)
            }
        }
        for (stop, miles) in closest.values {
            add(Label(stop: stop, minutes: travel(miles), cost: travel(miles), parent: -1, step: .start(miles: miles), fares: 0), to: &frontier)
        }
        var exits: [Int: Double] = [:]
        for (stop, miles) in near(query.to, miles: query.reach) { exits[stop] = miles }
        guard !frontier.isEmpty, !exits.isEmpty else { return nil }

        var trains = [Double](repeating: 0, count: stops.count), weighted = trains
        var via = [Int](repeating: 0, count: stops.count), jumps = via
        var winner: (cost: Double, label: Int, miles: Double)?

        for round in 0..<3 {
            var arrived: [Int] = []
            for index in frontier {
                let label = pool[index], stop = label.stop
                guard label.cost <= best[stop] + 0.01, label.cost < winner?.cost ?? .infinity else { continue }
                let list = serving[stop]
                var start = 0
                while start < list.count {
                    let route = lines[list[start].line].route
                    var end = start
                    var touched: [Int] = []
                    while end < list.count, lines[list[end].line].route == route {
                        let (number, position) = list[end]
                        end += 1
                        let line = lines[number]
                        guard !banned.contains(route) else { continue }
                        let count = Double(clock.trains(line.trips, at: label.minutes - line.offsets[position]))
                        guard count > 0 else { continue }
                        for next in line.stops.indices.dropFirst(position + 1) {
                            let target = line.stops[next]
                            if trains[target] == 0 { touched.append(target) }
                            if count >= trains[target] { via[target] = number; jumps[target] = next - position }
                            trains[target] += count
                            weighted[target] += count * (line.offsets[next] - line.offsets[position])
                        }
                    }
                    start = end
                    for target in touched {
                        let wait = 30 / trains[target] + TransitRide.boarding(bus: stops[stop].bus), ride = weighted[target] / trains[target]
                        trains[target] = 0
                        weighted[target] = 0
                        let minutes = label.minutes + wait + ride
                        add(Label(stop: target, minutes: minutes, cost: label.cost + wait + ride + Self.boardingCost, parent: index,
                                  step: .ride(route: route, line: via[target], count: jumps[target], wait: wait, minutes: ride),
                                  fares: label.fares), to: &arrived)
                    }
                }
            }
            for index in arrived {
                let label = pool[index]
                guard label.cost <= best[label.stop] + 0.01, let miles = exits[label.stop] else { continue }
                let total = label.cost + stairs(label.stop) + travel(miles)
                if total < winner?.cost ?? query.limit { winner = (total, index, miles) }
            }
            guard round < 2 else { break }
            frontier = arrived
            // `best` holds arrivals. Changing platforms or skating to another stop starts the next ride.
            for index in arrived {
                let label = pool[index]
                guard label.cost <= best[label.stop] + 0.01, label.cost < winner?.cost ?? .infinity else { continue }
                for link in links[label.stop] {
                    add(Label(stop: link.to, minutes: label.minutes + link.minutes, cost: label.cost + link.minutes, parent: index,
                              step: .change(link.minutes), fares: label.fares), to: &frontier)
                }
                let here = stops[label.stop]
                for (target, miles) in near(here.spot, miles: query.skating && query.hops && !here.bus ? 1.2 : 0.2) where target != label.stop {
                    let there = stops[target]
                    guard !there.bus || miles <= 0.25 else { continue }
                    let time = travel(miles) + stairs(label.stop) + stairs(target)
                    let fare = !here.bus && !there.bus
                    add(Label(stop: target, minutes: label.minutes + time, cost: label.cost + time + (fare ? Self.fareCost : 0), parent: index,
                              step: .hop(miles: miles), fares: label.fares + (fare ? 1 : 0)), to: &frontier)
                }
            }
        }
        guard let winner else { return nil }
        return build(winner.label, miles: winner.miles, pool: pool, query: query)
    }

    private func build(_ last: Int, miles: Double, pool: [Label], query: TransitQuery) -> Itinerary {
        func travel(_ miles: Double) -> Double { miles / query.mph * 60 }
        func stairs(_ stop: TransitStop) -> Double { stop.bus ? 0 : Self.stairs }
        let end = stops[pool[last].stop]
        let walking = !query.skating
        var steps: [TransitStep] = [.move(TransitMove(from: end.spot, to: query.to, toward: "", miles: miles,
                                                      minutes: travel(miles), station: stairs(end), walking: walking))]
        var index = last
        while index >= 0 {
            let label = pool[index], stop = stops[label.stop]
            let before = label.parent >= 0 ? stops[pool[label.parent].stop] : stop
            switch label.step {
            case .start(let miles):
                steps.append(.move(TransitMove(from: query.from, to: stop.spot, toward: stop.name, miles: miles,
                                               minutes: travel(miles), station: stairs(stop), walking: walking)))
            case .ride(let route, let line, let count, let wait, let minutes):
                let start = lines[line].stops.firstIndex(of: before.index) ?? 0
                let path = lines[line].stops[start...min(start + count, lines[line].stops.count - 1)].map { stops[$0].spot }
                steps.append(.ride(TransitRide(route: routes[route], toward: lines[line].toward, from: before, to: stop, path: path,
                                               scheduledWait: wait, scheduled: minutes, wait: wait, minutes: minutes)))
            case .change(let minutes):
                steps.append(.move(TransitMove(from: before.spot, to: stop.spot, toward: stop.name, miles: 0, minutes: 0,
                                               station: minutes, inStation: true)))
            case .hop(let miles):
                steps.append(.move(TransitMove(from: before.spot, to: stop.spot, toward: stop.name, miles: miles,
                                               minutes: travel(miles), station: stairs(before) + stairs(stop), walking: walking)))
            }
            index = label.parent
        }
        return Itinerary(steps: steps.reversed(), extraFares: pool[last].fares)
    }
}
