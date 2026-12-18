import Foundation
import UserNotifications

/// One alert per recording. This uses charge observations already received for the ride.
struct RideReserveAlert {
    private var attempted = false

    mutating func observe(charge: Int?, reserve: Int) -> Int? {
        guard !attempted, let charge, (0...100).contains(charge), charge <= reserve else { return nil }
        attempted = true
        return charge
    }

    static func allow() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    static func notify(_ percent: Int) async throws {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let visible = [settings.alertSetting, settings.lockScreenSetting, settings.notificationCenterSetting]
            .contains(.enabled)
        let notification = try request(percent, authorization: settings.authorizationStatus,
                                       visible: visible, sound: settings.soundSetting)
        try await center.add(notification)
    }

    private enum DeliveryError: Error { case alertsDisabled }

    static func request(_ percent: Int, authorization: UNAuthorizationStatus, visible: Bool,
                        sound: UNNotificationSetting) throws -> UNNotificationRequest {
        // A successful add alone doesn't tell us whether iOS can show the percentage.
        // Throw so BoardSession can show the missed reserve on return to the app.
        guard authorization == .authorized, visible else { throw DeliveryError.alertsDisabled }
        let content = UNMutableNotificationContent()
        content.title = "Board at reserve"
        content.body = "Coast recorded \(percent)% remaining during your ride."
        if sound == .enabled { content.sound = .default }
        return UNNotificationRequest(identifier: "coast.ride.reserve", content: content, trigger: nil)
    }
}

/// Explicit export schema prevents local board identifiers or future private fields leaking into shared data.
struct RideExport: Encodable {
    let startUTC: String
    let durationSeconds: Double
    let miles: Double
    let gpsMiles: Double?
    let gpsReliable: Bool
    let peakMPH: Double
    let batteryStart: Int
    let batteryEnd: Int
    let wheelMM: Int
    let pulleyTeeth: Int
    let calibration: Double
    let modeSlot: Int?
    /// Every mode the ride used, in order, with its miles and battery. Nil for a ride in one mode.
    let segments: [Segment]?
    /// The forecast temperature at the start, when Coast knew it.
    let celsius: Double?
    let interrupted: Bool

    struct Segment: Encodable, Equatable {
        let modeSlot: Int
        let miles: Double
        let batteryStart: Int
        let batteryEnd: Int
    }

    init(_ ride: Ride) {
        startUTC = ride.start.ISO8601Format()
        durationSeconds = ride.duration
        miles = ride.miles
        gpsMiles = ride.gpsMiles
        gpsReliable = ride.gpsReliable
        peakMPH = ride.peak
        batteryStart = ride.initial
        batteryEnd = ride.remaining
        wheelMM = ride.setup.diameter
        pulleyTeeth = ride.setup.teeth
        calibration = ride.setup.calibration
        modeSlot = ride.mode.map { $0 + 1 }
        segments = ride.segments.map { parts in
            parts.indices.map { index in
                let next = parts.indices.contains(index + 1) ? parts[index + 1] : nil
                let ticks = max(0, Int64(next?.ticks ?? ride.ticks) - Int64(parts[index].ticks))
                return Segment(modeSlot: parts[index].mode + 1, miles: ride.setup.miles(ticks: Double(ticks)),
                               batteryStart: parts[index].battery, batteryEnd: next?.battery ?? ride.remaining)
            }
        }
        celsius = ride.celsius
        interrupted = ride.interrupted
    }

    /// Mode slots in the order the ride used them, such as "3;5" for Expert then Hyper. For the CSV.
    static func modes(_ ride: Ride) -> String {
        (ride.segments?.map(\.mode) ?? ride.mode.map { [$0] } ?? []).map { String($0 + 1) }.joined(separator: ";")
    }

    static func json(_ rides: [Ride]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(rides.map(Self.init)), as: UTF8.self)
    }
}

/// A modal alert with a specific title. Kept for lost data and unconfirmed board changes;
/// routine messages are notices.
struct SessionAlert: Equatable, Sendable {
    let title: String
    var text: String?
}

/// The ride that just ended, shown once on Board.
struct FinishedRide: Equatable, Sendable {
    let id: UUID
    /// Why the ride is partial. A partial ride without a reason uses the generic line.
    var note: String?
}
