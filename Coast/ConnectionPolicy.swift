import Foundation

/// Keep this clock independent of request deadlines extended for iOS interruptions.
struct SpeedRead {
    private var sentAt: Date?
    private var awaitingReply = false

    // Measure start to start. Measuring from receipt adds a full timer tick
    // whenever a reply arrives shortly after the previous tick.
    func pollDue(at time: Date, period: TimeInterval) -> Bool {
        guard !awaitingReply else { return false }
        guard let sentAt else { return true }
        return !(0..<period).contains(time.timeIntervalSince(sentAt))
    }

    mutating func begin(at time: Date) {
        sentAt = time
        awaitingReply = true
    }

    mutating func accept(at time: Date) -> Bool {
        guard awaitingReply, let sentAt else { return false }
        awaitingReply = false
        return (0..<3).contains(time.timeIntervalSince(sentAt))
    }
}

struct PollPolicy {
    let recording: Bool
    let background: Bool
    let lowPower: Bool
    let inspecting: Bool
    var controlScreen = false

    func interval(_ field: Field) -> TimeInterval? {
        if background && !recording { return nil }
        // Parked periods stay below each field's freshness limit in Snapshot.expireTelemetry.
        // Low Power Mode stretches the parked ones that don't decide whether the dashboard's
        // Beams switch is ready. Speed stays at 2 s because a stop needs readings under 3 s old.
        let economy = lowPower && !recording && !controlScreen
        switch field {
        case .speed: return !background && (controlScreen || (recording && !lowPower)) ? 1 : 2
        case .odometer: return recording ? 3 : 30
        case .mode: return recording ? 4 : (controlScreen ? 8 : (economy ? 30 : 25))
        case .modeCount: return recording ? 24 : 30
        case .charging: return recording ? 10 : (economy ? 22 : 18)
        case .battery: return recording ? 15 : 30
        // Startup, brightness and blink are read once each time the Beams sheet opens, never polled.
        case .lights: return background || recording ? nil : (economy ? 10 : 8)
        case .power: return inspecting && !background && !lowPower ? 10 : nil
        default: return nil
        }
    }

    /// A silent notification isn't a reading. Check the field before its last value expires.
    func silentInterval(_ field: Field) -> TimeInterval? {
        guard let period = interval(field) else { return nil }
        switch field {
        case .odometer: return recording ? 7 : 30
        case .battery, .modeCount: return 30
        case .charging: return 20
        case .mode: return 25
        default: return period
        }
    }
}

/// Evidence of a nearby advertisement only. The phone never connects to the remote.
struct RemoteSighting {
    let time: Date
    let signal: Int?
    let services: Set<String>

    init?(services: Set<String>, rssi: Int, time: Date = .now) {
        guard !services.contains(BoardAdvertisement.vehicle),
              !services.isDisjoint(with: BoardAdvertisement.remoteServices) else { return nil }
        self.services = services.intersection(BoardAdvertisement.remoteServices)
        self.time = time
        signal = (-127 ... -1).contains(rssi) ? rssi : nil
    }
}

struct RemoteCheck: Codable {
    enum Light: String, Codable, CaseIterable {
        case green = "Green", amber = "Amber", red = "Flashing red"
    }
    let light: Light
    let date: Date
}

/// A suspended timer can resume before Core Bluetooth delivers queued values.
/// Give polling one bounded chance to replace stale samples. A gap always
/// disqualifies this ride from range learning, even after a successful refresh.
struct RideRefresh {
    enum Action { case current, refresh, waiting, interrupted }
    private var deadline: Date?

    mutating func evaluate(ready: Bool, at now: Date) -> Action {
        if let deadline, now >= deadline { return .interrupted }
        if ready {
            deadline = nil
            return .current
        }
        if deadline != nil { return .waiting }
        deadline = now.addingTimeInterval(12)
        return .refresh
    }
}
