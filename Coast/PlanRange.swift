import Foundation

enum Reach: Equatable, Sendable { case ok, tight, short }

struct Arrival: Equatable, Sendable {
    let low: Int
    let middle: Int
    let high: Int
    let reach: Reach

    init(charge: Int, usage: TripUsage, reserve: Int) {
        let edge = exp(1.28 * usage.spread)
        func left(_ used: Double) -> Int { max(0, min(charge, Int((Double(charge) - used).rounded(.down)))) }
        let expected = Double(charge) - usage.percent
        let worst = Double(charge) - usage.percent * edge
        low = left(usage.percent * edge)
        middle = left(usage.percent)
        high = left(usage.percent / edge)
        reach = expected < Double(max(1, reserve)) ? .short : worst < Double(reserve) ? .tight : .ok
    }

    /// Half the 80% band, in points.
    var margin: Int { max(1, Int((Double(high - low) / 2).rounded(.up))) }
}

struct ModePlan: Identifiable, Equatable, Sendable {
    let mode: Int
    let oneWay: Arrival
    let roundTrip: Arrival
    let usage: TripUsage
    var id: Int { mode }
    var name: String { Snapshot.modes[mode] }

    /// `modes` lists the mode numbers the board has. Nil allows every mode the energy model knows.
    static func all(_ energy: some TripEnergy, miles: Double, conditions: TripConditions,
                    charge: Int, reserve: Int, modes: [Int]? = nil) -> [ModePlan] {
        (0..<min(energy.modeCount, Snapshot.modes.count)).filter { modes?.contains($0) ?? true }.compactMap { mode in
            // The way back starts from what the way out leaves.
            guard let out = energy.usage(miles: miles, mode: mode, conditions: conditions, charge: Double(charge)),
                  let back = energy.usage(miles: miles, mode: mode, conditions: conditions.reversed, charge: Double(charge) - out.percent)
            else { return nil }
            return ModePlan(mode: mode, oneWay: Arrival(charge: charge, usage: out, reserve: reserve),
                            roundTrip: Arrival(charge: charge, usage: out + back, reserve: reserve), usage: out)
        }
    }

    /// The mode to plan around: the current one if it arrives, otherwise the fastest that does.
    static func pick(_ plans: [ModePlan], current: Int?) -> ModePlan? {
        let selected = plans.first { $0.mode == current }
        if let selected, selected.oneWay.reach == .ok { return selected }
        return plans.last { $0.oneWay.reach == .ok } ?? plans.last { $0.oneWay.reach == .tight } ?? selected ?? plans.first
    }

    static func advice(_ plans: [ModePlan], current: Int?) -> String? {
        guard !plans.isEmpty else { return nil }
        let there = plans.last { $0.oneWay.reach == .ok }
        let back = plans.last { $0.roundTrip.reach == .ok }
        guard let there else {
            guard let tight = plans.last(where: { $0.oneWay.reach == .tight }) else { return "Not enough battery in any mode." }
            return "Tight, even in \(tight.name)."
        }
        if let selected = plans.first(where: { $0.mode == current }), selected.oneWay.reach != .ok {
            let verb = selected.oneWay.reach == .short ? "won’t make it" : "is tight"
            return "\(selected.name) \(verb). Use \(there.name)" + (back?.mode == there.mode ? ", round trip OK." : ".")
        }
        guard let back else { return "One way only. Charge before heading back." }
        if back.mode == plans.last?.mode { return "Round trip OK in every mode." }
        if back.mode == there.mode { return "Round trip OK in \(back.name)." }
        return "Round trip OK in \(back.name). One way only in \(there.name)."
    }
}

/// What the plan promised when the ride or guided trip started, checked against its rides afterwards.
struct TripPromise: Codable, Equatable, Sendable {
    let start: Date
    let miles: Double
    let mode: Int
    let usage: TripUsage
    let minutes: Double
    /// The option it was made for, the recorded ride or the guided trip whose skate legs it covers, and the
    /// board whose checks it adds to. Nil in promises saved before they existed, and `board` for the demo.
    var option: String?
    var ride: UUID?
    var trip: UUID?
    var board: String?
    /// The guided trip reached its destination. Only then is it compared, so a partial trip never counts.
    var arrived = false
    /// Each skate leg's predicted time, in order. A guided trip binds each recorded ride to its leg.
    var legs: [LegPrediction]?
    var bound: [UUID: Int]?
    /// Coast rerouted the guided trip on its own. Its checks are kept and say so.
    var rerouted: Bool?

    /// Coast rerouted skate leg `leg`: it is compared with its new way from here on.
    mutating func reroute(leg: Int, _ way: LegReroute) {
        rerouted = true
        guard var legs, legs.indices.contains(leg) else { return }
        legs[leg] = legs[leg].rerouted(way)
        self.legs = legs
    }

    mutating func bind(ride: UUID, leg: Int) {
        guard legs?.indices.contains(leg) == true else { return }
        bound = (bound ?? [:]).merging([ride: leg]) { _, new in new }
    }

    /// One check per leg whose ride is known: the promise's own ride for a plain trip, or a bound ride for a
    /// guided one. Never matched by start time or mileage alone.
    func timing(_ rides: [Ride]) -> [TimingCheck] {
        matched(rides).compactMap { pair in
            var check = pair.leg.check(pair.ride)
            if rerouted == true { check?.rerouted = true }
            return check
        }
    }

    /// Each leg with its known ride, in leg order.
    func matched(_ rides: [Ride]) -> [(leg: LegPrediction, ride: Ride)] {
        guard let legs else { return [] }
        let pairs: [(leg: Int, ride: Ride)] = rides.compactMap { ride in
            if let leg = bound?[ride.id] { return (leg, ride) }
            return ride.id == self.ride && legs.count == 1 ? (0, ride) : nil
        }
        return pairs.sorted { $0.leg < $1.leg }.map { (legs[$0.leg], $0.ride) }
    }

    /// Battery left at the destination, updated from this ride's own use. Needs no GPS. A guided trip's bound ride
    /// has its own leg and the skate legs after it still to go (Release20-Plan M5).
    func arrival(_ ride: Ride, reserve: Int) -> Arrival {
        let ahead = bound?[ride.id].flatMap { leg in legs.map { $0[leg...].reduce(0) { $0 + $1.miles } } } ?? miles
        let left = max(0, ahead - ride.miles)
        var logRate = log(max(0.01, usage.percent) / max(0.01, miles)), spread = usage.spread
        if ride.miles >= 0.3, ride.spent >= 2 {
            let error = hypot(0.6 / Double(ride.spent), 0.15)
            let a = 1 / (spread * spread), b = 1 / (error * error)
            let seen = min(logRate + 0.7, max(logRate - 0.7, log(Double(ride.spent) / ride.miles)))
            logRate = (logRate * a + seen * b) / (a + b)
            spread = (1 / (a + b)).squareRoot()
        }
        return Arrival(charge: ride.remaining, usage: TripUsage(percent: exp(logRate) * left, spread: spread), reserve: reserve)
    }

    /// Nil when the rides weren't the planned trip: another mode, a gap, or too far from the planned miles.
    func check(_ rides: [Ride]) -> TripCheck? {
        let ridden = rides.reduce(0) { $0 + $1.miles }, used = rides.reduce(0) { $0 + $1.spent }
        guard !rides.isEmpty, rides.allSatisfy({ $0.clean && !$0.interrupted && $0.mode == mode && $0.segments == nil }),
              used >= 3, miles > 0.2, (0.75...1.35).contains(ridden / miles) else { return nil }
        let expected = usage.percent * ridden / miles
        guard expected > 0 else { return nil }
        return TripCheck(expected: expected, used: used, board: board)
    }
}

/// The best battery figure available, and how old it is.
struct ChargeReading: Codable, Equatable, Sendable {
    let percent: Int
    let date: Date
    var manual = false

    static func latest(_ readings: [ChargeReading?], at now: Date) -> ChargeReading? {
        readings.compactMap { $0 }.filter { (0...100).contains($0.percent) && $0.date <= now.addingTimeInterval(5) }
            .max { $0.date < $1.date }
    }

    func isCurrent(at now: Date) -> Bool { now.timeIntervalSince(date) < 35 }
}
