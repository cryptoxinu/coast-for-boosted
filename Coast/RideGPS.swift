import CoreLocation
import Observation

/// The only live location-derived values used by the displays. Never used for board controls.
struct GPSSpeed: Equatable, Sendable {
    let mph: Double
    let accuracyMPH: Double
    let timestamp: Date

    var expiresAt: Date { timestamp.addingTimeInterval(3) }
}

/// Only the distance anchor holds a coordinate, in memory for this recording.
struct GPSRideTrack {
    static let maximumFixAge = 12.0
    static let maximumHorizontalAccuracy = 10.0
    let start: Date
    private var anchor: CLLocation?
    private var firstFix: Date?
    private var lastFix: Date?
    private var processedThrough: Date?
    private(set) var sample: GPSSpeed?
    private(set) var miles = 0.0
    private(set) var reliable = true
    var hasFix: Bool { firstFix != nil }

    init(start: Date) { self.start = start }

    func liveSpeed(at time: Date) -> GPSSpeed? {
        guard let sample, time >= sample.timestamp, time < sample.expiresAt else { return nil }
        return sample
    }

    func coversRide(ending end: Date) -> Bool {
        guard reliable, let firstFix, let lastFix else { return false }
        return RideGPS.covers(start: start, first: firstFix, last: lastFix, end: end)
    }

    mutating func waitForFix(at now: Date) {
        sample = nil
        processedThrough = now
    }

    mutating func interrupt(at now: Date) {
        waitForFix(at: now)
        anchor = nil
        reliable = false
    }

    mutating func ingest(_ point: CLLocation, at now: Date) {
        let time = point.timestamp
        guard time >= start, time <= now, time > (processedThrough ?? .distantPast) else { return }
        processedThrough = time
        sample = nil
        let age = now.timeIntervalSince(time)
        guard age <= Self.maximumFixAge, (0...Self.maximumHorizontalAccuracy).contains(point.horizontalAccuracy),
              CLLocationCoordinate2DIsValid(point.coordinate) else { return }

        // Coast thresholds for an independent comparison. A valid stop is exactly zero.
        let validSpeed = (0...23).contains(point.speed) && (0...1.5).contains(point.speedAccuracy)
        if validSpeed && age < 3 {
            let mphPerMeterPerSecond = 3600 / 1609.344
            sample = GPSSpeed(mph: point.speed * mphPerMeterPerSecond,
                              accuracyMPH: point.speedAccuracy * mphPerMeterPerSecond, timestamp: time)
        }

        // A stationary rider can keep receiving fixes without crossing the distance threshold.
        let gap = lastFix.map { time.timeIntervalSince($0) > 20 } ?? false
        lastFix = time
        if firstFix == nil { firstFix = time }
        if gap { reliable = false }
        guard !gap, let previous = anchor else { anchor = point; return }
        let meters = point.distance(from: previous)
        if meters / time.timeIntervalSince(previous.timestamp) > 23 {
            reliable = false
            sample = nil
            anchor = point
            return
        }
        guard meters >= 5 else { return }
        anchor = point
        guard validSpeed else { reliable = false; return }
        if point.speed >= 1 { miles += meters / 1609.344 }
    }
}

@MainActor @Observable
final class RideGPS: NSObject, @preconcurrency CLLocationManagerDelegate {
    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored var onUpdate: (() -> Void)?
    /// Whether Coast is in the foreground, where Core Location allows starting updates.
    @ObservationIgnored var isForeground: () -> Bool = { true }
    /// Raw fixes since the last `takeFixes()`, for the on-device route. Bounded and cleared on stop.
    @ObservationIgnored private var fixes: [CLLocation] = []
    private let makeManager: () -> CLLocationManager

    init(makeManager: @escaping () -> CLLocationManager = { CLLocationManager() }) {
        self.makeManager = makeManager
        super.init()
    }

    private var track: GPSRideTrack?
    private(set) var status = "Off"
    static let openPhone = "Open Coast on iPhone for GPS"
    /// Apple: "Attempts to start location updates while your app runs in the background will fail."
    /// True while a ride waits for Coast to come to the foreground before updates can start.
    private(set) var waitingForForeground = false
    var tracking: Bool { track != nil }
    /// Updates run with background delivery and never pause, so iOS keeps Coast running.
    var keepsAppRunning: Bool { manager?.allowsBackgroundLocationUpdates == true }
    var hasFix: Bool { track?.hasFix == true }
    var miles: Double { track?.miles ?? 0 }
    var reliable: Bool { track?.reliable == true }
    var sample: GPSSpeed? { track?.sample }

    func liveSpeed(at time: Date) -> GPSSpeed? { track?.liveSpeed(at: time) }

    func takeFixes() -> [CLLocation] {
        defer { fixes.removeAll(keepingCapacity: true) }
        return fixes
    }
    func coversRide(ending end: Date) -> Bool { track?.coversRide(ending: end) == true }

    nonisolated static func covers(start: Date, first: Date, last: Date, end: Date) -> Bool {
        first < last && (0...12).contains(first.timeIntervalSince(start))
            && (0...12).contains(end.timeIntervalSince(last))
    }

    /// `foreground` false defers the start: no manager, no prompt, until `resume` from the foreground.
    func start(at time: Date, foreground: Bool = true) {
        guard !tracking else { return }
        track = GPSRideTrack(start: time)
        guard foreground else {
            waitingForForeground = true
            status = Self.openPhone
            onUpdate?()
            return
        }
        begin()
    }

    /// Called from the foreground during a ride. Starts a deferred manager, or restarts updates
    /// that stopped in the background after an authorization or accuracy change.
    func resume(rideStart: Date) {
        if !tracking { track = GPSRideTrack(start: rideStart) }
        if manager == nil {
            begin()
        } else if let manager, !manager.allowsBackgroundLocationUpdates {
            waitingForForeground = false
            locationManagerDidChangeAuthorization(manager)
        }
    }

    private func begin() {
        waitingForForeground = false
        let manager = makeManager()
        self.manager = manager
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.activityType = .fitness
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        if manager.authorizationStatus == .notDetermined {
            status = "Allow location"
            manager.requestWhenInUseAuthorization()
        } else { locationManagerDidChangeAuthorization(manager) }
    }

    func stop() {
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager?.allowsBackgroundLocationUpdates = false
        manager = nil
        track = nil
        fixes = []
        waitingForForeground = false
        status = "Off"
    }

    private func pause(_ manager: CLLocationManager, reason: String) {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        track?.interrupt(at: .now)
        status = reason
        onUpdate?()
    }

    nonisolated static func blockedReason(_ status: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization) -> String? {
        switch status {
        case .authorizedAlways, .authorizedWhenInUse:
            accuracy == .fullAccuracy ? nil : "Turn on Precise Location"
        case .restricted: "Location restricted"
        default: "Allow location"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager, tracking else { return }
        if let reason = Self.blockedReason(manager.authorizationStatus, manager.accuracyAuthorization) {
            if manager.authorizationStatus != .notDetermined || manager.allowsBackgroundLocationUpdates {
                pause(manager, reason: reason)
            }
            return
        }
        guard !manager.allowsBackgroundLocationUpdates else { return }
        guard isForeground() else {
            waitingForForeground = true
            status = Self.openPhone
            onUpdate?()
            return
        }
        waitingForForeground = false
        status = "Finding GPS…"
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        onUpdate?()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, tracking, manager.allowsBackgroundLocationUpdates else { return }
        if let reason = Self.blockedReason(manager.authorizationStatus, manager.accuracyAuthorization) {
            pause(manager, reason: reason)
            return
        }
        record(locations)
    }

    /// A followed trip's fixes, while this ride waits for the foreground to start its own (Lifecycle M2). Once its
    /// own updates run they're ignored, so nothing is counted twice.
    func borrow(_ locations: [CLLocation]) {
        guard tracking, waitingForForeground else { return }
        record(locations)
    }

    private func record(_ locations: [CLLocation]) {
        let now = Date.now
        for point in locations { track?.ingest(point, at: now) }
        fixes.append(contentsOf: locations.suffix(100))
        if fixes.count > 100 { fixes.removeFirst(fixes.count - 100) }
        status = liveSpeed(at: now) == nil ? "Finding GPS…" : "Recording"
        onUpdate?()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager, tracking, manager.allowsBackgroundLocationUpdates else { return }
        switch (error as? CLError)?.code {
        case .denied:
            pause(manager, reason: "Allow location")
        case .locationUnknown:
            // Core Location keeps trying. Check the actual time gap on the next fix.
            track?.waitForFix(at: .now)
            status = "Finding GPS…"
            onUpdate?()
        default:
            track?.interrupt(at: .now)
            status = "GPS interrupted"
            onUpdate?()
        }
    }
}
