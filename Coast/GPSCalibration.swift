import Foundation

/// One ride's comparison of GPS speed against calibrated board speed.
struct GPSCheck: Codable, Equatable, Sendable {
    /// Robust GPS ÷ board speed ratio (median of qualifying pairs).
    var ratio: Double
    var samples: Int
    /// Distance covered by qualifying pairs.
    var miles: Double
    /// Robust relative spread (1.4826 × MAD ÷ median).
    var spread: Double
    /// Whole-ride GPS ÷ board distance, when GPS covered the ride without gaps.
    var distanceRatio: Double?
    /// The fine adjustment in use during the ride.
    var calibration: Double

    /// The fine adjustment that would have matched GPS on this ride.
    var implied: Double { calibration * ratio }
}

/// Pairs GPS and board speed only on steady, straight, accurate stretches.
enum GPSCalibration {
    static let minimumMPH = 6.0
    static let maximumSpeedAccuracy = 0.5          // m/s
    static let maximumHorizontalAccuracy = 10.0    // m
    static let maximumCourseAccuracy = 20.0        // degrees
    static let maximumTurnRate = 15.0              // degrees per second
    static let maximumAlignment = 1.5              // seconds between a GPS fix and the bracketing board readings
    static let steadyWindow = 2.0                  // seconds each side
    static let maximumAcceleration = 1.5           // mph/s
    static let maximumGPSAcceleration = 0.7        // m/s²
    static let ratioRange = 0.5...2.0
    static let minimumSamples = 20

    struct Pair: Equatable {
        let time: Date
        let gpsMPH: Double
        let boardMPH: Double
        let miles: Double
        var ratio: Double { gpsMPH / boardMPH }
    }

    /// Calibrated board speed at `time`, interpolated between readings no more than
    /// `maximumAlignment` away. Nil when stale, missing or reversing.
    /// First index whose time is at or after `time`. `board` is in time order.
    static func firstIndex(atOrAfter time: Date, in board: [BoardSample]) -> Int {
        var low = 0, high = board.count
        while low < high {
            let mid = (low + high) / 2
            if board[mid].time < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    static func boardSpeed(at time: Date, in board: [BoardSample], factor: Double) -> Double? {
        let after = firstIndex(atOrAfter: time, in: board)
        guard after < board.count else { return nil }
        let next = board[after]
        guard let b = next.stockMPH, next.time.timeIntervalSince(time) <= maximumAlignment else { return nil }
        if next.time == time { return b >= 0 ? b * factor : nil }
        guard after > 0, let a = board[after - 1].stockMPH,
              time.timeIntervalSince(board[after - 1].time) <= maximumAlignment, a >= 0, b >= 0 else { return nil }
        let span = next.time.timeIntervalSince(board[after - 1].time)
        let t = span > 0 ? time.timeIntervalSince(board[after - 1].time) / span : 0
        return (a + (b - a) * t) * factor
    }

    /// The board speed stayed within a narrow band around `time`.
    static func steady(at time: Date, in board: [BoardSample], factor: Double) -> Bool {
        let low = firstIndex(atOrAfter: time.addingTimeInterval(-steadyWindow), in: board)
        let high = firstIndex(atOrAfter: time.addingTimeInterval(steadyWindow).addingTimeInterval(0.000_1), in: board)
        let window = low < high ? Array(board[low..<high]) : []
        let speeds = window.compactMap { $0.stockMPH.map { $0 * factor } }
        guard speeds.count >= 3, speeds.count == window.count, speeds.allSatisfy({ $0 >= 0 }),
              let first = window.first, let last = window.last else { return false }
        let span = last.time.timeIntervalSince(first.time)
        guard span > 0, let low = speeds.min(), let high = speeds.max() else { return false }
        return high - low <= maximumAcceleration * span && abs(speeds[speeds.count - 1] - speeds[0]) / span <= maximumAcceleration
    }

    static func pairs(_ log: RideLog, factor: Double) -> [Pair] {
        var result: [Pair] = []
        for (index, fix) in log.gps.enumerated() {
            let mph = fix.speed * RideAnalysis.mphPerMetersPerSecond
            guard mph >= minimumMPH, fix.speedAccuracy > 0, fix.speedAccuracy <= maximumSpeedAccuracy,
                  (0...maximumHorizontalAccuracy).contains(fix.horizontalAccuracy),
                  let course = fix.course, let accuracy = fix.courseAccuracy, accuracy <= maximumCourseAccuracy,
                  index > 0 else { continue }
            let previous = log.gps[index - 1]
            let dt = fix.time.timeIntervalSince(previous.time)
            guard dt > 0, dt <= 2, abs(fix.speed - previous.speed) / dt <= maximumGPSAcceleration,
                  let before = previous.course else { continue }
            let turn = abs((course - before + 540).truncatingRemainder(dividingBy: 360) - 180)
            guard turn / dt <= maximumTurnRate,
                  let board = boardSpeed(at: fix.time, in: log.board, factor: factor), board >= minimumMPH,
                  steady(at: fix.time, in: log.board, factor: factor) else { continue }
            let pair = Pair(time: fix.time, gpsMPH: mph, boardMPH: board, miles: mph * dt / 3600)
            if ratioRange.contains(pair.ratio) { result.append(pair) }
        }
        return result
    }

    static func check(_ log: RideLog, ride: Ride) -> GPSCheck? {
        let pairs = pairs(log, factor: ride.setup.factor)
        guard pairs.count >= minimumSamples else { return nil }
        let ratios = pairs.map(\.ratio).sorted()
        let median = Self.median(ratios)
        let deviation = Self.median(ratios.map { abs($0 - median) }.sorted())
        var distance: Double?
        if ride.gpsReliable, let gps = ride.gpsMiles, gps >= 1, ride.miles >= 1 { distance = gps / ride.miles }
        return GPSCheck(ratio: median, samples: pairs.count, miles: pairs.reduce(0) { $0 + $1.miles },
                        spread: 1.4826 * deviation / median, distanceRatio: distance,
                        calibration: ride.setup.calibration)
    }

    static func median(_ sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }
}

struct CalibrationSuggestion: Equatable, Sendable {
    let setup: Setup
    /// The fine adjustment GPS points to, inside Setup's valid range.
    let calibration: Double
    /// What GPS measured, before clamping to the valid range.
    var measured: Double
    let rides: Int
    let miles: Double
    /// False when GPS points outside the adjustable range, so a part is likely mis-set.
    let applicable: Bool
    let cause: String?

    /// The change Apply makes. Positive when GPS reads faster than the board.
    var change: Double { calibration / setup.calibration - 1 }
    /// The difference GPS actually measured, which can be outside what Apply can set.
    var measuredChange: Double { measured / setup.calibration - 1 }

    var headline: String {
        let percent = abs(measuredChange * 100).formatted(.number.precision(.fractionLength(0)))
        return "GPS says you’re \(percent)% \(measuredChange > 0 ? "faster" : "slower") than the board."
    }
}

struct CalibrationChange: Codable, Equatable, Sendable {
    let date: Date
    /// `Setup.key` of the parts it adjusted.
    let key: String
    let from: Double
    let to: Double
    /// The board it was applied to, by record key. Nil in changes saved before F6, which `scopeTuning(to:)` copies
    /// to each saved board.
    var board: String?

    init(date: Date, key: String, from: Double, to: Double, board: String? = nil) {
        self.board = board
        self.date = date
        self.key = key
        self.from = from
        self.to = to
    }

    private enum CodingKeys: String, CodingKey { case board, date, key, from, to, wheel, teeth, customMM }

    /// Changes saved by earlier versions name a wheel preset instead of a key.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        board = try container.decodeIfPresent(String.self, forKey: .board)
        date = try container.decode(Date.self, forKey: .date)
        from = try container.decode(Double.self, forKey: .from)
        to = try container.decode(Double.self, forKey: .to)
        if let key = try container.decodeIfPresent(String.self, forKey: .key) {
            self.key = key
        } else {
            let wheel = try container.decode(String.self, forKey: .wheel)
            let teeth = try container.decode(Int.self, forKey: .teeth)
            let custom = try container.decodeIfPresent(Int.self, forKey: .customMM)
            guard let setup = LegacySetup.setup(wheel: wheel, teeth: teeth, customMM: custom,
                                                model: LegacySetup.model(decoder)) else {
                throw DecodingError.dataCorruptedError(forKey: .wheel, in: container, debugDescription: "Unknown wheel")
            }
            key = setup.key
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(date, forKey: .date)
        try container.encode(key, forKey: .key)
        try container.encode(from, forKey: .from)
        try container.encode(to, forKey: .to)
        try container.encodeIfPresent(board, forKey: .board)
    }

    func matches(_ setup: Setup, board: String?) -> Bool {
        self.board == board && key == setup.key
    }

    /// This change, as one `board` made.
    func on(_ board: String) -> CalibrationChange {
        var change = self
        change.board = board
        return change
    }
}

enum CalibrationAdvisor {
    static let minimumChange = 0.02
    static let maximumRideSpread = 0.06
    static let maximumDisagreement = 0.04
    static let recentRides = 8

    /// Suggests a fine adjustment for `setup` after enough consistent GPS evidence.
    static func suggestion(rides: [Ride], setup: Setup, since dismissed: Date? = nil) -> CalibrationSuggestion? {
        let evidence = rides
            .filter { $0.setup.sameParts(as: setup) && $0.start > (dismissed ?? .distantPast) }
            .compactMap { ride in ride.gpsCheck.map { (ride, $0) } }
            .filter { $0.1.spread <= maximumRideSpread && $0.1.miles > 0 }
            .sorted { $0.0.start > $1.0.start }
            .prefix(recentRides)
        let miles = evidence.reduce(0) { $0 + $1.1.miles }
        guard (evidence.count >= 2 && miles >= 1) || miles >= 2 else { return nil }
        let implied = weightedMedian(evidence.map { ($0.1.implied, $0.1.miles) })
        // Every ride with real coverage must agree, or the evidence isn't stable yet.
        let solid = evidence.filter { $0.1.miles >= 0.3 }
        guard solid.allSatisfy({ abs($0.1.implied / implied - 1) <= maximumDisagreement }) else { return nil }
        guard abs(implied / setup.calibration - 1) >= minimumChange else { return nil }
        let range = 0.6...1.5
        let clamped = min(range.upperBound, max(range.lowerBound, implied))
        return CalibrationSuggestion(
            setup: setup, calibration: clamped, measured: implied, rides: evidence.count, miles: miles,
            applicable: clamped == implied, cause: likelyCause(ratio: implied / setup.calibration, setup: setup))
    }

    static func weightedMedian(_ values: [(Double, Double)]) -> Double {
        let sorted = values.sorted { $0.0 < $1.0 }
        let half = sorted.reduce(0) { $0 + $1.1 } / 2
        var total = 0.0
        for (value, weight) in sorted {
            total += weight
            if total >= half { return value }
        }
        return sorted.last?.0 ?? 1
    }

    /// Short possible causes, closest first. `ratio` is GPS ÷ board with the current profile.
    /// The candidates are the model's stock parts, in case the setup no longer matches the board.
    /// GPS can't tell close ratios apart, so up to two candidates are named, never a certainty.
    static func likelyCause(ratio: Double, setup: Setup) -> String? {
        let actual = setup.factor * ratio
        let model = setup.model
        var candidates: [(String, Double)] = []
        func consider(_ label: String, mm: Int, teeth: Int) {
            let other = Setup(model: model, parts: Parts(mm: mm, teeth: teeth), calibration: setup.calibration)
            candidates.append((label, abs(other.factor / actual - 1)))
        }
        if setup.teeth != model.pulleyTeeth {
            consider("\(model.pulleyTeeth)T pulley (set: \(setup.teeth)T)", mm: setup.diameter, teeth: model.pulleyTeeth)
        }
        if setup.diameter != model.wheelMM {
            consider("\(model.wheelMM) mm wheels (set: \(setup.diameter) mm)", mm: model.wheelMM, teeth: setup.teeth)
        }
        if setup.teeth != model.pulleyTeeth && setup.diameter != model.wheelMM {
            consider("stock wheels and pulley", mm: model.wheelMM, teeth: model.pulleyTeeth)
        }
        let close = candidates.filter { $0.1 <= 0.03 }.sorted { $0.1 < $1.1 }.prefix(2).map(\.0)
        if !close.isEmpty { return "Possible: " + close.joined(separator: " or ") + "." }
        if abs(ratio - 1) <= 0.08 { return ratio < 1 ? "Possible: worn wheels." : "Possible: wheel diameter." }
        return "Check wheel and pulley selection."
    }
}

extension Setup {
    /// Scales the fine adjustment by a GPS ratio, within the valid range.
    func calibrated(byRatio ratio: Double) -> Setup? {
        calibrated(referenceMiles: ratio, measuredMiles: 1)
    }
}

extension Preferences {
    /// The current board's last Apply on these parts, while it still holds. Another board's changes never show.
    var lastCalibrationChange: CalibrationChange? {
        calibrationHistory?.last { $0.matches(setup, board: tuningBoard) && $0.to == setup.calibration }
    }

    /// The date before which `board`'s rides no longer suggest anything.
    func calibrationDismissed(for board: String) -> Date? { calibrationDismissals?[board] ?? calibrationDismissed }

    mutating func dismissCalibration(for board: String, at date: Date) {
        var dates = calibrationDismissals ?? [:]
        dates[board] = date
        calibrationDismissals = dates
    }

    /// Applies a suggestion the rider confirmed to the current board (`tuningBoard`), keeping the old value for undo.
    /// Each board keeps its last 10 changes.
    mutating func apply(_ suggestion: CalibrationSuggestion, at date: Date = .now) {
        guard let board = tuningBoard, suggestion.applicable, setup.sameParts(as: suggestion.setup),
              (0.6...1.5).contains(suggestion.calibration) else { return }
        let current = setup
        let history = (calibrationHistory ?? []) + [CalibrationChange(
            date: date, key: current.key,
            from: current.calibration, to: suggestion.calibration, board: board)]
        calibrationHistory = history.filter { $0.board != board } + history.filter { $0.board == board }.suffix(10)
        setup.calibration = suggestion.calibration
        dismissCalibration(for: board, at: date)
    }

    @discardableResult
    mutating func undoCalibration() -> Bool {
        guard let change = lastCalibrationChange, (0.6...1.5).contains(change.from) else { return false }
        setup.calibration = change.from
        calibrationHistory?.removeAll { $0 == change }
        return true
    }
}

extension BoardSession {
    /// The GPS suggestion for this board's parts. Another board's rides never count, even on the same wheels, because
    /// its own controller and tires can read differently.
    var calibrationSuggestion: CalibrationSuggestion? {
        guard let board = recordKey else { return nil }
        return CalibrationAdvisor.suggestion(rides: ownRides, setup: prefs.setup, since: prefs.calibrationDismissed(for: board))
    }

    /// Hides this board's suggestion until new rides make another. Other boards keep theirs.
    func dismissCalibration() {
        guard let board = recordKey else { return }
        prefs.dismissCalibration(for: board, at: clock())
    }

    /// Applies to this board only. With no saved board there is nothing to apply to.
    func applyCalibration(_ suggestion: CalibrationSuggestion) {
        prefs.apply(suggestion, at: clock())
    }
}
