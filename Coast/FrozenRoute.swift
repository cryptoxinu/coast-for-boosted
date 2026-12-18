import MapKit

// The street route the rider accepted, copied out of Apple's `MKRoute` once, at acceptance. Coast
// follows this copy for the whole leg: a new plan, a refresh or a reroute never changes it, only an
// explicit "Use new route". Kept in memory and in the trip's resume file, never in ride history.

/// One Apple step: its localized instruction, notice, length and its own piece of the line.
struct FrozenStep: Codable, Equatable, Sendable {
    let instructions: String
    let notice: String?
    let meters: Double
    let path: [Spot]
}

struct FrozenRoute: Codable, Equatable, Sendable {
    /// What Apple was asked for. A skate leg with no cycling data falls back to walking directions.
    enum Mode: String, Codable, Sendable { case cycling, walking, walkingFallback }

    let path: [Spot]
    let steps: [FrozenStep]
    let mode: Mode
    let meters: Double
    let notices: [String]

    var walking: Bool { mode != .cycling }
    var miles: Double { meters / 1609.344 }

    /// Apple's walking answer, for Walk. Nil for a cycling route: its turns can use streets or paths a walk
    /// shouldn't, so they are never spoken on foot.
    var walked: FrozenRoute? {
        mode == .cycling ? nil : FrozenRoute(path: path, steps: steps, mode: .walking, meters: meters, notices: notices)
    }

    /// The item whose route shares the most of `route`'s turns, by Apple's instructions, so a route planned again
    /// from a few steps on still counts as the same streets. Nil when none shares a turn, or two share as many.
    static func closest<T>(to route: FrozenRoute, among items: [T], by key: (T) -> FrozenRoute?) -> T? {
        let turns = Set(route.steps.map(\.instructions).filter { !$0.isEmpty })
        let scored = items.map { item in (item, key(item).map { Set($0.steps.map(\.instructions)).intersection(turns).count } ?? 0) }
            .sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 > 0, scored.dropFirst().first?.1 != best.1 else { return nil }
        return best.0
    }
}

extension FrozenRoute {
    init(_ route: MKRoute, mode: Mode) {
        self.init(path: route.polyline.spots,
                  steps: route.steps.map { step in
                      FrozenStep(instructions: step.instructions, notice: step.notice, meters: step.distance, path: step.polyline.spots)
                  },
                  mode: mode, meters: route.distance, notices: route.advisoryNotices)
    }
}

extension MKPolyline {
    var spots: [Spot] {
        UnsafeBufferPointer(start: points(), count: pointCount).map { Spot(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude) }
    }
}

extension TripOption {
    /// The accepted street route of each skate or walk leg, numbered as `TripLeg.build` numbers legs.
    var followRoutes: [Int: FrozenRoute] {
        var result: [Int: FrozenRoute] = [:], leg = 0
        for step in itinerary.steps {
            switch step {
            case .ride: leg += 1
            case .move(let move):
                guard !move.inStation else { continue }
                if let route = move.route { result[leg] = route }
                leg += 1
            }
        }
        return result
    }
}

/// Fresh street routes for one leg, for "New route from here". Same Apple request as the planner.
protocol FollowRouteSource: Sendable {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute]
}

struct AppleFollowRoutes: FollowRouteSource {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute] {
        if !walking {
            do { return try await calculate(from, to, .cycling) } catch {
                guard PlanFailure(error) == .noRoute else { throw error }
            }
        }
        return try await calculate(from, to, .walking, fallback: !walking)
    }

    private func calculate(_ from: Spot, _ to: Spot, _ type: MKDirectionsTransportType, fallback: Bool = false) async throws -> [FrozenRoute] {
        let mode: FrozenRoute.Mode = type == .cycling ? .cycling : fallback ? .walkingFallback : .walking
        // The planner's 15-second budget, which stops waiting even though MapKit ignores cancellation.
        return try await AppleRoutes.limited {
            try await MKDirections(request: Self.request(from, to, type)).calculate().routes.map { FrozenRoute($0, mode: mode) }
        }
    }

    static func request(_ from: Spot, _ to: Spot, _ type: MKDirectionsTransportType) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.coordinate))
        request.transportType = type
        // Plan's alternates, so a reroute ranks the same choices Plan would.
        request.requestsAlternateRoutes = type == .cycling
        return request
    }
}
