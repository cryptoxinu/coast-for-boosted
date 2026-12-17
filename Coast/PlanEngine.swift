import Foundation

struct TripPath: Equatable, Sendable {
    enum Style: Equatable, Sendable { case skate, walk, ride(String) }
    var spots: [Spot]
    let style: Style
}

struct TripOption: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable { case skate, transit, apple }
    let id: String
    let kind: Kind
    /// The route with average schedule times. `itinerary` has the current ones.
    let draft: Itinerary
    var paths: [TripPath] = []
    var notices: [String] = []
    var conditions = TripConditions()
    /// Apple's total, for the option without steps.
    var fixedMinutes = 0.0

    // Filled in by `timed`.
    private(set) var itinerary: Itinerary
    private(set) var modes: [ModePlan] = []
    /// Nil when the battery level is unknown or the board stays off.
    private(set) var battery: ModePlan?
    private(set) var minutes = 0.0
    private(set) var running = true
    private(set) var alert: ServiceAlert?

    init(id: String, kind: Kind, draft: Itinerary = Itinerary(steps: [], extraFares: 0), fixedMinutes: Double = 0) {
        self.id = id
        self.kind = kind
        self.draft = draft
        self.fixedMinutes = fixedMinutes
        itinerary = draft
        minutes = kind == .apple ? fixedMinutes : draft.minutes
    }

    var rides: [TransitRide] { itinerary.rides }
    var skateMiles: Double { draft.moves.reduce(0) { $0 + ($1.walking ? 0 : $1.miles) } }
    var walkMiles: Double { draft.moves.reduce(0) { $0 + ($1.walking ? $1.miles : 0) } }
    var skateMinutes: Double { itinerary.moves.reduce(0) { $0 + ($1.walking ? 0 : $1.minutes) } }
    var isLive: Bool { !rides.isEmpty && rides.first?.departs != nil }
    var lines: String { rides.map(\.line).joined(separator: " → ") }

    /// What the skated legs run on. Walking legs and legs without street data are left out.
    var quality: RouteQuality? {
        RouteQuality.blend(draft.moves.compactMap { move in move.walking ? nil : move.quality.map { ($0, move.miles) } })
    }

    /// Skated miles on legs with street data. A leg whose street route failed keeps a straight-line guess with none.
    var coveredMiles: Double { draft.moves.reduce(0) { $0 + ($1.walking || $1.quality == nil ? 0 : $1.miles) } }
    /// The share of skated miles with street data, 0 to 1.
    var coverage: Double { skateMiles > 0 ? min(1, coveredMiles / skateMiles) : 0 }
    /// Under this coverage Coast makes no claim about the whole route: no score, and no Smoothest.
    static let minimumCoverage = 0.5

    /// Road quality of the skated legs, from the miles that have street data. Nil when nothing is skated, when
    /// less than half of it has street data, or when there is none, as outside NYC.
    var road: RoadScore? {
        guard skateMiles > 0.05, let quality, coverage >= Self.minimumCoverage else { return nil }
        return RoadScore(quality, miles: coveredMiles, coverage: coverage)
    }

    /// When to set off for the first live departure, by the same rule as trip guidance. Nil once that is
    /// under a minute away, when the card says when the train leaves instead.
    func leaveBy(from now: Date) -> Date? {
        guard let departs = rides.first?.departs, let first = TripTiming.firstRide(self) else { return nil }
        let leave = TripTiming.leaveBy(departs, minutesToPlatform: first.minutes)
        return leave.timeIntervalSince(now) >= 60 ? leave : nil
    }

    /// Works out times, battery and alerts for one ride mode. Needs no network, so previews are instant.
    func timed(_ rider: PlanRider, mode: Int?, live: LiveTransit, at now: Date) -> TripOption {
        var result = self
        if skateMiles > 0.05, let charge = rider.charge, let energy = rider.energy {
            result.modes = ModePlan.all(energy, miles: skateMiles, conditions: conditions, charge: charge.percent, reserve: rider.reserve,
                                        modes: rider.modes)
        } else { result.modes = [] }
        result.battery = result.modes.first { $0.mode == mode } ?? ModePlan.pick(result.modes, current: rider.mode)
        let speed = result.battery?.mode ?? mode ?? rider.mode ?? 2
        guard kind != .apple else { return result }
        var clock = now
        result.running = true
        result.itinerary.steps = draft.steps.map { step in
            switch step {
            case .move(var move):
                if !move.inStation {
                    move.minutes = move.walking ? move.miles / TransitOptions.walkingMPH * 60
                        : rider.pace.minutes(miles: move.miles, quality: move.quality, mode: speed)
                }
                clock += (move.minutes + move.station) * 60
                return .move(move)
            case .ride(var ride):
                switch live.departure(for: ride, after: clock, now: now) {
                case .at(let departs, let minutes, let route, let stops):
                    // Another line can get there first. Its own stop count applies, and the scheduled terminal doesn't.
                    ride.liveStops = route == ride.route ? nil : stops
                    ride.route = route
                    ride.departs = departs
                    ride.wait = departs.timeIntervalSince(clock) / 60
                    ride.minutes = minutes
                case .notRunning: result.running = false
                case .unknown:
                    ride.departs = nil
                    ride.wait = ride.scheduledWait
                    ride.minutes = ride.scheduled
                }
                clock += (ride.wait + ride.minutes) * 60
                return .ride(ride)
            }
        }
        result.minutes = result.itinerary.minutes
        result.alert = live.alert(for: result.rides.filter { !$0.bus }.map(\.line))
        return result
    }
}

struct TripContext: Equatable, Sendable {
    var weather: RideWeather?
    var dark = false
}

/// Compares options in minutes. Every penalty is a project choice.
enum TripScore {
    static func cost(_ option: TripOption, _ context: TripContext) -> Double? {
        guard option.running else { return nil }
        var cost = option.minutes
        let skating = option.skateMinutes
        if skating > 0.5 {
            switch option.battery?.oneWay.reach {
            case .short: return nil
            case .tight: cost += 12
            default: break
            }
            if option.battery?.oneWay.reach == .ok, option.battery?.roundTrip.reach == .short { cost += 3 }
            switch context.weather?.road {
            case .ice: return nil
            case .rain: cost += 10 + skating * 2
            case .wet: cost += 4 + skating * 0.5
            default: break
            }
            if let quality = option.quality {
                cost += skating * (0.2 * (1 - quality.lanes) + quality.rough)
            }
            if context.dark { cost += skating * 0.1 }
        }
        if !option.rides.isEmpty {
            // A missed connection costs more than the average wait suggests.
            cost += 2 + Double(option.rides.count - 1) * 3 + Double(option.draft.extraFares) * 3
            if case .rain = context.weather?.road { cost += option.walkMiles * 8 }
        }
        // Apple gives a time but no steps, so prefer an option Coast can explain when they're close.
        if option.kind == .apple { cost += 5 }
        return cost
    }

    static func ranked(_ options: [TripOption], _ context: TripContext) -> [TripOption] {
        var scored: [(option: TripOption, cost: Double)] = []
        for option in options {
            if let cost = cost(option, context) { scored.append((option, cost)) }
        }
        // Road quality is a mild weight, at most half a minute, so it settles near-ties without hiding a faster option.
        // Without skating there's no rough surface, so no road score costs nothing.
        func ranking(_ item: (option: TripOption, cost: Double)) -> Double { item.cost + roadWeight(item.option) }
        scored.sort { a, b in ranking(a) == ranking(b) ? a.option.id < b.option.id : ranking(a) < ranking(b) }
        return scored.map(\.option)
    }

    /// Up to half a minute for the roughest route, nothing for a perfect one or one without skating.
    static func roadWeight(_ option: TripOption) -> Double { 0.5 * (1 - Double(option.road?.value ?? 100) / 100) }

    /// The option with clearly the best road quality among those the rider can take.
    static func smoothest(_ options: [TripOption], _ context: TripContext) -> String? {
        let scored = options.filter { cost($0, context) != nil }
            .compactMap { option in option.road.map { (option.id, $0.value) } }.sorted { $0.1 > $1.1 }
        guard scored.count > 1, scored[0].1 >= 70, scored[0].1 - scored[1].1 >= 5 else { return nil }
        return scored[0].0
    }

    /// Says when skating replaces a change of trains, and what it saves.
    static func shortcut(_ option: TripOption, among others: [TripOption]) -> String? {
        guard option.kind == .transit, option.skateMiles > 0, let first = option.rides.first else { return nil }
        // Compare with the usual way: the same first line, then a change to another one.
        let usual = others.filter { other in
            other.running && other.rides.count > option.rides.count && other.draft.extraFares == 0
                && other.rides.first?.line == first.line && other.rides.first?.from == first.from
        }.min { $0.minutes < $1.minutes }
        if let usual {
            let saved = Int(usual.minutes - option.minutes)
            let skipped = usual.rides[option.rides.count].line
            guard saved >= 2, let last = option.rides.last else { return nil }
            return "Skip the \(skipped). Skate from \(last.to.name) and save \(saved) min."
        }
        guard let hop = option.itinerary.moves.dropFirst().dropLast().first(where: { !$0.inStation && !$0.walking && $0.miles >= 0.15 }) else { return nil }
        let direct = others.filter { $0.running && $0.id != option.id && $0.kind == .transit && $0.draft.extraFares == 0 }.map(\.minutes).min()
        guard let direct, direct - option.minutes >= 2 else { return nil }
        return "Skate between trains to \(hop.toward). Saves \(Int(direct - option.minutes)) min."
    }

    static func reason(_ best: TripOption, among options: [TripOption], _ context: TripContext) -> String {
        let skate = options.first { $0.kind == .skate }
        guard best.kind != .skate else {
            switch context.weather?.road {
            case .rain: return "Rain on the way. Skating is still quickest."
            case .wet: return "Streets are wet. Take it slow."
            default: break
            }
            if best.battery?.oneWay.reach == .tight { return "Battery is tight." }
            if let other = options.filter({ $0.kind != .skate && $0.running }).min(by: { $0.minutes < $1.minutes }), other.minutes - best.minutes >= 2 {
                return "\(Int(other.minutes - best.minutes)) min faster than transit."
            }
            return (best.quality?.lanes ?? 0) >= 0.5 ? "\(Int((best.quality?.lanes ?? 0) * 100))% bike lanes." : "Best balance of time and effort."
        }
        switch context.weather?.road {
        case .ice: return "Streets may be icy. Don’t skate."
        case .rain where best.skateMiles < (skate?.skateMiles ?? 0): return "Keeps you out of the rain."
        default: break
        }
        if let text = shortcut(best, among: options) { return text }
        switch skate?.battery?.oneWay.reach {
        case .short: return "Not enough battery to skate the whole way."
        case .tight: return "Battery is tight for the whole way."
        default: break
        }
        if let skate, skate.minutes - best.minutes >= 2 { return "\(Int(skate.minutes - best.minutes)) min faster than skating." }
        if context.weather?.road == .wet { return "Streets are wet." }
        return "About as fast as skating, with less battery."
    }
}

/// Different ways to mix skating and transit: skate far or near, skip a change, avoid a line, or walk.
enum TransitOptions {
    static let walkingMPH = 3.0

    static func find(_ map: TransitMap, from start: Spot, to end: Spot, at date: Date, skateMPH: Double) -> [TripOption] {
        var found: [TripOption] = []
        var seen: Set<String> = []
        @discardableResult
        func add(_ change: (inout TransitQuery) -> Void) -> Itinerary? {
            var query = TransitQuery(from: start, to: end, date: date, mph: skateMPH)
            change(&query)
            guard !Task.isCancelled, let trip = map.find(query) else { return nil }
            let id = (query.skating ? "skate/" : "walk/") + trip.signature
            if seen.insert(id).inserted { found.append(TripOption(id: id, kind: .transit, draft: trip)) }
            return trip
        }
        let best = add { _ in }
        add { $0.reach = 1.2 }
        // The usual trip with changes, so a skipped change has something to beat.
        let usual = add { $0.reach = 0.5; $0.hops = false }
        add { $0.skating = false; $0.mph = walkingMPH; $0.reach = 0.8 }
        var lines: [String] = []
        for line in ((best?.rides ?? []) + (usual?.rides ?? [])).map(\.line) where !lines.contains(line) { lines.append(line) }
        for line in lines.prefix(3) { add { $0.banned = [line] } }
        if lines.count > 1 { add { $0.banned = Set(lines) } }
        return found
    }
}
