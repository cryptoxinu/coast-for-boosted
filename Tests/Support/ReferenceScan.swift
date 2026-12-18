import Foundation
@testable import Coast

/// An exhaustive time-expanded scan with the router's rules, for checking RAPTOR. It reads the timetable directly,
/// tries every active trip at every stop each round, and keeps nothing but the earliest ready time per stop.
/// Covers one subway part, station-point access and egress, GTFS transfers and same-station changes. No hops.
struct ReferenceScan {
    let part: Timetable

    /// The earliest time at the door with at most `rides` rides, or nil.
    func earliest(from: Spot, to: Spot, at date: Date, reach: Double, mph: Double, rides: Int, limit: Double = 180) -> Date? {
        let today = ServiceDay(containing: date)
        let hour = ServiceDay.calendar.component(.hour, from: date)
        let days = [today.adding(-1), today] + (hour >= 20 ? [today.adding(1)] : [])
        let stairs = 120.0, margin = LiveTransit.margin
        func street(_ a: Spot, _ b: Spot) -> Double { a.miles(to: b) * 1.3 }
        func seconds(_ miles: Double) -> Double { (miles / mph * 3600).rounded() }

        let count = part.stopCount
        var ready = [Double](repeating: .infinity, count: count)
        var exits: [Int: Double] = [:]
        for stop in 0..<count {
            let spot = part.stop(stop).spot
            if street(from, spot) <= reach { ready[stop] = date.timeIntervalSince1970 + seconds(street(from, spot)) + stairs }
            if street(to, spot) <= reach { exits[stop] = seconds(street(to, spot)) + stairs }
        }
        var change = [Double](repeating: 180, count: count)
        var links: [(from: Int, to: Int, seconds: Double)] = []
        for index in 0..<part.transferCount {
            let transfer = part.transfer(index)
            if transfer.from == transfer.to { change[transfer.from] = Double(transfer.seconds) }
            else { links.append((transfer.from, transfer.to, Double(transfer.seconds))) }
        }
        var best = Double.infinity
        for _ in 0..<rides {
            var arrive = [Double](repeating: .infinity, count: count)
            for index in 0..<part.patternCount {
                let pattern = part.pattern(index)
                for trip in pattern.firstTrip..<(pattern.firstTrip + pattern.tripCount) {
                    let record = part.trip(trip)
                    for day in days where part.runs(service: record.service, on: day) {
                        let origin = day.origin.timeIntervalSince1970
                        var boarded = false
                        for position in 0..<pattern.stopCount {
                            let stop = part.patternStop(pattern, position), flags = part.patternFlags(pattern, position)
                            if boarded, flags & Timetable.dropOffForbidden == 0 {
                                arrive[stop] = min(arrive[stop], origin + Double(part.arrival(record, position)))
                            }
                            if !boarded, flags & Timetable.pickupForbidden == 0, ready[stop] + margin <= origin + Double(part.departure(record, position)) {
                                boarded = true
                            }
                        }
                    }
                }
            }
            for (stop, egress) in exits where arrive[stop] < .infinity { best = min(best, arrive[stop] + egress) }
            var next = ready
            for stop in 0..<count where arrive[stop] < .infinity { next[stop] = min(next[stop], arrive[stop] + change[stop]) }
            for link in links where arrive[link.from] < .infinity { next[link.to] = min(next[link.to], arrive[link.from] + link.seconds) }
            ready = next
        }
        guard best < date.timeIntervalSince1970 + limit * 60 else { return nil }
        return Date(timeIntervalSince1970: best)
    }
}
