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

/// Where a ride entered a mode: the odometer and battery at that moment.
struct ModeSegment: Codable, Equatable {
    let mode: Int
    let ticks: UInt32
    let battery: Int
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
    /// Every mode the ride used, oldest first, starting with `mode` at the start. Nil while it stays in one mode,
    /// and in rides saved before modes were split. A switch to Hyper for a hill no longer throws the ride away.
    var segments: [ModeSegment]?
    /// The forecast temperature when the ride started, from Board's start check or the plan it was started from.
    /// Nil when neither knew it, and in rides saved before it was kept. The range model learns the cold from it.
    var celsius: Double?
    /// Temperatures a forecast can sensibly give. Anything else is ignored.
    static let temperatures = -45.0...50.0
    var miles: Double { setup.miles(ticks: max(0, Double(ticks) - Double(startTicks))) }
    var duration: Double { max(0, end.timeIntervalSince(start)) }
    var spent: Int { initial - remaining }
    var eligible: Bool {
        !interrupted && clean && mode != nil && segments == nil && spent >= 10 && miles >= 0.5 &&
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
        if board.byte(.charging) != 0 || charge > remaining + 2 { clean = false }
        let riding = segments?.last?.mode ?? mode
        if board.selection != riding {
            if let selection = board.selection, let riding {
                segments = (segments ?? [ModeSegment(mode: riding, ticks: startTicks, battery: initial)])
                    + [ModeSegment(mode: selection, ticks: counter, battery: charge)]
            } else { clean = false }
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
    /// The last 12 rides that count toward range in one mode, on one pack and setup, oldest first. Rides on the same
    /// parts at another calibration count, measured at this one.
    static func rangeTrend(_ history: [Ride], source: String, setup: Setup, mode: Int) -> [Ride] {
        history.map { $0.measured(for: setup) }
            .filter { $0.eligible && $0.source == source && $0.setup == setup && $0.mode == mode }
            .sorted { $0.start > $1.start }.prefix(12).reversed()
    }

    /// This ride with its ticks measured at `setup`'s calibration, when it was ridden on the same wheels and pulley.
    /// A calibration corrects how the board's ticks become miles on those parts, so it applies to earlier rides too:
    /// applying a GPS suggestion keeps what range and pace learned, as the trip meter does (R2). Other parts are
    /// left as they were.
    func measured(for setup: Setup) -> Ride {
        guard self.setup.sameParts(as: setup), self.setup.calibration != setup.calibration else { return self }
        var ride = self
        ride.setup.calibration = setup.calibration
        return ride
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
    /// The distance calibration per parts while no board is saved. Before F6 it was the one calibration every board
    /// shared: `scopeTuning(to:)` copies it to each saved board once and leaves it, so an older build still reads it.
    var tuning: [String: Double] = [:]
    /// Each board's distance calibration per parts, under its record key. Nil until a board has one or
    /// `scopeTuning(to:)` has run, so settings saved before F6 are moved once.
    var boardTuning: [String: [String: Double]]?
    /// The board whose calibration `setup` reads and changes: BoardSession's record key, nil when no board is saved.
    /// BoardSession sets it again at every launch, so a stale saved value is never read. Display math only: nothing
    /// here is ever sent to a board.
    var tuningBoard: String?
    var baselines: [String: Double] = [:]
    /// Saved by earlier versions, when setups named a wheel preset. Read once by `migrateSetup()`, then nil.
    var wheel: String?
    var customMM: Int?
    var pulleys: LegacyPulleys?
    /// The ride mode each hand-set starting range describes. Nil in settings saved before it was kept.
    var baselineModes: [String: Int]?

    var shownModel: BoardModel? { boardOverride ?? board }
    var boardName: String { appearance.displayTitle(model: shownModel) }
    /// Before any board is detected, stock means a Mini X. Setting it keeps the shown model.
    var setup: Setup {
        get {
            var result = Setup(model: shownModel ?? .miniX, parts: parts)
            let calibration = if let tuningBoard { boardTuning?[tuningBoard]?[result.key] } else { tuning[result.key] }
            result.calibration = calibration ?? 1
            return result
        }
        set {
            parts = newValue.parts
            let key = Setup(model: shownModel ?? .miniX, parts: parts).key
            guard let tuningBoard else {
                tuning[key] = newValue.calibration
                // New adjustments made without a board must never be migrated to another board.
                if boardTuning == nil { boardTuning = [:] }
                return
            }
            var boards = boardTuning ?? [:]
            boards[tuningBoard, default: [:]][key] = newValue.calibration
            boardTuning = boards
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
    /// GPS suggestions only used rides after this date, for every board. Kept for settings saved before
    /// `calibrationDismissals`: it still holds for a board without its own date.
    var calibrationDismissed: Date?
    /// Per board, GPS suggestions only use rides after the rider's last Dismiss or Apply.
    var calibrationDismissals: [String: Date]?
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
    /// True while settings saved before F6 hold a shared calibration or Undo that no board has its own copy of yet.
    var needsTuningScope: Bool {
        boardTuning == nil && (!tuning.isEmpty || (calibrationHistory ?? []).contains { $0.board == nil })
    }

    /// Boards this phone still keeps something for: a controller record, an odometer reading, passive trips or a GPS
    /// suggestion date. A two-mode board never gets a controller record, so the record alone would miss it.
    var rememberedBoards: Set<String> {
        Set(controllerRecords.keys).union((mileage ?? [:]).keys).union((calibration?.chains ?? [:]).keys)
            .union((calibrationDismissals ?? [:]).keys).subtracting(["demo"])
    }

    /// Settings saved before F6 kept one calibration per parts for every board. Each board in `boards` gets its own
    /// copy, with its own Undo, so no shown number changes; a board saved later starts at 1.0. Runs once.
    mutating func scopeTuning(to boards: Set<String>) {
        guard boardTuning == nil else { return }
        boardTuning = tuning.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: boards.map { ($0, tuning) })
        calibrationHistory = calibrationHistory?.flatMap { change in
            change.board == nil ? [change] + boards.sorted().map { change.on($0) } : [change]
        }
    }

    /// Forget board: its calibration and Undo go with it.
    mutating func forgetTuning(_ board: String) {
        boardTuning?[board] = nil
        calibrationHistory?.removeAll { $0.board == board }
    }

    /// Public setups saved before mode tracking keep their hand-set range in Expert.
    /// Legacy preset defaults were already removed by migrateSetup.
    var chosenRange: ChosenRange? {
        let key = setup.key
        guard let miles = baselines[key] else { return nil }
        return ChosenRange(miles: miles, mode: baselineModes?[key] ?? 2)
    }
    /// Kept inside what `valid` accepts, so no stepper value can make the garage fail its check.
    mutating func choose(_ range: ChosenRange?) {
        let key = setup.key
        baselines[key] = range.map { min(Self.chosenMiles.upperBound, max(Self.chosenMiles.lowerBound, $0.miles)) }
        var modes = baselineModes ?? [:]
        modes[key] = range.map { min(Self.chosenModes.upperBound, max(Self.chosenModes.lowerBound, $0.mode)) }
        baselineModes = modes
    }
    static let chosenMiles = 1.0...25.0
    static let chosenModes = 0...4

    /// Brings saved hand-set ranges inside what `valid` accepts, as `choose` does. Garages saved before `choose`
    /// clamped could hold a value outside the stepper and failed the check. A value that isn't a number is dropped.
    mutating func clampChosenRanges() {
        baselines = baselines.compactMapValues { $0.isFinite ? min(Self.chosenMiles.upperBound, max(Self.chosenMiles.lowerBound, $0)) : nil }
        baselineModes = baselineModes?.mapValues { min(Self.chosenModes.upperBound, max(Self.chosenModes.lowerBound, $0)) }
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
        setup.valid && (0...50).contains(reserve)
            && tuning.values.allSatisfy { (0.6...1.5).contains($0) }
            && (boardTuning ?? [:]).values.allSatisfy { $0.values.allSatisfy { (0.6...1.5).contains($0) } }
            && baselines.values.allSatisfy { Self.chosenMiles.contains($0) }
            && (baselineModes ?? [:]).values.allSatisfy { Self.chosenModes.contains($0) }
            && rides.allSatisfy {
                $0.startTicks <= $0.ticks && $0.setup.valid && (0...100).contains($0.initial)
                    && (0...100).contains($0.remaining) && $0.setup.factor.isFinite
            }
    }
}
