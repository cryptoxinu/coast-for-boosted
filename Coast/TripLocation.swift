import CoreLocation
import Observation

/// What the trip needs from Core Location. `TripLocation` is the real one; tests use a fake.
@MainActor
protocol TripLocating: AnyObject {
    var state: TripLocation.State { get }
    var onFixes: (([TripFix]) -> Void)? { get set }
    /// Starts, or changes how precise the running stream is. Starting needs the foreground.
    func start(_ precision: TripLocation.Precision)
    func stop()
}

/// The trip's one location stream, separate from a recording ride's `RideGPS`. It runs from Start to
/// End or arrival only: precise while Coast follows a street leg, coarse for leg changes on a train or
/// while another app navigates. Background delivery keeps turns coming with the phone locked.
@MainActor @Observable
final class TripLocation: NSObject, TripLocating, @preconcurrency CLLocationManagerDelegate {
    enum State: Equatable, Sendable { case off, finding, on, denied, approximate }
    enum Precision: Equatable, Sendable { case street, coarse }

    private(set) var state = State.off
    @ObservationIgnored var onFixes: (([TripFix]) -> Void)?
    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored private var precision = Precision.street
    @ObservationIgnored private let makeManager: () -> CLLocationManager
    /// A recording ride that can't start its own updates from the background.
    @ObservationIgnored private var lent: (([CLLocation]) -> Void)?
    /// Told when background updates start or stop, which keeps Coast running or lets iOS suspend it.
    @ObservationIgnored var onRunning: ((Bool) -> Void)?
    @ObservationIgnored private var running = false

    private func report() {
        let now = manager?.allowsBackgroundLocationUpdates == true && (state == .finding || state == .on)
        guard now != running else { return }
        running = now
        onRunning?(now)
    }

    init(makeManager: @escaping () -> CLLocationManager = { CLLocationManager() }) {
        self.makeManager = makeManager
    }

    func start(_ precision: Precision) {
        self.precision = precision
        if let manager {
            configure(manager)
            // Allowed again in Settings while Coast was away: updates restart from the foreground.
            if state == .denied || state == .approximate { locationManagerDidChangeAuthorization(manager) }
            return
        }
        let manager = makeManager()
        self.manager = manager
        state = .finding
        configure(manager)
        // As the ride's GPS: street and path movement, not snapped to roads. Never paused: a pause would end
        // When In Use updates until Coast is opened again.
        manager.activityType = .fitness
        manager.pausesLocationUpdatesAutomatically = false
        // The delegate is told the authorization once it is set, which asks or starts updates.
        manager.delegate = self
    }

    /// Apple counts an app running background updates with the location indicator as in use, but a ride started
    /// with the phone locked still can't start its own updates. It records with these fixes until Coast is opened
    /// (Lifecycle M2). Read-only, like the ride's GPS: never used for board controls.
    func lend(to gps: RideGPS) { lent = { [weak gps] in gps?.borrow($0) } }

    func stop() {
        guard let manager else { return }
        manager.delegate = nil
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        self.manager = nil
        state = .off
        report()
    }

    /// Apple keeps BestForNavigation for a plugged-in phone. Best is the most a pocket can afford.
    private func configure(_ manager: CLLocationManager) {
        switch precision {
        case .street:
            manager.desiredAccuracy = kCLLocationAccuracyBest
            manager.distanceFilter = kCLDistanceFilterNone
        case .coarse:
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager.distanceFilter = 25
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            if manager.accuracyAuthorization == .fullAccuracy || precision == .coarse {
                if state != .on { state = .finding }
                // Needs the location background mode, which Coast declares. Set before starting.
                manager.allowsBackgroundLocationUpdates = true
                manager.startUpdatingLocation()
            } else {
                manager.stopUpdatingLocation()
                state = .approximate
            }
        default:
            manager.stopUpdatingLocation()
            state = .denied
        }
        report()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager else { return }
        if precision == .street, manager.accuracyAuthorization != .fullAccuracy {
            manager.stopUpdatingLocation()
            state = .approximate
            report()
            return
        }
        let valid = locations.filter { $0.horizontalAccuracy >= 0 && CLLocationCoordinate2DIsValid($0.coordinate) }
        guard !valid.isEmpty else { return }
        state = .on
        onFixes?(valid.map(TripFix.init))
        lent?(valid)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        guard manager === self.manager else { return }
        // Core Location keeps trying after `locationUnknown`. The follower notices the silence itself.
        if (error as? CLError)?.code == .denied {
            manager.stopUpdatingLocation()
            state = .denied
            report()
        }
    }
}
