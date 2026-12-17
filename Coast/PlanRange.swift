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
            guard let out = energy.usage(miles: miles, mode: mode, conditions: conditions),
                  let back = energy.usage(miles: miles, mode: mode, conditions: conditions.reversed) else { return nil }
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

/// What the plan promised when the ride started, checked against the ride afterwards.
struct TripPromise: Codable, Equatable, Sendable {
    let start: Date
    let miles: Double
    let mode: Int
    let usage: TripUsage
    let minutes: Double

    /// Battery left at the destination, updated from this ride's own use. Needs no GPS.
    func arrival(_ ride: Ride, reserve: Int) -> Arrival {
        let left = max(0, miles - ride.miles)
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

    /// Nil when the ride wasn't the planned trip.
    func check(_ ride: Ride) -> TripCheck? {
        guard ride.clean, !ride.interrupted, ride.mode == mode, ride.spent >= 3, miles > 0.2,
              (0.75...1.35).contains(ride.miles / miles) else { return nil }
        let expected = usage.percent * ride.miles / miles
        guard expected > 0 else { return nil }
        return TripCheck(expected: expected, used: ride.spent)
    }
}

struct TripCheck: Codable, Equatable, Sendable {
    let expected: Double
    let used: Int
    var miss: Double { log(Double(used) / expected) }

    /// Typical error in battery points over recent trips.
    static func typicalError(_ checks: [TripCheck]) -> Int? {
        let errors = checks.suffix(10).map { abs($0.expected - Double($0.used)) }.sorted()
        guard errors.count >= 3 else { return nil }
        return max(1, Int(errors[errors.count / 2].rounded(.up)))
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
