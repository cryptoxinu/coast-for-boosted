import Foundation

/// The only requests a watch can send. Recording a ride reads the odometer on iPhone;
/// it never writes a board setting, changes the ride mode or touches the lights.
enum WatchCommandKind: String, Codable, Sendable {
    case startRide, endRide
}

struct WatchCommand: Codable, Equatable, Sendable {
    /// A queued or delayed request must not start a ride long after the tap.
    static let maxAge: TimeInterval = 30
    /// Longer than the iPhone's longest wait to connect for a ride (45 s).
    static let startWindow: TimeInterval = 60
    static let prefix = Data("coast.command:".utf8)

    let kind: WatchCommandKind
    let issuedAt: Date
    /// The iPhone ride an End was meant for, as the Watch last saw it. Nil from older Watches,
    /// and for a withdrawn start. A queued End must not finish a newer ride.
    var ride: Date?

    init(kind: WatchCommandKind, issuedAt: Date, ride: Date? = nil) {
        self.kind = kind
        self.issuedAt = issuedAt
        self.ride = ride
    }

    func encoded() throws -> Data {
        Self.prefix + (try JSONEncoder().encode(self))
    }

    /// Returns nil for anything that is not a current, well-formed command.
    /// What the Watch shows for a request it couldn't send yet: waiting while it will still be retried, and not
    /// reachable only once it's too old to send (Release20-Rides L6).
    func unsent(at now: Date) -> WatchCommandReply {
        now.timeIntervalSince(issuedAt) < Self.maxAge ? .waiting : .refused("iPhone not reachable")
    }

    static func decode(_ data: Data, now: Date) -> WatchCommand? {
        guard data.count <= 256, data.starts(with: prefix),
              let command = try? JSONDecoder().decode(Self.self, from: data.dropFirst(prefix.count)),
              abs(now.timeIntervalSince(command.issuedAt)) <= maxAge else { return nil }
        return command
    }
}

struct WatchCommandReply: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case starting, recording, finishing, saved, idle, refused
        /// Only on the Watch: a request queued until iPhone is reachable.
        case waiting
    }

    let outcome: Outcome
    let message: String

    static let starting = Self(outcome: .starting, message: "Starting on iPhone")
    static let waiting = Self(outcome: .waiting, message: "Waiting for iPhone…")
    static let connecting = Self(outcome: .starting, message: "Connecting on iPhone")
    static let recording = Self(outcome: .recording, message: "Riding on iPhone")
    static let finishing = Self(outcome: .finishing, message: "Saving on iPhone")
    static let saved = Self(outcome: .saved, message: "Ride saved on iPhone")
    static let idle = Self(outcome: .idle, message: "No ride on iPhone")
    static let cancelled = Self(outcome: .idle, message: "No ride started")
    static let otherRide = Self(outcome: .idle, message: "That ride already ended")
    static func refused(_ message: String) -> Self { Self(outcome: .refused, message: message) }

    static func decode(_ data: Data) -> WatchCommandReply? {
        guard data.count <= 1024 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// What the phone knows when a watch request arrives.
struct WatchRideContext: Equatable, Sendable {
    var demo = false
    var live = false
    var recording = false
    var busy = false
    /// Start of the ride the phone is recording, if any.
    var rideStart: Date?
}

enum WatchCommandDecision: Equatable, Sendable {
    case requestStart, requestFinish
    case reply(WatchCommandReply)
}

enum WatchCommandPolicy {
    /// A watch request can only start or finish a ride. It never writes a setting. A start without a live link never
    /// reaches here: `handleWatch` sends it through the ride connection first (Release20-Rides L1).
    /// `ride` is the phone ride an End was meant for, when the Watch knew it.
    static func decide(_ kind: WatchCommandKind, context: WatchRideContext, ride: Date? = nil) -> WatchCommandDecision {
        if context.demo { return .reply(.refused("Demo mode on iPhone")) }
        switch kind {
        case .startRide:
            if context.recording { return .reply(.recording) }
            guard !context.busy else { return .reply(.refused("iPhone is busy. Try again.")) }
            if context.live { return .requestStart }
            return .reply(.refused("Connect board on iPhone"))
        case .endRide:
            guard context.recording else { return .reply(.idle) }
            // A queued End from an earlier ride must not finish this one.
            if let ride, ride != context.rideStart { return .reply(.otherRide) }
            guard !context.busy else { return .reply(.finishing) }
            return .requestFinish
        }
    }
}

/// Keeps the watch workout and the iPhone ride together. Pure state so both sides can test it.
struct WatchRideLink: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none, startWorkout, endWorkout
    }

    /// The phone ride this workout belongs to, once a packet has confirmed it.
    private(set) var linkedRide: Date?
    /// When the packet that confirmed the link was sent. A later packet without a ride ends it.
    private var linkedAt: Date?
    /// A phone ride the watch already joined or the rider ended. It is never auto-joined again.
    private(set) var handledRide: Date?

    /// Phone rides older than this are not auto-joined when the watch app opens later.
    static let joinWindow: TimeInterval = 600

    mutating func observe(_ packet: WatchPacket, at now: Date, workoutRunning: Bool,
                          foreground: Bool) -> Action {
        let ride = packet.rideStart
        // A ride-ended packet sent after the link ends the workout even if it arrives late, so a
        // delayed context can't leave a workout running. Starting always needs a recent packet.
        if workoutRunning, ride == nil, linkedRide != nil, let linkedAt, packet.sentAt > linkedAt {
            linkedRide = nil
            self.linkedAt = nil
            return .endWorkout
        }
        // Cached context from minutes ago must never start anything.
        guard packet.isRecent(at: now) else { return .none }
        if workoutRunning {
            if let ride {
                linkedRide = ride
                linkedAt = packet.sentAt
                handledRide = ride
            }
            return .none
        }
        linkedRide = nil
        linkedAt = nil
        // A ride whose trip said no workout is never joined.
        guard let ride, ride != handledRide, packet.dashboard.startsWithPhoneRide, packet.rideWorkout != false, foreground,
              (0..<Self.joinWindow).contains(now.timeIntervalSince(ride)) else { return .none }
        handledRide = ride
        return .startWorkout
    }

    /// A workout joined to a phone ride takes a moment to start. If the newest packet says that
    /// ride has ended, or another one is recording, the workout must end too.
    static func stillWanted(ride: Date, latest: WatchPacket?, at now: Date) -> Bool {
        guard let latest, latest.isRecent(at: now) else { return true }
        return latest.rideStart == ride
    }

    /// The rider ended the workout on the watch. Keep the current phone ride from rejoining.
    mutating func workoutEnded(phoneRide: Date?) {
        linkedRide = nil
        linkedAt = nil
        if let phoneRide { handledRide = phoneRide }
    }
}

/// Decides when the phone should launch the watch workout for a ride started on iPhone.
struct WatchAutoStart: Equatable, Sendable {
    private var lastRide: Date?
    private var watchRequestAt: Date?

    /// A ride beginning this soon after a watch request came from the watch.
    static let requestWindow: TimeInterval = 15

    mutating func watchRequestedStart(at time: Date) {
        watchRequestAt = time
    }

    /// Whether this packet's ride opens the Watch workout from the phone. Never for a ride whose trip said no workout.
    mutating func launches(for packet: WatchPacket, at now: Date) -> Bool {
        observe(rideStart: packet.rideStart, enabled: packet.dashboard.startsWithPhoneRide && packet.rideWorkout != false, at: now)
    }

    mutating func observe(rideStart: Date?, enabled: Bool, at now: Date) -> Bool {
        defer { lastRide = rideStart }
        guard let rideStart, rideStart != lastRide, enabled else { return false }
        if let watchRequestAt, (0..<Self.requestWindow).contains(now.timeIntervalSince(watchRequestAt)) {
            self.watchRequestAt = nil
            return false
        }
        return true
    }
}

/// The watch keeps its last packets so a relaunch shows last known values with their age.
struct WatchPacketStore {
    static let latestKey = "coast.watch.latest"
    static let readingsKey = "coast.watch.readings"
    /// Write live packets at most this often. State changes are written at once.
    static let interval: TimeInterval = 15

    let defaults: UserDefaults
    private var savedAt: Date?
    private var saved: WatchPacket?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> (latest: WatchPacket?, readings: WatchPacket?) {
        func decode(_ key: String) -> WatchPacket? {
            guard let data = defaults.data(forKey: key), data.count <= 32_768 else { return nil }
            return try? JSONDecoder().decode(WatchPacket.self, from: data)
        }
        let latest = decode(Self.latestKey)
        let readings = decode(Self.readingsKey)
        return (latest, readings?.connected == true ? readings : nil)
    }

    func needsSave(_ packet: WatchPacket, at now: Date) -> Bool {
        guard let saved, let savedAt else { return true }
        return saved.connected != packet.connected || saved.recording != packet.recording ||
            saved.rideStart != packet.rideStart || saved.dashboard != packet.dashboard ||
            saved.setup != packet.setup || now.timeIntervalSince(savedAt) >= Self.interval
    }

    /// After Forget board nothing of the old board stays on the Watch.
    func clearReadings() {
        defaults.removeObject(forKey: Self.readingsKey)
    }

    /// Context snapshots arrive rarely, so they are written at once.
    func saveReadings(_ readings: WatchPacket) {
        guard readings.connected, let data = try? JSONEncoder().encode(readings) else { return }
        defaults.set(data, forKey: Self.readingsKey)
    }

    mutating func save(_ packet: WatchPacket, readings: WatchPacket?, at now: Date) {
        guard needsSave(packet, at: now) else { return }
        let encoder = JSONEncoder()
        guard let latest = try? encoder.encode(packet) else { return }
        defaults.set(latest, forKey: Self.latestKey)
        if let readings, let data = try? encoder.encode(readings) {
            defaults.set(data, forKey: Self.readingsKey)
        }
        saved = packet
        savedAt = now
    }
}
