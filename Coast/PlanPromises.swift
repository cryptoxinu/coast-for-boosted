import Foundation
import Observation

/// Settles Plan's promise from the app, whatever tab shows: at launch, and whenever the
/// recording ride, the saved rides, the guided trip or the trip waiting to resume changes. A ride's check and leg
/// times are learned whether or not Plan is ever opened, and whether its ride saves before or after its trip closes.
@MainActor
final class PromiseKeeper {
    typealias Rides = @MainActor () -> (active: Ride?, saved: [Ride], board: String?)

    private let plan: PlanModel
    private weak var trips: TripSession?
    private let rides: Rides
    private let noteTemperature: @MainActor (Double, UUID) -> Void
    /// How many times it has settled, so a test can wait for the next one.
    private(set) var settles = 0
    /// What the last settle saw. The rides live inside the session's preferences, so any settings write wakes the
    /// observation; only a change to the rides, the board or the trip settles again (delta audit N5).
    private var seen: Seen?

    private struct Seen: Equatable {
        let active: Ride?
        /// Saved rides don't change once saved, so their ids say when one arrives or goes.
        let saved: [UUID]
        let board: String?
        let guiding: Bool
    }

    init(plan: PlanModel, trips: TripSession, noteTemperature: @escaping @MainActor (Double, UUID) -> Void = { _, _ in },
         rides: @escaping Rides) {
        self.plan = plan
        self.trips = trips
        self.rides = rides
        self.noteTemperature = noteTemperature
    }

    /// The app's keeper, over the board session's rides.
    convenience init(plan: PlanModel, trips: TripSession, session: BoardSession) {
        self.init(plan: plan, trips: trips, noteTemperature: { [weak session] in session?.noteTemperature($0, ride: $1) }) { [weak session] in
            guard let session else { return (nil, [], nil) }
            return (session.active, session.prefs.rides, PlanModel.checkBoard(session))
        }
    }

    /// Call after `TripSession.loadResumable()`, so a trip waiting to resume keeps its promise.
    func start() { settle() }

    private func settle() {
        let (active, saved, board, open) = withObservationTracking {
            let (active, saved, board) = rides()
            return (active, saved, board, trips?.guide?.id ?? trips?.resumable?.id)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.settle() }
        }
        // A trip still open, or waiting to resume after Coast was killed, keeps its own promise. Another trip started
        // since doesn't hold back the first one's comparison.
        let guiding = open != nil && open == plan.promise?.trip
        let now = Seen(active: active, saved: saved.map(\.id), board: board, guiding: guiding)
        guard now != seen else { return }
        seen = now
        plan.follow(active, rides: saved, board: board, guiding: guiding)
        if let active, let celsius = plan.temperature(of: active) { noteTemperature(celsius, active.id) }
        settles += 1
    }
}
