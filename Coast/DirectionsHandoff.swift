import MapKit
import UIKit

/// Who gives the turns. Coast follows the accepted route; Maps and Google Maps make their own.
enum Navigator: String, Codable, Sendable { case coast, apple, google }

/// The current leg, handed to another app. Apple Maps and Google Maps plan their own streets; stops along
/// the accepted route pull them toward it, and the note says plainly that they may still differ.
struct DirectionsHandoff: Equatable, Sendable {
    enum Mode: String, Sendable { case walking, cycling, transit }
    /// Coast's limit on stops: enough to hold the route at its turns, few enough not to clutter a walk.
    static let maximumStops = 3

    let app: Navigator
    /// Nil means from where the rider is.
    let from: Spot?
    let fromName: String?
    let to: Spot
    let toName: String
    let via: [Spot]
    let mode: Mode
    let note: String

    /// `waypoints` is false before iOS 18.4, where Apple Maps takes only a start and an end.
    init(app: Navigator, leg: TripLeg, route: FrozenRoute?, along: Double?, here: Spot?, waypoints: Bool) {
        self.app = app
        toName = leg.endName
        if let ride = leg.ride {
            from = ride.from.spot
            fromName = ride.from.name
            to = ride.to.spot
            via = []
            mode = .transit
            note = "Check the line and stops in Maps."
            return
        }
        from = here
        fromName = nil
        to = route?.path.last ?? leg.end
        mode = leg.kind == .walk || route?.walking == true ? .walking : .cycling
        via = route.map { Self.stops($0, after: along ?? 0) } ?? []
        let usesStops = !via.isEmpty && (app == .google || waypoints)
        let name = app == .google ? "Google Maps" : "Maps"
        note = usesStops ? "\(name) gets \(via.count) stop\(via.count == 1 ? "" : "s") on your route. Streets between may differ."
            : "\(name) picks its own streets. They may differ from your route."
    }

    /// The rest of a trip after a missed connection: transit in Apple Maps from the stop that was missed.
    init(rest stop: TransitStop, to end: Spot, name: String) {
        app = .apple
        from = stop.spot
        fromName = stop.name
        to = end
        toName = name
        via = []
        mode = .transit
        note = "Check the line and stops in Maps."
    }

    /// Points just past the turns still ahead, on the street each turn leads into, spread along the leg.
    static func stops(_ route: FrozenRoute, after along: Double) -> [Spot] {
        let index = RouteIndex(route.path)
        let turns = RouteFollower.cues(route, index).filter { cue in
            cue.turn != .arrive && cue.turn != .straight && cue.along > along + 50 && cue.along < index.length - 50
        }
        guard !turns.isEmpty else { return [] }
        let picked = turns.count <= maximumStops ? turns
            : (0..<maximumStops).map { turns[($0 * 2 + 1) * turns.count / (maximumStops * 2)] }
        return picked.map { index.spot(at: min(index.length, $0.along + 25)) }
    }

    private static func pair(_ spot: Spot) -> String { String(format: "%.6f,%.6f", spot.lat, spot.lon) }

    /// Apple's unified Maps URL, iOS 18.4 and later, with the stops as repeated waypoints.
    var appleURL: URL {
        var parts = URLComponents(string: "https://maps.apple.com/directions")!
        var items: [URLQueryItem] = []
        if let from { items.append(URLQueryItem(name: "source", value: Self.pair(from))) }
        items.append(URLQueryItem(name: "destination", value: Self.pair(to)))
        items += via.map { URLQueryItem(name: "waypoint", value: Self.pair($0)) }
        items.append(URLQueryItem(name: "mode", value: mode.rawValue))
        parts.queryItems = items
        return parts.url!
    }

    /// Google's Maps URL. Stops aren't taken for transit.
    var googleURL: URL {
        var parts = URLComponents(string: "https://www.google.com/maps/dir/")!
        var items = [URLQueryItem(name: "api", value: "1")]
        if let from { items.append(URLQueryItem(name: "origin", value: Self.pair(from))) }
        items.append(URLQueryItem(name: "destination", value: Self.pair(to)))
        items.append(URLQueryItem(name: "travelmode", value: mode == .cycling ? "bicycling" : mode.rawValue))
        if mode != .transit, !via.isEmpty { items.append(URLQueryItem(name: "waypoints", value: via.map(Self.pair).joined(separator: "|"))) }
        parts.queryItems = items
        return parts.url!
    }
}

/// Opens another navigator. The real one asks UIKit and MapKit; tests use a fake.
@MainActor
protocol MapsOpening {
    /// Google Maps is offered only when it's installed.
    var hasGoogle: Bool { get }
    /// Whether Apple Maps can take stops (iOS 18.4 and later).
    var waypoints: Bool { get }
    func open(_ handoff: DirectionsHandoff) async -> Bool
}

@MainActor
struct SystemMapsOpener: MapsOpening {
    var hasGoogle: Bool { UIApplication.shared.canOpenURL(URL(string: "comgooglemaps://")!) }

    var waypoints: Bool {
        if #available(iOS 18.4, *) { true } else { false }
    }

    func open(_ handoff: DirectionsHandoff) async -> Bool {
        switch handoff.app {
        case .coast: return false
        case .google:
            // The installed app only. No silent fallback to a web page.
            return await UIApplication.shared.open(handoff.googleURL, options: [.universalLinksOnly: true])
        case .apple:
            if waypoints { return await UIApplication.shared.open(handoff.appleURL) }
            let start = handoff.from.map { TripMaps.item(handoff.fromName ?? "Start", $0) } ?? MKMapItem.forCurrentLocation()
            let mode: String = switch handoff.mode {
            case .walking: MKLaunchOptionsDirectionsModeWalking
            case .cycling: MKLaunchOptionsDirectionsModeCycling
            case .transit: MKLaunchOptionsDirectionsModeTransit
            }
            return MKMapItem.openMaps(with: [start, TripMaps.item(handoff.toName, handoff.to)],
                                      launchOptions: [MKLaunchOptionsDirectionsModeKey: mode])
        }
    }
}

/// Apple Maps has full NYC transit directions, so the transit part can open there.
enum TripMaps {
    /// What every Apple Maps handoff says when Maps doesn't open (request audit, blocker 9).
    static let openFailure = "Couldn’t open Apple Maps."
    static func item(_ name: String, _ spot: Spot) -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: spot.coordinate))
        item.name = name
        return item
    }
}
