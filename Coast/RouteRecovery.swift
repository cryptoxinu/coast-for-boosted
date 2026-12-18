import Foundation
import Observation

/// Off the accepted route (S22): a pointer back to it, or a new route for the rest of this leg that Coast fetches and
/// uses on its own, as Apple Maps and Google Maps do. `TripSession` decides when (`RerouteGate`) and swaps the route;
/// this holds what the card shows. A missed connection is still offered: Maps for the rest of the trip, on a tap.
@MainActor @Observable
final class RouteRecovery {
    enum State: Equatable {
        case idle
        /// Pointing at the nearest part of the route ahead. Works offline.
        case back
        case loading
        /// The last request failed. The pointer stays until Coast tries again.
        case failed(String)
    }

    static let offline = "Can’t get directions. Your route is still here."

    /// After a missed connection (`TripGuide.missed`), the rest of the trip by transit in Maps, from the stop that was
    /// missed. Asked once the rider has tapped the offer, whatever the clock says now.
    static func rest(_ guide: TripGuide) -> DirectionsHandoff? {
        guide.recovery.map { DirectionsHandoff(rest: $0.from, to: $0.to, name: guide.destination) }
    }

    private(set) var state = State.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Bumped on every new request or cancel, so a late answer is dropped.
    @ObservationIgnored private var request = 0

    func back() {
        cancel()
        state = .back
    }

    /// Asks for routes from here to the leg's end. `landed` runs on the main actor unless the request was replaced or
    /// cancelled first.
    func fetch(from: Spot, to: Spot, walking: Bool, source: any FollowRouteSource,
               landed: @escaping @MainActor (Result<[FrozenRoute], PlanFailure>) -> Void) {
        cancel()
        let mine = request
        state = .loading
        task = Task { [weak self] in
            let result: Result<[FrozenRoute], PlanFailure>
            do { result = .success(try await source.routes(from: from, to: to, walking: walking)) } catch { result = .failure(PlanFailure(error)) }
            guard let self, !Task.isCancelled, self.request == mine else { return }
            self.task = nil
            landed(result)
        }
    }

    func failed(_ text: String) {
        cancel()
        state = .failed(text)
    }

    func cancel() {
        request += 1
        task?.cancel()
        task = nil
        state = .idle
    }
}
