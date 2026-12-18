#if DEBUG
import Foundation

/// Fixtures for UI tests and screenshots. Never in a release build. `-trip-no-location` gives no fixes;
/// `-trip-replay` skates the followed route at 7 m/s from a fake stream; `-trip-sample` starts a followed
/// skate trip in Williamsburg at launch; `-trip-off-route` starts 80 m before the first turn and carries straight on past it;
/// `-trip-overdue` moves the sample trip's clock 2 h on once it starts, so it ends on its own with Resume offered.
@MainActor
final class SampleLocation: TripLocating {
    var state = TripLocation.State.off
    var onFixes: (([TripFix]) -> Void)?
    private let replays: Bool
    private let strays: Bool
    /// The route to skate: the session's followed one, set once the session exists.
    var route: () -> FrozenRoute? = { nil }
    private var task: Task<Void, Never>?

    init(arguments: [String]) {
        replays = arguments.contains("-trip-replay")
        strays = arguments.contains("-trip-off-route")
    }

    func start(_ precision: TripLocation.Precision) {
        guard replays else { return }
        state = .on
        task?.cancel()
        task = Task { [weak self] in
            var along = 0.0, path: [Spot] = [], turn = Double.infinity
            while !Task.isCancelled, let self {
                if let route = self.route(), route.path != path {
                    path = route.path
                    turn = RouteFollower(route: route).cues.first?.along ?? .infinity
                    // Straying starts near the turn, so a UI test waits seconds, not minutes.
                    along = self.strays ? max(0, turn - 80) : 0
                }
                if !path.isEmpty {
                    let index = RouteIndex(path)
                    var spot = index.spot(at: min(along, index.length))
                    if self.strays, along > turn {
                        // Carries straight on past the first turn, off the route.
                        let corner = index.spot(at: turn), before = index.spot(at: turn - 20), k = (along - turn) / 20
                        spot = Spot(lat: corner.lat + (corner.lat - before.lat) * k, lon: corner.lon + (corner.lon - before.lon) * k)
                    }
                    self.onFixes?([TripFix(spot: spot, accuracy: 5, time: .now)])
                    along += 7
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        state = .off
    }
}

/// Speech for UI tests: nothing is said aloud.
@MainActor
final class SilentSpeech: SpeechOutput {
    var style = TurnVoice.Style.normal
    var onInterruption: ((Bool) -> Void)?
    func speak(_ text: String, started: @escaping @MainActor (Bool) -> Void) { started(true) }
    func stop() {}
}

/// A connected board whose ride never starts. Writes nothing: there is no board.
@MainActor
final class FailingRideControl: TripRideControl {
    let connected = true
    let recording: (id: UUID, trip: UUID?)? = nil
    let awaitingMileage = false
    let link: UUID? = UUID()
    func requestBoundary(_ purpose: MileageBoundary) {}
    func tagActiveRide(trip: UUID) {}
    func saveTrip(_ record: TripRecord) {}
}

/// Reroutes for UI tests: straight from where the rider is to the leg's end, after a short wait, as if from Apple Maps.
struct SampleReroutes: FollowRouteSource {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute] {
        try await Task.sleep(for: .milliseconds(500))
        let meters = from.meters(to: to)
        return [FrozenRoute(path: [from, to],
                            steps: [FrozenStep(instructions: "", notice: nil, meters: meters, path: [from, to]),
                                    FrozenStep(instructions: "Arrive at Grand St", notice: nil, meters: 0, path: [to])],
                            mode: walking ? .walking : .cycling, meters: meters, notices: [])]
    }
}

@MainActor
enum TripSample {
    private static let suite = "coast.trip-sample"
    /// How far `-trip-overdue` moves the trip's clock.
    private static var shift: TimeInterval = 0
    private static func clock() -> Date { .now + shift }

    /// Bedford Av up North 7th St, left onto Kent Ave, left onto Grand St. Coordinates traced by hand.
    static let route: FrozenRoute = {
        let bedford = Spot(lat: 40.71935, lon: -73.95716), kent = Spot(lat: 40.72203, lon: -73.96197)
        let grand = Spot(lat: 40.71662, lon: -73.96610), driggs = Spot(lat: 40.71359, lon: -73.95931)
        func meters(_ a: Spot, _ b: Spot) -> Double { a.meters(to: b) }
        return FrozenRoute(
            path: [bedford, kent, grand, driggs],
            steps: [
                FrozenStep(instructions: "", notice: nil, meters: meters(bedford, kent), path: [bedford, kent]),
                FrozenStep(instructions: "Turn left onto Kent Ave", notice: nil, meters: meters(kent, grand), path: [kent, grand]),
                FrozenStep(instructions: "Turn left onto Grand St", notice: nil, meters: meters(grand, driggs), path: [grand, driggs]),
                FrozenStep(instructions: "Arrive at Grand St", notice: nil, meters: 0, path: [driggs]),
            ],
            mode: .cycling, meters: Spot.length([bedford, kent, grand, driggs]), notices: [])
    }()

    static var option: TripOption {
        let move = TransitMove(from: route.path[0], to: route.path[3], toward: "", miles: route.miles, minutes: 6, route: route)
        return TripOption(id: "sample", kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
    }

    /// Fake location, silent speech, fresh settings and no resume file for any `-trip-` fixture, else nil.
    static func session(_ arguments: [String], watch: any NavSending) -> TripSession? {
        guard arguments.contains(where: { $0.hasPrefix("-trip-") }) else { return nil }
        // Fresh choices each launch: voice on, Coast preferred.
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let location = SampleLocation(arguments: arguments)
        let trips = TripSession(location: location, voice: TurnVoice(output: SilentSpeech(), defaults: defaults), activity: TripActivity(),
                                watch: watch, store: TripStore(url: nil), routes: SampleReroutes(), defaults: defaults,
                                clock: { TripSample.clock() })
        location.route = { [weak trips] in trips?.followed }
        return trips
    }

    /// A followed skate trip to Grand St, as if Start was tapped in Plan. `-trip-ride-fails` uses a connected board
    /// whose start doesn't take, so Start skating shows.
    static func start(_ trips: TripSession, control: any TripRideControl) {
        let control = ProcessInfo.processInfo.arguments.contains("-trip-ride-fails") ? FailingRideControl() : control
        let guide = TripGuide(option: option, alternatives: [], destination: "Grand St", live: LiveTransit(),
                              control: control, source: NoLiveTimes(), clock: { TripSample.clock() })
        trips.start(guide, routes: [0: route], navigator: .coast)
        guard ProcessInfo.processInfo.arguments.contains("-trip-overdue") else { return }
        // A second later, with the trip on screen, as a trip that runs out does.
        Task {
            try? await Task.sleep(for: .seconds(1))
            shift = 2 * 3600
            trips.wakeUp()
        }
    }
}
#endif
