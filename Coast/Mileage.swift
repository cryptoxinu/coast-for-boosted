import Foundation

/// Keep the ESC's factory odometer separate from wheel-calibrated rides.
/// The trip origin is a phone-only bookmark, never a command to the board.
struct Mileage: Codable, Equatable {
    let model: Int
    let ticks: UInt32
    let date: Date
    private(set) var origin: UInt32?
    /// The wheels' speed factor when the trip started. Only trips from before `originSetup` was kept rely on it.
    private(set) var originFactor: Double?
    /// The wheels and pulley the trip started on, so the trip reads in true miles. Nil for older trips.
    private(set) var originSetup: Setup?
    private(set) var discontinuity = false

    /// The factory odometer always uses the reported model's stock scale.
    static func miles(ticks: UInt32, model: Int) -> Double {
        Double(ticks) * (BoardModel(rawValue: model) ?? .miniX).milesPerTick
    }

    init?(_ board: Snapshot, previous: Mileage?) {
        guard let model = board.byte(.model), board.model != nil, let ticks = board.ticks,
              let date = board.dates[.odometer] else { return nil }
        self.model = model
        self.ticks = ticks
        self.date = date
        if let previous {
            discontinuity = previous.discontinuity || previous.model != model || ticks < previous.ticks
            origin = discontinuity ? nil : previous.origin
            originFactor = discontinuity ? nil : previous.originFactor
            originSetup = discontinuity ? nil : previous.originSetup
        }
    }

    var total: Double { Self.miles(ticks: ticks, model: model) }
    var trip: Double? {
        guard !discontinuity, let origin, ticks >= origin else { return nil }
        return Self.miles(ticks: ticks - origin, model: model)
    }
    mutating func restartTrip(setup: Setup) {
        origin = ticks
        originFactor = setup.factor
        originSetup = setup
        discontinuity = false
    }

    /// A trip saved with only its factor learns its wheels and pulley the next time it's saved on parts with that
    /// exact factor, so a later distance calibration no longer resets it.
    mutating func adopt(_ setup: Setup) {
        guard trip != nil, originSetup == nil, let originFactor, abs(originFactor - setup.factor) < 1e-9 else { return }
        originSetup = setup
    }

    /// The trip as Coast shows it: true miles on `setup`, or stock miles for a trip started before Coast kept the
    /// wheels. Nil after a wheel or pulley change, until the trip restarts. A distance calibration only sharpens the
    /// whole trip. The board never sees any of it.
    func shownTrip(on setup: Setup) -> (miles: Double, stock: Bool)? {
        guard let trip else { return nil }
        if let originSetup { return originSetup.sameParts(as: setup) ? (trip * setup.factor, false) : nil }
        guard let originFactor else { return (trip, true) }
        return abs(originFactor - setup.factor) < 1e-9 ? (trip * setup.factor, false) : nil
    }
}

extension Snapshot {
    var trainingPackID: String {
        guard let packSerial, packSerial != 0, packSerial != .max else { return "—" }
        return display(.packID)
    }

    /// A readable pack ID has answered, failed, timed out or come back invalid. One that isn't
    /// discovered or can't be read counts as settled, so a controller with no ID still trains as `—`.
    func packIDSettled(access: [Field: FieldAccess]) -> Bool {
        guard let flags = access[.packID], flags.readable else { return true }
        return values[.packID] != nil || flags.readFailed || flags.timedOut || flags.invalid
    }

    func identityReady(access: [Field: FieldAccess]) -> Bool {
        guard ControllerRecord(self) != nil else { return false }
        return [Field.motorID, .motorFirmware].allSatisfy { field in
            guard let flags = access[field], flags.readable else { return true }
            guard !flags.readFailed, !flags.invalid, !flags.timedOut, let bytes = values[field] else { return false }
            return field != .motorFirmware || (3...4).contains(bytes.count)
        }
    }
}

enum MileageBoundary { case start, finish, restartTrip }

struct BoundaryRequest {
    let purpose: MileageBoundary
    let deadline: Date
    var waitingForEarlierRead: Bool
    /// The final reading must be a reply, so any odometer notification stops first.
    var waitingForSilence = false
}

/// Check consecutive readings even when the last disk checkpoint is older.
/// Do not impose a speed bound across distinct connections.
struct MileageCursor {
    private(set) var latest: Mileage?

    private var suspectedReset: Mileage?

    mutating func accept(_ next: Mileage, saved: Mileage? = nil) -> Bool {
        if let prior = latest ?? saved, next.model == prior.model, next.ticks < prior.ticks {
            // A single bad packet must not erase a trip origin, including on reconnect.
            guard let lower = suspectedReset, lower.model == next.model,
                  next.date > lower.date, next.ticks >= lower.ticks, plausible(next, after: lower) else {
                suspectedReset = next
                return false
            }
        } else if let latest, next.model == latest.model, !plausible(next, after: latest) {
            return false
        }
        suspectedReset = nil
        latest = next
        return true
    }

    private func plausible(_ next: Mileage, after earlier: Mileage) -> Bool {
        let elapsed = max(0, next.date.timeIntervalSince(earlier.date))
        return next.total - earlier.total <= 0.03 + elapsed * 50 / 3600
    }
}
