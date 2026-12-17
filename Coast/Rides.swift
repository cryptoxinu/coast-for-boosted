import Foundation

/// Wheels and driven pulley the rider fitted in place of the model's stock parts.
struct Parts: Codable, Hashable, Sendable {
    var mm: Int
    var teeth: Int
}

/// What turns odometer ticks and board speed into distance: the model's stock parts or the rider's own,
/// and a fine adjustment from GPS or a measured course.
struct Setup: Equatable {
    var model = BoardModel.miniX
    /// Nil for the model's stock wheels and pulley.
    var parts: Parts?
    var calibration = 1.0

    var stock: Bool { parts == nil }
    var diameter: Int { parts?.mm ?? model.wheelMM }
    var teeth: Int { parts?.teeth ?? model.pulleyTeeth }
    var detail: String { "\(diameter) mm · \(teeth)T" }
    /// For rides and labels without the rider's name for the parts.
    var title: String { stock ? "Stock · " + detail : detail }
    var valid: Bool {
        (40...100).contains(teeth) && (60...130).contains(diameter) && (0.6...1.5).contains(calibration)
    }
    /// Distance and speed against the model's stock parts: exactly 1 on stock.
    var factor: Double {
        Double(diameter) / Double(model.wheelMM) * Double(model.pulleyTeeth) / Double(teeth) * calibration
    }
    func miles(ticks: Double) -> Double { ticks * model.milesPerTick * factor }
    func ticks(miles: Double) -> Double { miles / model.milesPerTick / factor }

    /// Saved adjustments and first estimates belong to this key. Stock depends on the model.
    /// Custom parts cover the same ground whatever model is shown, so they share one key.
    var key: String { parts.map { "\($0.mm)mm-\($0.teeth)T" } ?? "stock-\(model.rawValue)" }
    func sameParts(as other: Setup) -> Bool { key == other.key }

    func calibrated(referenceMiles: Double, measuredMiles: Double) -> Setup? {
        guard measuredMiles >= 1, referenceMiles > 0 else { return nil }
        let correction = calibration * referenceMiles / measuredMiles
        guard (0.6...1.5).contains(correction) else { return nil }
        var result = self
        result.calibration = correction
        return result
    }
}

struct Ride: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Date
    var end: Date
    var setup: Setup
    var source: String
    var mode: Int?
    var startTicks: UInt32
    var ticks: UInt32
    var initial: Int
    var remaining: Int
    var peak = 0.0
    var interrupted = false
    var gpsMiles: Double?
    var gpsReliable = false
    var clean = true
    /// Reported battery pack: 1 = SR, 2 = XR. Nil when the pack didn't report.
    var pack: Int?
    /// GPS ÷ board speed on steady stretches, when GPS was on.
    var gpsCheck: GPSCheck?
    /// The planned trip this ride was a skate leg of. Nil for ordinary rides and for rides saved before trips existed.
    var tripID: UUID?
    /// That the ride has Apple Watch heart rate: a reading count, no bpm. The readings live in a
    /// file beside the route (`RouteStore.heartRateURL`), excluded from backup. Optional so older
    /// rides decode.
    var heartSummary: HeartRateSummary?
    /// Readings saved inside the ride by an early test version. Decoded only so
    /// `BoardSession.migrateHeartRate()` can move them to their file; always nil afterwards.
    var heartRate: HeartRateTrace?
    var miles: Double { setup.miles(ticks: max(0, Double(ticks) - Double(startTicks))) }
    var duration: Double { max(0, end.timeIntervalSince(start)) }
    var spent: Int { initial - remaining }
    var eligible: Bool {
        !interrupted && clean && mode != nil && spent >= 10 && miles >= 0.5 &&
        duration > 0 && miles / duration * 3600 <= 45 && (1...25).contains(fullRange)
    }
    var fullRange: Double { miles * 100 / Double(max(1, spent)) }
    var milesPerTenPercent: Double { fullRange / 10 }

    init?(board: Snapshot, source: String, setup: Setup, at time: Date) {
        guard let battery = board.byte(.battery), let counter = board.ticks,
              board.model != nil, board.byte(.charging) == 0 else { return nil }
        start = time
        end = time
        self.source = source
        self.setup = setup
        initial = battery
        remaining = battery
        startTicks = counter
        ticks = counter
        mode = board.selection
        pack = board.packCode
    }

    var canCalibrate: Bool { miles >= 1 && !interrupted && clean }

    mutating func finish(_ board: Snapshot, at time: Date, interrupted: Bool) {
        let accepted = observe(board, at: time)
        self.interrupted = interrupted || !accepted || board.byte(.charging) != 0
    }

    @discardableResult
    mutating func observe(_ board: Snapshot, at time: Date) -> Bool {
        guard let counter = board.ticks, let charge = board.byte(.battery) else {
            clean = false
            return false
        }
        // Reject resets and impossible jumps, including an ESC swap.
        let elapsed = max(0, time.timeIntervalSince(start))
        let distance = setup.miles(ticks: Double(counter) - Double(startTicks))
        guard counter >= ticks, distance <= 0.03 + elapsed * 50 / 3600 else {
            clean = false
            return false
        }
        if board.selection != mode || board.byte(.charging) != 0 || charge > remaining + 2 {
            clean = false
        }
        ticks = counter
        remaining = charge
        end = time
        if let speed = board.stockMPH, board.fresh(.speed, at: time) {
            let mph = abs(speed) * setup.factor
            if mph < 50 { peak = max(peak, mph) }
        }
        return true
    }
}

extension Ride {
    /// The last 12 rides that count toward range in one mode, on one pack and setup, oldest first.
    static func rangeTrend(_ history: [Ride], source: String, setup: Setup, mode: Int) -> [Ride] {
        history.filter { $0.eligible && $0.source == source && $0.setup == setup && $0.mode == mode }
            .sorted { $0.start > $1.start }.prefix(12).reversed()
    }
}

struct DashboardOptions: Codable, Equatable {
    enum Distance: String, Codable, CaseIterable {
        case odometer, trip, recorded

        var label: String {
            switch self {
            case .odometer: "Odometer"
            case .trip: "Trip meter"
            case .recorded: "Saved rides"
            }
        }
    }

    var title = ""
    var underneath = false
    var distance = Distance.odometer
    var rangeFirst = false
    var showModes = true
    var showLights = true

    /// The rider's name for the board, else the model's.
    func displayTitle(model: BoardModel?) -> String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? model?.name ?? "Boosted board" : String(name.prefix(32))
    }
}

struct Preferences: Codable {
    var watchDashboard: WatchDashboard?
    var dashboard: DashboardOptions?
    var appearance: DashboardOptions {
        get { dashboard ?? DashboardOptions() }
        set { dashboard = newValue }
    }
    var mileage: [String: Mileage]?
    var controllerRecords: [String: ControllerRecord] = [:]
    var remoteCheck: RemoteCheck?
    /// The model the controller last reported. Nil before any board connects.
    var board: BoardModel?
    /// The rider's pick when the controller reports another model. Nil is Automatic. It changes the stock
    /// parts and range Coast assumes, never what Coast sends to the board.
    var boardOverride: BoardModel?
    /// The rider's own wheels and pulley. Nil is stock for the shown model.
    var parts: Parts?
    /// The rider's name for their parts, such as "My 90s".
    var partsName: String?
    /// Fine adjustments and first estimates, by `Setup.key`.
    var tuning: [String: Double] = [:]
    var baselines: [String: Double] = [:]
    /// Saved by earlier versions, when setups named a wheel preset. Read once by `migrateSetup()`, then nil.
    var wheel: String?
    var customMM: Int?
    var pulleys: LegacyPulleys?

    var shownModel: BoardModel? { boardOverride ?? board }
    var boardName: String { appearance.displayTitle(model: shownModel) }
    /// Before any board is detected, stock means a Mini X. Setting it keeps the shown model.
    var setup: Setup {
        get {
            var result = Setup(model: shownModel ?? .miniX, parts: parts)
            result.calibration = tuning[result.key] ?? 1
            return result
        }
        set {
            parts = newValue.parts
            tuning[newValue.key] = newValue.calibration
        }
    }
    /// The parts with the rider's name, if any.
    var setupTitle: String {
        guard parts != nil, let name = partsName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return setup.title
        }
        return name + " · " + setup.detail
    }
    var reserveAlerts: Bool?
    var reserve = 15
    var metric = false
    var useGPS = false
    /// Nil means on: routes are saved on this iPhone unless the rider turns it off.
    var saveRoutes: Bool?
    var calibrationHistory: [CalibrationChange]?
    /// GPS suggestions only use rides after this date.
    var calibrationDismissed: Date?
    var keepRoutes: Bool {
        get { saveRoutes ?? true }
        set { saveRoutes = newValue }
    }
    var rides: [Ride] = []
    /// Trips started from Plan, newest first. Optional so older saved settings still decode.
    var trips: [TripRecord]?
    /// Passive range calibration. Nil in Preferences saved before it existed.
    var calibration: PassiveCalibration?
    var balanceNotes: [BalanceNote] = []
    /// The rider's starting range for these parts, else Boosted's rated range for the shown model.
    var baseline: Double {
        get { baselines[setup.key] ?? (shownModel ?? .miniX).ratedMiles(pack: nil) ?? BoardModel.standardMiles }
        set { baselines[setup.key] = newValue }
    }
    var unit: String { metric ? "km" : "mi" }
    var speedUnit: String { metric ? "km/h" : "mph" }
    var conversion: Double { metric ? 1.609344 : 1 }
    func number(_ miles: Double?, digits: Int = 1) -> String {
        guard let miles else { return "—" }
        return (miles * conversion).formatted(.number.precision(.fractionLength(digits)))
    }
}

/// A trip from Plan: skate legs are rides carrying `tripID`, and this keeps what rides don't, the
/// destination and the door-to-door time.
struct TripRecord: Identifiable, Codable, Equatable {
    static let kept = 50
    let id: UUID
    let destination: String
    let start: Date
    var end: Date?
}

struct BalanceNote: Identifiable, Codable {
    var id = UUID()
    let date: Date
    let millivolts: Int
    let source: String
}

extension Preferences {
    var valid: Bool {
        setup.valid && (0...50).contains(reserve) && tuning.values.allSatisfy { (0.6...1.5).contains($0) } && baselines.values.allSatisfy { (1...25).contains($0) } && rides.allSatisfy {
            $0.startTicks <= $0.ticks && $0.setup.valid && (0...100).contains($0.initial)
                && (0...100).contains($0.remaining) && $0.setup.factor.isFinite
        }
    }
}
