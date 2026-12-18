import Foundation
import OSLog

/// One trusted reading the phone already had. Taking one never reads, connects or locates.
struct BoardPoint: Codable, Equatable, Sendable {
    let source: String
    let setup: Setup
    let mode: Int
    let battery: Int
    let ticks: UInt32
    /// `Mileage.discontinuity` when the point was taken. A change means the odometer can't be compared.
    let discontinuity: Bool
    let date: Date
    let link: UUID
}

/// Battery used between two points without Start ride. Not a Ride, so it never shows in the ride list.
struct CalibrationTrip: Codable, Equatable, Sendable {
    let source: String
    let setup: Setup
    let mode: Int
    let miles: Double
    let initial: Int
    let remaining: Int
    let start: Date
    let end: Date
    /// The most charge, in points, that could have been added unseen. Zero when one link watched the whole trip.
    let hidden: Double
    /// The forecast temperature during the trip, when Coast already had one. Nil in trips saved before it was kept.
    var celsius: Double?
    var spent: Int { initial - remaining }
}

/// A charge that split two discharge sessions, as an EV resets "since last charge".
struct ChargeEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// A link saw the charging flag.
        case seen
        /// The battery was higher than at the previous point.
        case between
        /// A trip used too little for its distance, so a charge probably happened unseen.
        case suspected
    }
    let source: String
    let date: Date
    let from: Int
    let to: Int
    let minutes: Double?
    let kind: Kind
}

/// When a link saw the charging flag.
struct ChargeSighting: Codable, Equatable, Sendable {
    var start: Date
    var end: Date
}

/// Charge speed in points per minute below and above 80%, learned from links that watched a charge.
struct ChargeRate: Codable, Equatable, Sendable {
    /// Assumption: Boosted gives about 1 h 45 min for a full XR charge, and lithium chargers taper near full.
    /// 0–80% at 1.1 and 80–100% at 0.6 points a minute takes 106 minutes. An SR pack (1 h 15 min) is
    /// quicker until watched charges teach the real rate.
    static let prior = [1.1, 0.6]
    static let priorMinutes = 20.0
    /// A longer gap between readings means the link wasn't watching.
    static let longestGap: TimeInterval = 600
    var points = [0.0, 0.0]
    var minutes = [0.0, 0.0]

    private static func band(_ charge: Int) -> Int { charge < 80 ? 0 : 1 }

    func perMinute(at charge: Int) -> Double {
        let band = Self.band(charge)
        return (Self.prior[band] * Self.priorMinutes + points[band]) / (Self.priorMinutes + minutes[band])
    }

    /// The fastest the charger could have added points, for the hidden-charge bound.
    var fastest: Double { max(perMinute(at: 0), perMinute(at: 100)) }

    func minutesToFull(from charge: Int) -> Double {
        let now = Double(min(100, max(0, charge)))
        return max(0, 80 - now) / perMinute(at: 0) + (100 - max(80, now)) / perMinute(at: 100)
    }

    /// Adds charging the link watched after `cursor`. Returns the new cursor.
    mutating func learn(_ readings: [ChargeHistory.Reading], after cursor: Date?) -> Date? {
        var latest = cursor
        for (a, b) in zip(readings, readings.dropFirst()) where b.date > (cursor ?? .distantPast) {
            latest = b.date
            let gap = b.date.timeIntervalSince(a.date)
            guard a.charging == true, b.charging == true, gap > 0, gap <= Self.longestGap, b.percent >= a.percent else { continue }
            let band = Self.band(a.percent)
            minutes[band] += gap / 60
            points[band] += Double(b.percent - a.percent)
        }
        return latest
    }
}

/// The two points that matter for one board: where the current unmeasured stretch began, and the newest.
struct PointChain: Codable, Equatable, Sendable {
    var anchor: BoardPoint
    var last: BoardPoint
    /// Charging seen after `last`. The next point starts a new discharge session.
    var charge: ChargeSighting?
}

/// Everything passive calibration keeps, inside Preferences. Small and bounded by design.
struct PassiveCalibration: Codable, Equatable, Sendable {
    static let tripLimit = 60
    static let chargeLimit = 30
    // Project choices.
    static let longestGap: TimeInterval = 6 * 3600
    static let shortestMiles = 0.5
    static let fewestPoints = 3
    static let fastestMPH = 45.0
    static let fastestAverageMPH = 20.0
    static let gaugeJitter = 1
    /// Below this many miles the board didn't move, so the stretch restarts from the newer point.
    static let stillMiles = 0.05
    /// A trip using less than this share of the model's rate, after two spreads, means an unseen charge.
    static let floorShare = 0.6

    enum Reason: String, Equatable, Sendable {
        case otherSource, otherSetup, odometer, modeChanged, tooLong, tooFast, implausible, recorded
    }
    enum Verdict: Equatable, Sendable {
        case first, duplicate, still, tooSmall, charged, suspected, trip
        case rejected(Reason)
    }

    var chains: [String: PointChain] = [:]
    var trips: [CalibrationTrip] = []
    var charges: [ChargeEvent] = []
    /// Charging learned before rates were kept per board, from whichever boards were saved then. It can't be told
    /// apart by board, so forgetting any board drops it.
    var chargeRate = ChargeRate()
    /// Each saved board's own charging, by board ID, so Forget takes a board's with it. Nil in
    /// stores saved before it was kept.
    var chargeRates: [String: ChargeRate]?

    /// The rate a board's charges are judged and timed with: its own, plus any learned before rates were per board.
    func rate(for board: String) -> ChargeRate {
        let own = chargeRates?[board] ?? ChargeRate()
        return ChargeRate(points: zip(chargeRate.points, own.points).map(+), minutes: zip(chargeRate.minutes, own.minutes).map(+))
    }

    /// Adds charging a link watched for `board` after `cursor` to that board's rate. Returns the new cursor.
    mutating func learnRate(_ readings: [ChargeHistory.Reading], board: String, after cursor: Date?) -> Date? {
        var own = chargeRates?[board] ?? ChargeRate()
        let latest = own.learn(readings, after: cursor)
        if own != ChargeRate() { chargeRates = (chargeRates ?? [:]).merging([board: own]) { $1 } }
        return latest
    }

    /// Forget board: everything learned from that board goes, its point chain, trips, charge events and charge rate.
    /// Sources are "board/pack", so another board's are kept. The rate learned before rates were per board goes too,
    /// as it may hold this board's charging; the remaining boards' own rates stand without it.
    mutating func forget(board: String) {
        let prefix = board + "/"
        chains[board] = nil
        trips.removeAll { $0.source.hasPrefix(prefix) }
        charges.removeAll { $0.source.hasPrefix(prefix) }
        chargeRates?[board] = nil
        chargeRate = ChargeRate()
    }

    /// Adds a link's newest point and any charging it saw, in time order.
    @discardableResult
    mutating func commit(_ point: BoardPoint?, charging: ChargeSighting?, board: String, rides: [Ride],
                         expected: RangeModel?) -> Verdict? {
        guard let point else {
            if let charging { note(charging, board: board) }
            return nil
        }
        if let charging, charging.end <= point.date { note(charging, board: board) }
        let verdict = add(point, board: board, rides: rides, expected: expected)
        if let charging, charging.end > point.date { note(charging, board: board) }
        return verdict
    }

    private mutating func note(_ seen: ChargeSighting, board: String) {
        guard var chain = chains[board], seen.end > chain.last.date else { return }
        let start = max(seen.start, chain.last.date)
        chain.charge = ChargeSighting(start: min(chain.charge?.start ?? start, start), end: max(chain.charge?.end ?? seen.end, seen.end))
        chains[board] = chain
    }

    mutating func add(_ point: BoardPoint, board: String, rides: [Ride], expected: RangeModel?) -> Verdict {
        guard var chain = chains[board] else {
            chains[board] = PointChain(anchor: point, last: point)
            return .first
        }
        // A new link, or an observed mode, setup or source change, may land in the same second as the
        // last point. It still takes over the stretch.
        guard point.date > chain.last.date || point.date == chain.last.date &&
                (point.link != chain.last.link || !point.sameStretch(as: chain.last)) else { return .duplicate }
        defer { chains[board] = chain }
        // A charge ends the discharge session. The newer point is the next session's baseline.
        if chain.charge != nil || point.battery > chain.last.battery + Self.gaugeJitter {
            log(ChargeEvent(source: point.source, date: chain.charge?.start ?? chain.last.date, from: chain.last.battery,
                            to: point.battery, minutes: chain.charge.map { $0.end.timeIntervalSince($0.start) / 60 },
                            kind: chain.charge == nil ? .between : .seen))
            chain = PointChain(anchor: point, last: point)
            return .charged
        }
        let verdict = Self.judge(from: chain.anchor, to: point, rides: rides, expected: expected, rate: rate(for: board))
        switch verdict {
        case .trip(let trip):
            trips = Array((trips + [trip]).sorted { $0.end < $1.end }.suffix(Self.tripLimit))
            chain = PointChain(anchor: point, last: point)
            return .trip
        case .suspected:
            log(ChargeEvent(source: point.source, date: chain.anchor.date, from: chain.anchor.battery, to: point.battery,
                            minutes: nil, kind: .suspected))
            chain = PointChain(anchor: point, last: point)
            return .suspected
        case .tooSmall:
            chain.last = point
            return .tooSmall
        case .still:
            chain = PointChain(anchor: point, last: point)
            return .still
        case .rejected(let reason):
            chain = PointChain(anchor: point, last: point)
            return .rejected(reason)
        }
    }

    private mutating func log(_ event: ChargeEvent) {
        charges = Array((charges + [event]).suffix(Self.chargeLimit))
    }

    enum Judgement: Equatable, Sendable {
        case trip(CalibrationTrip), suspected, tooSmall, still
        case rejected(Reason)
    }

    /// The guards for one stretch between two points. Charging is handled before this.
    static func judge(from a: BoardPoint, to b: BoardPoint, rides: [Ride], expected: RangeModel?,
                      rate: ChargeRate) -> Judgement {
        guard a.source == b.source else { return .rejected(.otherSource) }
        guard a.setup == b.setup else { return .rejected(.otherSetup) }
        guard a.discontinuity == b.discontinuity, b.ticks >= a.ticks else { return .rejected(.odometer) }
        guard a.mode == b.mode else { return .rejected(.modeChanged) }
        let elapsed = b.date.timeIntervalSince(a.date)
        guard elapsed <= longestGap else { return .rejected(.tooLong) }
        let miles = a.setup.miles(ticks: Double(b.ticks - a.ticks))
        guard miles >= stillMiles else { return .still }
        let board = a.source.split(separator: "/").first.map(String.init) ?? a.source
        // A recorded ride already counted this battery.
        if rides.contains(where: { ($0.source == board || $0.source.hasPrefix(board + "/")) && $0.start < b.date && $0.end > a.date }) {
            return .rejected(.recorded)
        }
        guard elapsed > 0, miles / elapsed * 3600 <= fastestMPH else { return .rejected(.tooFast) }
        let spent = a.battery - b.battery
        guard miles >= shortestMiles, spent >= fewestPoints else { return .tooSmall }
        let hidden = a.link == b.link ? 0 : hiddenCharge(elapsed: elapsed, miles: miles, mode: a.mode, setup: a.setup, rate: rate)
        if hidden > 0.1 * Double(spent), let expected, expected.rates.indices.contains(a.mode) {
            let model = expected.rates[a.mode]
            if Double(spent) / miles < floorShare * model.percentPerMile * exp(-2 * model.spread) { return .suspected }
        }
        let full = miles * 100 / Double(spent)
        // Too far for the battery used is what an unseen charge looks like. Too short never is.
        guard (1...25).contains(full) else { return full > 25 && hidden > 0 ? .suspected : .rejected(.implausible) }
        return .trip(CalibrationTrip(source: a.source, setup: a.setup, mode: a.mode, miles: miles, initial: a.battery,
                                     remaining: b.battery, start: a.date, end: b.date, hidden: hidden))
    }

    /// The most charge that fits in the time not spent riding. Riding time assumes the fastest plausible
    /// average, so idle time, and with it the bound, is never underestimated.
    static func hiddenCharge(elapsed: TimeInterval, miles: Double, mode: Int, setup: Setup, rate: ChargeRate) -> Double {
        let speeds = setup.model.topMPH
        let top = min(fastestAverageMPH, speeds[min(max(0, mode), speeds.count - 1)] * setup.factor)
        let idle = max(0, elapsed / 60 - miles / top * 60)
        return min(100, idle * rate.fastest)
    }
}

/// Scratch for one link: its newest trusted point and any charging it saw. Discarded with the link.
struct PassiveLink {
    var latest: BoardPoint?
    var committed = false
    var charging: ChargeSighting?
    var rateCursor: Date?
    /// The last time this link spoke for the saved board. Charge readings after it never train the rate.
    var trustedAt: Date?
}

extension BoardPoint {
    /// Mode, setup and pack source all match, so one stretch can run from one point to the other.
    func sameStretch(as other: BoardPoint) -> Bool {
        mode == other.mode && setup == other.setup && source == other.source
    }
}

extension BoardSession {
    private static let passiveLog = Logger(subsystem: "Coast", category: "Calibration")

    /// Called after every reading Coast already made. Builds a point only from fresh, trusted values.
    func notePassive(at now: Date) {
        guard !demo, state == .live, active == nil, savedID != nil else { return }
        // Only a link that matches the saved record speaks for it, charging included (Review S2).
        guard trust != .inspection else { return }
        passiveLink.trustedAt = now
        if board.fresh(.charging, at: now, seconds: 25), board.isCharging == true {
            // The discharge before the charger went in is judged at its last unplugged point (M2).
            if passiveLink.charging == nil, passiveLink.latest != nil { commitPassive() }
            passiveLink.charging = ChargeSighting(start: passiveLink.charging?.start ?? now, end: now)
            return
        }
        let parked = Snapshot.odometerLimit(parked: true)
        // A readable pack ID that hasn't answered yet would make the point look like another pack.
        guard board.packIDSettled(access: access), board.fresh(.battery, at: now, seconds: 35),
              board.fresh(.charging, at: now, seconds: 25),
              board.fresh(.mode, at: now, seconds: 35), board.fresh(.odometer, at: now, seconds: parked),
              board.byte(.charging) == 0, let battery = board.byte(.battery), let mode = board.selection,
              let mileage = currentMileage else { return }
        let point = BoardPoint(source: source, setup: prefs.setup, mode: mode, battery: battery, ticks: mileage.ticks,
                               discontinuity: mileage.discontinuity, date: now, link: linkID)
        // An observed mode, setup or source change ends the stretch at the point before it, and the new
        // point starts the next one, so neither side trains with the other's miles (M3).
        let changed = passiveLink.latest.map { !$0.sameStretch(as: point) } ?? false
        if changed { commitPassive() }
        passiveLink.latest = point
        // The first point after a charge is committed at once, so the charge always splits the session there.
        if !passiveLink.committed || passiveLink.charging != nil || changed {
            commitPassive()
            passiveLink.charging = nil
        }
    }

    /// Saves the link's newest point. Runs on the first point, at an observed change, when the app goes
    /// inactive, and as the link closes.
    func commitPassive() {
        guard !demo, active == nil, let board = savedID?.uuidString,
              passiveLink.latest != nil || passiveLink.charging != nil || !chargeHistory.points.isEmpty else { return }
        var store = prefs.calibration ?? PassiveCalibration()
        let trusted = chargeHistory.points.filter { $0.date <= passiveLink.trustedAt ?? .distantPast }
        passiveLink.rateCursor = store.learnRate(trusted, board: board, after: passiveLink.rateCursor)
        let verdict = store.commit(passiveLink.latest, charging: passiveLink.charging, board: board, rides: prefs.rides,
                                   expected: passiveLink.latest == nil ? nil : rangeModel)
        if passiveLink.latest != nil { passiveLink.committed = true }
        if let verdict { Self.passiveLog.debug("Calibration point: \(String(describing: verdict))") }
        if store != (prefs.calibration ?? PassiveCalibration()) { prefs.calibration = store }
        if verdict == .trip, let latest = passiveLink.latest,
           let trip = store.trips.last(where: { $0.end == latest.date && $0.source == latest.source }) {
            checkTripWeather(trip)
        }
    }

    /// Passive trips for the range model, from this phone's store.
    var calibrationTrips: [CalibrationTrip] { prefs.calibration?.trips ?? [] }

    /// "40 min" or "1 h 20 min" until full, from the learned charge rate. Nil unless charging now.
    var fullIn: String? {
        let now = clock()
        guard connected, board.fresh(.charging, at: now, seconds: 25), board.isCharging == true,
              let charge = board.byte(.battery), charge < 100 else { return nil }
        let rate = savedID.flatMap { prefs.calibration?.rate(for: $0.uuidString) } ?? ChargeRate()
        let minutes = Int((rate.minutesToFull(from: charge) / 5).rounded(.up)) * 5
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h" + (minutes % 60 == 0 ? "" : " \(minutes % 60) min")
    }
}
