import Foundation
@testable import Coast

/// Scheduled runs from a fixed list, for tests that need re-timing before the timetable router is in place.
/// A run serves a ride when its route matches and, if it lists calls, it calls at the ride's two stops in order.
struct FixedSchedule: ScheduleSource {
    var generation = "fixed"
    var departures: [RideDeparture]

    init(_ departures: [RideDeparture], generation: String = "fixed") {
        self.departures = departures
        self.generation = generation
    }

    func runs(for ride: TransitRide, after ready: Date, limit: Int) -> [RideDeparture] {
        let serving = departures.filter { run in
            guard run.route == ride.route, run.departs >= ready else { return false }
            guard let first = run.calls.first, let last = run.calls.last else { return true }
            return first.stop == ride.from.id && last.stop == ride.to.id
        }
        return Array(serving.sorted { $0.departs < $1.departs }.prefix(limit))
    }
}
