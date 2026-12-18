import MapKit
import OSLog

/// The trip's re-check against Apple Maps before boarding: Apple's transit ETA from
/// where the rider is, leaving at the trip's clock. It goes through the app's one MapKit pause, so after Apple
/// throttles a plan, a reroute or this check, none asks until the pause ends, and its answers count as answers there.
/// It shares Plan's allowance: one Apple request per 2 minutes for the same places, keyed by where the rider
/// is, so a rider standing still, or one who just tapped Go, asks once. Only with Coast on screen, and nothing waits on
/// the answer.
@MainActor
final class TripAppleCheck: AppleTransitChecking {
    static let shared = TripAppleCheck()

    /// The app's check. `-plan-offline` UI runs ask Apple nothing, as their plans don't.
    static var forLaunch: TripAppleCheck? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-plan-offline") { return nil }
        #endif
        return shared
    }
    var maps: MapsPause = .shared
    /// The 2-minute allowance per pair of places, shared with Plan's pair.
    var limit: AppleTransitLimit = .shared
    var now: () -> Date = { .now }
    /// Where the rider is, as Apple will be asked from: the last location Core Location has. Nil asks nothing.
    var here: () -> Spot? = { CLLocationManager().location.map { Spot(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude) } }
    /// Apple's answer from the current location. Tests give their own.
    var directions: (Spot, Date) async throws -> Date = TripAppleCheck.fromHere

    func transitArrival(to end: Spot, leaving: Date) async -> Date? {
        let now = now()
        guard maps.allows(at: now), let start = here(), await limit.claim(from: start, to: end, at: now) else { return nil }
        do {
            let arrival = try await directions(end, leaving)
            maps.answered(asked: now)
            return arrival
        } catch {
            if PlanFailure(error) == .busy { maps.throttled(at: now) }
            Logger(subsystem: "Coast", category: "Trip").notice("Apple transit re-check failed: \(String(describing: PlanFailure(error)))")
            return nil
        }
    }

    func handoff(to end: Spot, name: String) -> DirectionsHandoff { DirectionsHandoff(appleTransitTo: end, name: name) }

    private static func fromHere(to end: Spot, leaving: Date) async throws -> Date {
        try await AppleRoutes.limited {
            let request = MKDirections.Request()
            request.source = .forCurrentLocation()
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: end.lat,
                                                                                                     longitude: end.lon)))
            request.transportType = .transit
            request.departureDate = leaving
            return try await MKDirections(request: request).calculateETA().expectedArrivalDate
        }
    }
}

extension DirectionsHandoff {
    /// The rest of a trip in Apple Maps by transit, from where the rider is: the one tap on "Apple Maps now N min
    /// faster". Apple picks the lines.
    init(appleTransitTo end: Spot, name: String) {
        app = .apple
        from = nil
        fromName = nil
        to = end
        toName = name
        via = []
        mode = .transit
        note = "Check the line and stops in Maps."
    }
}
