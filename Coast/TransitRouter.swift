import Foundation

/// Timetable parts combined into one network, searched with RAPTOR (Delling, Pajor and Werneck, "Round-Based
/// Public Transit Routing", 2012). Built once per load and read-only after that, apart from the per-day trip lists,
/// which are built on first use under a lock. Uses Foundation only, so Tools/TransitBench can compile it alone.
final class TransitNetwork: @unchecked Sendable {
    struct PatternInfo: Sendable {
        let part: Int
        let local: Int
        let route: Int
        let direction: Int
        let firstTrip: Int
        let tripCount: Int
        let stopCount: Int
        /// Into `patternStops` and `patternFlags`.
        let firstStop: Int
        let bus: Bool
    }
    struct Link: Sendable {
        enum Kind: UInt8, Sendable { case station, walk, street }
        let to: Int32
        let seconds: Int32
        let kind: Kind
    }
    /// The active trips of each pattern on one service day, as local trip indices sorted by start.
    struct DaySlice: Sendable {
        let start: [Int32]
        let trips: [Int32]
    }
    private struct Cell: Hashable, Sendable { let x: Int; let y: Int }

    let parts: [Timetable]
    let stops: [TransitStop]
    let stopPart: [Int32]
    let stopBase: [Int]
    let routes: [String]
    let patterns: [PatternInfo]
    let patternStops: [Int32]
    let patternFlags: [UInt8]
    private let servingStart: [Int32]
    private let servingEntries: [(pattern: Int32, position: Int32)]
    private let linkStart: [Int32]
    private let links: [Link]
    /// Seconds to change lines without leaving a stop.
    let change: [Int32]
    private let grid: [Cell: [Int32]]
    private let stopIndex: [String: Int32]
    private let routePatterns: [String: [Int32]]
    /// Per part, (first trip, pattern) sorted by first trip, to find a trip's pattern.
    private let tripPatterns: [[(first: Int, pattern: Int32)]]

    private let lock = NSLock()
    private var slices: [(day: ServiceDay, slice: DaySlice)] = []
    private var keyTables: [Int: [(key: UInt64, trip: UInt32)]] = [:]

    // Project rules, kept from the schedule planner.
    static let stairs = 120
    /// Seconds to reach the doors. A run leaving the moment the rider arrives is a missed run.
    static let boardingMargin = 45.0
    static let sameStationChange: Int32 = 180
    static let linkMiles = 0.25
    static let linkMPH = 3.0
    static let daysCached = 3

    init(parts: [Timetable]) {
        self.parts = parts
        var stops: [TransitStop] = [], stopPart: [Int32] = [], stopBase: [Int] = []
        var routeIndex: [String: Int] = [:], routes: [String] = []
        var patterns: [PatternInfo] = [], patternStops: [Int32] = [], patternFlags: [UInt8] = []
        var tripPatterns: [[(first: Int, pattern: Int32)]] = []
        for (number, part) in parts.enumerated() {
            let base = stops.count
            stopBase.append(base)
            for index in 0..<part.stopCount {
                let stop = part.stop(index)
                stops.append(TransitStop(index: base + index, id: stop.id, name: stop.bus ? TransitMap.title(stop.name) : stop.name,
                                         spot: stop.spot, accessible: stop.accessible, bus: stop.bus))
                stopPart.append(Int32(number))
            }
            var local: [Int] = []
            for index in 0..<part.routeCount {
                let name = part.routeName(index)
                if routeIndex[name] == nil { routeIndex[name] = routes.count; routes.append(name) }
                local.append(routeIndex[name]!)
            }
            var byTrip: [(first: Int, pattern: Int32)] = []
            for index in 0..<part.patternCount {
                let pattern = part.pattern(index)
                byTrip.append((pattern.firstTrip, Int32(patterns.count)))
                patterns.append(PatternInfo(part: number, local: index, route: local[pattern.route], direction: pattern.direction,
                                            firstTrip: pattern.firstTrip, tripCount: pattern.tripCount, stopCount: pattern.stopCount,
                                            firstStop: patternStops.count, bus: part.part == .bus))
                for position in 0..<pattern.stopCount {
                    patternStops.append(Int32(base + part.patternStop(pattern, position)))
                    patternFlags.append(part.patternFlags(pattern, position))
                }
            }
            tripPatterns.append(byTrip.sorted { $0.first < $1.first })
        }
        self.stops = stops
        self.stopPart = stopPart
        self.stopBase = stopBase
        self.routes = routes
        self.patterns = patterns
        self.patternStops = patternStops
        self.patternFlags = patternFlags
        self.tripPatterns = tripPatterns

        var serving = [[(pattern: Int32, position: Int32)]](repeating: [], count: stops.count)
        var byRoute: [String: [Int32]] = [:]
        for (index, pattern) in patterns.enumerated() {
            for position in 0..<pattern.stopCount {
                serving[Int(patternStops[pattern.firstStop + position])].append((Int32(index), Int32(position)))
            }
            byRoute[routes[pattern.route], default: []].append(Int32(index))
        }
        routePatterns = byRoute
        var servingStart: [Int32] = [0], servingEntries: [(pattern: Int32, position: Int32)] = []
        for list in serving {
            servingEntries += list
            servingStart.append(Int32(servingEntries.count))
        }
        self.servingStart = servingStart
        self.servingEntries = servingEntries

        let grid = Dictionary(grouping: stops.indices.map(Int32.init)) { Self.cell(stops[Int($0)].spot) }
        self.grid = grid
        var stopIndex: [String: Int32] = [:]
        for stop in stops { stopIndex[Self.key(stop.id, bus: stop.bus)] = Int32(stop.index) }
        self.stopIndex = stopIndex

        // Changes and links: GTFS transfers, bus walks, and walks between the subway and buses.
        var change = stops.map { $0.bus ? Int32(0) : Self.sameStationChange }
        var table = [[Link]](repeating: [], count: stops.count)
        for (number, part) in parts.enumerated() {
            let base = stopBase[number]
            for index in 0..<part.transferCount {
                let transfer = part.transfer(index)
                let from = base + transfer.from, to = base + transfer.to
                if from == to {
                    change[from] = Int32(transfer.seconds)
                } else {
                    table[from].append(Link(to: Int32(to), seconds: Int32(transfer.seconds), kind: transfer.kind == 0 ? .station : .walk))
                }
            }
        }
        if parts.contains(where: { $0.part == .bus }) && parts.contains(where: { $0.part == .subway }) {
            for stop in stops where !stop.bus {
                for (target, miles) in Self.near(stop.spot, miles: Self.linkMiles, grid: grid, stops: stops) where stops[target].bus {
                    let seconds = Int32((miles / Self.linkMPH * 3600).rounded()) + Int32(Self.stairs)
                    table[stop.index].append(Link(to: Int32(target), seconds: seconds, kind: .street))
                    table[target].append(Link(to: Int32(stop.index), seconds: seconds, kind: .street))
                }
            }
        }
        self.change = change
        var linkStart: [Int32] = [0], links: [Link] = []
        for list in table {
            links += list
            linkStart.append(Int32(links.count))
        }
        self.linkStart = linkStart
        self.links = links
    }

    static func key(_ id: String, bus: Bool) -> String { (bus ? "b:" : "s:") + id }

    func stop(id: String, bus: Bool) -> Int? { stopIndex[Self.key(id, bus: bus)].map(Int.init) }

    func patterns(ofRoute route: String) -> [Int32] { routePatterns[route] ?? [] }

    @inline(__always) func serving(_ stop: Int) -> ArraySlice<(pattern: Int32, position: Int32)> {
        servingEntries[Int(servingStart[stop])..<Int(servingStart[stop + 1])]
    }

    @inline(__always) func links(from stop: Int) -> ArraySlice<Link> { links[Int(linkStart[stop])..<Int(linkStart[stop + 1])] }

    func link(from: Int, to: Int) -> Link? { links(from: from).first { Int($0.to) == to } }

    /// The pattern holding a part's trip.
    func pattern(part: Int, trip: Int) -> Int? {
        let list = tripPatterns[part]
        var low = 0, high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].first <= trip { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let pattern = Int(list[low - 1].pattern)
        return trip < patterns[pattern].firstTrip + patterns[pattern].tripCount ? pattern : nil
    }

    private static func cell(_ spot: Spot) -> Cell { Cell(x: Int((spot.lon * 100).rounded(.down)), y: Int((spot.lat * 100).rounded(.down))) }

    /// Stops within a street distance. Streets add about 30% to the straight line.
    func near(_ spot: Spot, miles: Double) -> [(stop: Int, miles: Double)] {
        Self.near(spot, miles: miles, grid: grid, stops: stops)
    }

    private static func near(_ spot: Spot, miles: Double, grid: [Cell: [Int32]], stops: [TransitStop]) -> [(stop: Int, miles: Double)] {
        let home = cell(spot), span = Int((miles / 0.5).rounded(.up))
        var result: [(stop: Int, miles: Double)] = []
        for x in home.x - span...home.x + span {
            for y in home.y - span...home.y + span {
                for stop in grid[Cell(x: x, y: y)] ?? [] {
                    let distance = spot.miles(to: stops[Int(stop)].spot) * 1.3
                    if distance <= miles { result.append((Int(stop), distance)) }
                }
            }
        }
        return result
    }

    /// The nearest entrance of a station that lets riders in (or out), with its street miles. Nil for buses and
    /// stations without entrance data, which use the station point.
    func entrance(of stop: Int, from spot: Spot, exit: Bool) -> (entrance: Entrance, miles: Double)? {
        guard !stops[stop].bus else { return nil }
        let part = Int(stopPart[stop])
        return parts[part].entrances(of: stop - stopBase[part]).filter { exit ? $0.exit : $0.entry }
            .map { ($0, spot.miles(to: $0.spot) * 1.3) }.min { $0.1 < $1.1 }
    }

    // MARK: Days

    /// Active trips per pattern on a service day. Kept for the last three days asked for.
    func slice(_ day: ServiceDay) -> DaySlice {
        lock.lock()
        defer { lock.unlock() }
        if let found = slices.first(where: { $0.day == day }) { return found.slice }
        var start: [Int32] = [0], trips: [Int32] = []
        start.reserveCapacity(patterns.count + 1)
        let indices = parts.map { $0.dayIndex(day) }
        for pattern in patterns {
            if let index = indices[pattern.part] {
                let part = parts[pattern.part]
                for trip in pattern.firstTrip..<(pattern.firstTrip + pattern.tripCount)
                where part.runs(service: part.service(ofTrip: trip), dayIndex: index) {
                    trips.append(Int32(trip))
                }
            }
            start.append(Int32(trips.count))
        }
        let slice = DaySlice(start: start, trips: trips)
        slices.append((day, slice))
        if slices.count > Self.daysCached { slices.removeFirst() }
        return slice
    }

    // MARK: Live keys

    /// The trips of a part whose live key hashes to `key`, sorted for binary search and built on first use.
    func trips(part: Int, key: UInt64) -> [Int] {
        lock.lock()
        if keyTables[part] == nil {
            let timetable = parts[part]
            keyTables[part] = (0..<timetable.tripCount).map { (timetable.key($0), UInt32($0)) }.sorted { $0.key < $1.key }
        }
        let table = keyTables[part]!
        lock.unlock()
        var low = 0, high = table.count
        while low < high {
            let middle = (low + high) / 2
            if table[middle].key < key { low = middle + 1 } else { high = middle }
        }
        var result: [Int] = []
        while low < table.count, table[low].key == key {
            result.append(Int(table[low].trip))
            low += 1
        }
        return result
    }
}

/// One RAPTOR search. Times are seconds from the origin of the service day before the query's.
struct TransitSearch {
    private static let unreached = Int32.max
    private static let margin = Int32(TransitNetwork.boardingMargin)

    enum ReadyKind: UInt8 { case none, access, change, link, hop }

    let network: TransitNetwork
    let query: TransitQuery
    let days: [ServiceDay]
    /// Seconds from the search origin to each day's origin.
    let shifts: [Int32]
    let start: Int32
    private let slices: [TransitNetwork.DaySlice]
    private let banned: Set<Int>

    // Labels per round. Arrivals by ride; ready times after changing, walking or skating.
    private var arrive: [[Int32]] = []
    private var boardStop: [[Int32]] = []
    private var ridePattern: [[Int32]] = []
    private var rideTrip: [[Int32]] = []
    private var rideDay: [[UInt8]] = []
    private var boardPosition: [[UInt16]] = []
    private var alightPosition: [[UInt16]] = []
    private var ready: [[Int32]] = []
    private var readyKind: [[ReadyKind]] = []
    private var readyFrom: [[Int32]] = []
    private var readyRound: [[UInt8]] = []
    private var bestArrive: [Int32] = []
    private var accessMiles: [Int: Double] = [:]
    private var exits: [Int: Double] = [:]

    struct Winner { let round: Int; let stop: Int; let door: Int32 }
    private(set) var winners: [Winner] = []

    init(network: TransitNetwork, query: TransitQuery) {
        self.network = network
        self.query = query
        let today = ServiceDay(containing: query.date)
        let hour = ServiceDay.calendar.component(.hour, from: query.date)
        days = [today.adding(-1), today] + (hour >= 20 ? [today.adding(1)] : [])
        let origin = days[0].origin
        shifts = days.map { Int32($0.origin.timeIntervalSince(origin).rounded()) }
        start = Int32(query.date.timeIntervalSince(origin).rounded())
        slices = days.map(network.slice)
        banned = Set(network.routes.indices.filter { query.banned.contains(TransitMap.name(network.routes[$0])) })
    }

    @inline(__always) private func travel(_ miles: Double) -> Int32 { Int32((miles / query.mph * 3600).rounded()) }
    @inline(__always) private func stairs(_ stop: Int) -> Int32 { network.stops[stop].bus ? 0 : Int32(TransitNetwork.stairs) }

    /// Runs the rounds. False when cancelled.
    mutating func run() -> Bool {
        let count = network.stops.count, rounds = max(1, query.maxRides)
        func fresh<T>(_ value: T) -> [[T]] { [[T]](repeating: [T](repeating: value, count: count), count: rounds + 1) }
        arrive = fresh(Self.unreached)
        boardStop = fresh(-1)
        ridePattern = fresh(-1)
        rideTrip = fresh(-1)
        rideDay = fresh(0)
        boardPosition = fresh(0)
        alightPosition = fresh(0)
        ready = [[Int32](repeating: Self.unreached, count: count)]
        readyKind = [[ReadyKind](repeating: .none, count: count)]
        readyFrom = [[Int32](repeating: -1, count: count)]
        readyRound = [[UInt8](repeating: 0, count: count)]
        bestArrive = [Int32](repeating: Self.unreached, count: count)

        // Access. Rail stations at their nearest entrance; buses only at the closest stop of each pattern.
        var marked = Set<Int>()
        var closest: [Int32: (stop: Int, miles: Double)] = [:]
        for (stop, miles) in network.near(query.from, miles: query.reach) {
            if network.stops[stop].bus {
                guard miles <= (query.skating ? 0.8 : 0.4) else { continue }
                for entry in network.serving(stop) where miles < closest[entry.pattern]?.miles ?? .infinity {
                    closest[entry.pattern] = (stop, miles)
                }
            } else {
                let walk = network.entrance(of: stop, from: query.from, exit: false)?.miles ?? miles
                guard walk <= query.reach else { continue }
                setAccess(stop, miles: walk, marked: &marked)
            }
        }
        for (stop, miles) in closest.values { setAccess(stop, miles: miles, marked: &marked) }
        for (stop, miles) in network.near(query.to, miles: query.reach) {
            let walk = network.entrance(of: stop, from: query.to, exit: true)?.miles ?? miles
            if walk <= query.reach { exits[stop] = walk }
        }
        guard !marked.isEmpty, !exits.isEmpty else { return true }

        var bound = start + Int32(query.limit * 60)
        for round in 1...rounds {
            if Task.isCancelled { return false }
            ready.append(ready[round - 1])
            readyKind.append(readyKind[round - 1])
            readyFrom.append(readyFrom[round - 1])
            readyRound.append(readyRound[round - 1])
            let arrived = scan(round, marked: marked, bound: bound)
            // The door, from every stop reached on this round.
            var best: Winner?
            for stop in arrived {
                guard let miles = exits[stop] else { continue }
                let door = arrive[round][stop] + stairs(stop) + travel(miles)
                if door < (best?.door ?? bound) { best = Winner(round: round, stop: stop, door: door) }
            }
            if let best {
                winners.append(best)
                bound = best.door
            }
            marked = relax(round, arrived: arrived, bound: bound)
            if marked.isEmpty { break }
        }
        return true
    }

    private mutating func setAccess(_ stop: Int, miles: Double, marked: inout Set<Int>) {
        let time = start + travel(miles) + stairs(stop)
        guard time < ready[0][stop] else { return }
        ready[0][stop] = time
        readyKind[0][stop] = .access
        accessMiles[stop] = miles
        marked.insert(stop)
    }

    /// Rides every pattern through a marked stop. Returns the stops whose arrival improved.
    private mutating func scan(_ round: Int, marked: Set<Int>, bound: Int32) -> [Int] {
        var queue: [Int32: Int32] = [:]
        for stop in marked {
            for entry in network.serving(stop) where !banned.contains(network.patterns[Int(entry.pattern)].route) {
                queue[entry.pattern] = min(queue[entry.pattern] ?? .max, entry.position)
            }
        }
        var improved: [Int] = []
        let previous = round - 1
        for (index, first) in queue {
            let pattern = network.patterns[Int(index)], part = network.parts[pattern.part]
            // The trip ridden so far: its day, local index and where it was boarded.
            var trip = -1, day = 0, boarded = 0, boardedAt = -1
            for position in Int(first)..<pattern.stopCount {
                let stop = Int(network.patternStops[pattern.firstStop + position])
                let flags = network.patternFlags[pattern.firstStop + position]
                if trip >= 0, flags & Timetable.dropOffForbidden == 0 {
                    let time = shifts[day] + Int32(part.arrival(trip: trip, position))
                    if time < bestArrive[stop], time < bound {
                        if arrive[round][stop] == Self.unreached { improved.append(stop) }
                        arrive[round][stop] = time
                        bestArrive[stop] = time
                        boardStop[round][stop] = Int32(boardedAt)
                        ridePattern[round][stop] = index
                        rideTrip[round][stop] = Int32(trip)
                        rideDay[round][stop] = UInt8(day)
                        boardPosition[round][stop] = UInt16(boarded)
                        alightPosition[round][stop] = UInt16(position)
                    }
                }
                let readyTime = ready[previous][stop]
                guard readyTime != Self.unreached, flags & Timetable.pickupForbidden == 0 else { continue }
                let earliest = readyTime + Self.margin
                if trip >= 0, shifts[day] + Int32(part.departure(trip: trip, position)) <= earliest { continue }
                if let next = boardable(pattern, Int(index), position, earliest),
                   trip < 0 || next.departs < shifts[day] + Int32(part.departure(trip: trip, position)) {
                    (trip, day, boarded, boardedAt) = (next.trip, next.day, position, stop)
                }
            }
        }
        return improved
    }

    /// The first trip of a pattern leaving a position at or after `earliest`, over the search days.
    private func boardable(_ pattern: TransitNetwork.PatternInfo, _ index: Int, _ position: Int, _ earliest: Int32)
        -> (trip: Int, day: Int, departs: Int32)? {
        let part = network.parts[pattern.part]
        var best: (trip: Int, day: Int, departs: Int32)?
        for (day, slice) in slices.enumerated() {
            let low0 = Int(slice.start[index]), high0 = Int(slice.start[index + 1])
            guard low0 < high0 else { continue }
            let target = Int(earliest - shifts[day])
            var low = low0, high = high0
            while low < high {
                let middle = (low + high) / 2
                if part.departure(trip: Int(slice.trips[middle]), position) < target { low = middle + 1 } else { high = middle }
            }
            guard low < high0 else { continue }
            let trip = Int(slice.trips[low])
            let departs = shifts[day] + Int32(part.departure(trip: trip, position))
            if departs < best?.departs ?? .max { best = (trip, day, departs) }
        }
        return best
    }

    /// Changes, links and skated hops from the stops reached this round. Returns the stops to scan next.
    private mutating func relax(_ round: Int, arrived: [Int], bound: Int32) -> Set<Int> {
        var marked = Set<Int>()
        func offer(_ stop: Int, _ time: Int32, _ kind: ReadyKind, from: Int) {
            guard time < ready[round][stop], time < bound else { return }
            ready[round][stop] = time
            readyKind[round][stop] = kind
            readyFrom[round][stop] = Int32(from)
            readyRound[round][stop] = UInt8(round)
            marked.insert(stop)
        }
        for stop in arrived {
            let time = arrive[round][stop]
            guard time == bestArrive[stop] else { continue }
            offer(stop, time + network.change[stop], .change, from: stop)
            for link in network.links(from: stop) { offer(Int(link.to), time + link.seconds, .link, from: stop) }
            guard !network.stops[stop].bus else { continue }
            let reach = query.skating && query.hops ? 1.2 : 0.2
            for (target, miles) in network.near(network.stops[stop].spot, miles: reach) where target != stop && !network.stops[target].bus {
                offer(target, time + travel(miles) + 2 * Int32(TransitNetwork.stairs), .hop, from: stop)
            }
        }
        return marked
    }

    // MARK: Results

    /// The trip ending with `winner`, rebuilt from the labels.
    func itinerary(_ winner: Winner) -> Itinerary {
        let origin = days[0].origin
        func date(_ time: Int32) -> Date { origin.addingTimeInterval(TimeInterval(time)) }
        func minutes(_ seconds: Int32) -> Double { Double(seconds) / 60 }
        let walking = !query.skating
        let end = network.stops[winner.stop]
        let exitMiles = exits[winner.stop] ?? 0
        var steps: [TransitStep] = [.move(TransitMove(
            from: end.spot, to: query.to, toward: "", miles: exitMiles, minutes: minutes(travel(exitMiles)),
            station: minutes(stairs(winner.stop)), walking: walking,
            entrance: network.entrance(of: winner.stop, from: query.to, exit: true)?.entrance))]
        var fares = 0
        var round = winner.round, stop = winner.stop
        while true {
            let board = Int(boardStop[round][stop]), pattern = Int(ridePattern[round][stop])
            let trip = Int(rideTrip[round][stop]), day = Int(rideDay[round][stop])
            let first = Int(boardPosition[round][stop]), last = Int(alightPosition[round][stop])
            let readyAt = ready[round - 1][board]
            steps.append(.ride(ride(pattern: pattern, trip: trip, day: day, first: first, last: last, ready: date(readyAt))))
            let kind = readyKind[round - 1][board], from = Int(readyFrom[round - 1][board]), back = Int(readyRound[round - 1][board])
            let here = network.stops[board]
            switch kind {
            case .access, .none:
                let miles = accessMiles[board] ?? 0
                steps.append(.move(TransitMove(from: query.from, to: here.spot, toward: here.name, miles: miles,
                                               minutes: minutes(travel(miles)), station: minutes(stairs(board)), walking: walking,
                                               entrance: network.entrance(of: board, from: query.from, exit: false)?.entrance)))
                return Itinerary(steps: steps.reversed(), extraFares: fares)
            case .change:
                steps.append(.move(TransitMove(from: here.spot, to: here.spot, toward: here.name, miles: 0, minutes: 0,
                                               station: minutes(readyAt - arrive[back][from]), inStation: true)))
            case .link:
                let there = network.stops[from]
                let link = network.link(from: from, to: board)
                if link?.kind == .station {
                    steps.append(.move(TransitMove(from: there.spot, to: here.spot, toward: here.name, miles: 0, minutes: 0,
                                                   station: minutes(readyAt - arrive[back][from]), inStation: true)))
                } else {
                    let miles = there.spot.miles(to: here.spot) * 1.3, total = readyAt - arrive[back][from]
                    let station = stairs(from) + stairs(board)
                    steps.append(.move(TransitMove(from: there.spot, to: here.spot, toward: here.name, miles: miles,
                                                   minutes: minutes(total - station), station: minutes(station), walking: walking)))
                }
            case .hop:
                let there = network.stops[from]
                let miles = there.spot.miles(to: here.spot) * 1.3
                steps.append(.move(TransitMove(from: there.spot, to: here.spot, toward: here.name, miles: miles,
                                               minutes: minutes(travel(miles)), station: minutes(2 * Int32(TransitNetwork.stairs)),
                                               walking: walking)))
                fares += 1
            }
            (round, stop) = (back, from)
        }
    }

    /// A ride on one run, from a board position to an alight position.
    func ride(pattern index: Int, trip: Int, day: Int, first: Int, last: Int, ready: Date?) -> TransitRide {
        let origin = days[day].origin
        return Self.ride(network, pattern: index, trip: trip, day: days[day], origin: origin, first: first, last: last, ready: ready)
    }

    static func ride(_ network: TransitNetwork, pattern index: Int, trip: Int, day: ServiceDay, origin: Date, first: Int, last: Int,
                     ready: Date?) -> TransitRide {
        let pattern = network.patterns[index], part = network.parts[pattern.part]
        let record = part.trip(trip)
        let calls = (first...last).map { position in
            let stop = network.stops[Int(network.patternStops[pattern.firstStop + position])]
            return StopCall(stop: stop.id, name: stop.name, spot: stop.spot,
                            arrives: origin.addingTimeInterval(TimeInterval(part.arrival(trip: trip, position))),
                            departs: origin.addingTimeInterval(TimeInterval(part.departure(trip: trip, position))))
        }
        let departs = calls[0].departs, arrives = calls[calls.count - 1].arrives
        let wait = ready.map { departs.timeIntervalSince($0) / 60 } ?? 0
        let minutes = arrives.timeIntervalSince(departs) / 60
        var path = calls.map(\.spot)
        if !pattern.bus, !record.approximateShape, let shape = part.shape(part.pattern(pattern.local), from: first, to: last), shape.count >= 2 {
            path = [calls[0].spot] + shape.dropFirst().dropLast() + [calls[calls.count - 1].spot]
        }
        let headsign = part.string(record.headsign)
        let from = network.stops[Int(network.patternStops[pattern.firstStop + first])]
        let to = network.stops[Int(network.patternStops[pattern.firstStop + last])]
        var ride = TransitRide(route: network.routes[pattern.route], toward: pattern.bus ? TransitMap.title(headsign) : headsign,
                               from: from, to: to, path: path, scheduledWait: wait, scheduled: minutes, wait: wait, minutes: minutes)
        ride.run = RunKey(part: part.part, generation: part.generation, day: day, trip: UInt32(trip), match: part.key(trip))
        ride.source = .scheduled
        ride.calls = calls
        ride.scheduledDeparts = departs
        ride.scheduledArrives = arrives
        return ride
    }
}

extension TransitNetwork {
    /// A scheduled run of one pattern between two of its positions.
    struct Run: Sendable {
        let pattern: Int
        let trip: Int
        let day: ServiceDay
        let first: Int
        let last: Int
        let departs: Date
    }

    /// Where a pattern can be boarded at `from` and left later at `to`. Nil when it doesn't serve both in order.
    func positions(_ pattern: Int, from: Int, to: Int) -> (first: Int, last: Int)? {
        let info = patterns[pattern]
        for first in 0..<info.stopCount where Int(patternStops[info.firstStop + first]) == from {
            guard patternFlags[info.firstStop + first] & Timetable.pickupForbidden == 0 else { continue }
            for last in (first + 1)..<info.stopCount where Int(patternStops[info.firstStop + last]) == to {
                if patternFlags[info.firstStop + last] & Timetable.dropOffForbidden == 0 { return (first, last) }
            }
        }
        return nil
    }

    /// How far ahead of its timetable a bus is taken to run when telling apart two passes at one stop.
    static let busAhead: TimeInterval = 180

    /// Where one trip was boarded at `from` around `near`, and the first stop at `to` after it where a rider may get
    /// off. A loop passes a stop more than once. Buses run late far more than early, so the pass is the last one
    /// scheduled no more than `busAhead` after `near`, or the first, and the exit must follow that pass. Nil when that
    /// pass can't be boarded or no exit follows it: the other pass's exit isn't this ride's.
    func positions(_ pattern: Int, trip: Int, day: ServiceDay, from: Int, to: Int, near: Date) -> (first: Int, last: Int)? {
        let info = patterns[pattern], part = parts[info.part]
        let latest = near.timeIntervalSince(day.origin) + Self.busAhead
        let passes = (0..<info.stopCount).filter { Int(patternStops[info.firstStop + $0]) == from }
        guard let first = passes.last(where: { Double(part.departure(trip: trip, $0)) <= latest }) ?? passes.first,
              patternFlags[info.firstStop + first] & Timetable.pickupForbidden == 0 else { return nil }
        let last = ((first + 1)..<info.stopCount).first {
            Int(patternStops[info.firstStop + $0]) == to && patternFlags[info.firstStop + $0] & Timetable.dropOffForbidden == 0
        }
        return last.map { (first, $0) }
    }

    /// The next scheduled runs of a route between two stops, leaving at or after `ready`, soonest first.
    func scheduled(route: String, from: Int, to: Int, after ready: Date, limit: Int) -> [Run] {
        let today = ServiceDay(containing: ready)
        var found: [Run] = []
        for index in patterns(ofRoute: route) {
            let pattern = Int(index)
            guard let (first, last) = positions(pattern, from: from, to: to) else { continue }
            let part = parts[patterns[pattern].part]
            for day in [today.adding(-1), today, today.adding(1)] {
                let slice = slice(day), origin = day.origin
                let target = Int(ready.timeIntervalSince(origin).rounded(.up))
                var low = Int(slice.start[pattern]), high = Int(slice.start[pattern + 1])
                let end = high
                while low < high {
                    let middle = (low + high) / 2
                    if part.departure(trip: Int(slice.trips[middle]), first) < target { low = middle + 1 } else { high = middle }
                }
                for position in low..<min(end, low + limit) {
                    let trip = Int(slice.trips[position])
                    found.append(Run(pattern: pattern, trip: trip, day: day, first: first, last: last,
                                     departs: origin.addingTimeInterval(TimeInterval(part.departure(trip: trip, first)))))
                }
            }
        }
        return Array(found.sorted { $0.departs < $1.departs }.prefix(limit))
    }

    /// A run as a departure the rider can take, with its timetable calls.
    func departure(_ run: Run, source: TimeSource = .scheduled, fetched: Date? = nil) -> RideDeparture {
        let ride = TransitSearch.ride(self, pattern: run.pattern, trip: run.trip, day: run.day, origin: run.day.origin,
                                      first: run.first, last: run.last, ready: nil)
        return RideDeparture(departs: ride.calls[0].departs, arrives: ride.calls[ride.calls.count - 1].arrives, source: source,
                             route: ride.route, toward: ride.toward, run: ride.run, calls: ride.calls, fetched: fetched)
    }

    /// `scheduled`, by stop ids, as departures.
    func runs(route: String, from: String, to: String, bus: Bool, after ready: Date, limit: Int) -> [RideDeparture] {
        guard let from = stop(id: from, bus: bus), let to = stop(id: to, bus: bus) else { return [] }
        return scheduled(route: route, from: from, to: to, after: ready, limit: limit).map { departure($0) }
    }
}

extension TransitNetwork {
    /// A pattern's commonest headsign.
    func headsign(_ pattern: Int) -> String {
        let info = patterns[pattern], part = parts[info.part]
        return part.string(part.pattern(info.local).headsign)
    }
}
