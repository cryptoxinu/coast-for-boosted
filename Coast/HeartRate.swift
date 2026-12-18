import Foundation

/// One ride's heart rate from the Apple Watch workout, on a fixed 5-second grid: one byte of
/// beats per minute per slot, 0 where there was no reading. Slot `i` covers
/// `start + i × 5 s`, so no time offsets are stored. An hour is 720 bytes, under 1 KB as
/// base64 JSON. On iPhone each ride's trace is a file beside its route, excluded from backup
/// (`RouteStore.heartRateURL`).
struct HeartRateTrace: Codable, Equatable, Sendable {
    static let interval: TimeInterval = 5
    /// Readings outside this range are treated as sensor errors.
    static let validBPM: ClosedRange<Int> = 30...240
    /// Six hours. A longer workout keeps its first six hours.
    static let maximumSlots = 6 * 3600 / 5
    /// Fewer readings than this aren't worth showing.
    static let minimumSamples = 3

    let start: Date
    let bpm: Data

    private enum CodingKeys: String, CodingKey { case start = "s", bpm = "b" }

    init(start: Date, bpm: Data) {
        self.start = start
        // A copy, so indexes always start at 0 even when `bpm` is a slice. Out-of-range bytes
        // from a damaged or foreign payload become gaps.
        self.bpm = Data(bpm.prefix(Self.maximumSlots).map { Self.validBPM.contains(Int($0)) ? $0 : 0 })
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(start: try container.decode(Date.self, forKey: .start),
                  bpm: try container.decode(Data.self, forKey: .bpm))
    }

    struct Sample: Equatable, Sendable {
        let time: Date
        let bpm: Int
    }

    var samples: [Sample] {
        bpm.enumerated().compactMap { index, value in
            value == 0 ? nil : Sample(time: start.addingTimeInterval(Double(index) * Self.interval), bpm: Int(value))
        }
    }

    var count: Int { bpm.reduce(0) { $0 + ($1 == 0 ? 0 : 1) } }
    var end: Date { start.addingTimeInterval(Double(bpm.count) * Self.interval) }
    var isUsable: Bool { count >= Self.minimumSamples }

    var average: Int? {
        let values = bpm.filter { $0 != 0 }
        guard !values.isEmpty else { return nil }
        return Int((Double(values.reduce(0) { $0 + Int($1) }) / Double(values.count)).rounded())
    }

    var maximum: Int? { bpm.filter { $0 != 0 }.max().map(Int.init) }

    /// The reading for the slot that holds `time`, if any.
    func bpm(at time: Date) -> Int? {
        let index = Int((time.timeIntervalSince(start) / Self.interval).rounded(.down))
        guard bpm.indices.contains(index), bpm[index] != 0 else { return nil }
        return Int(bpm[index])
    }

    /// Mean of the readings between two times, or nil when none fall inside.
    func average(from lower: Date, to upper: Date) -> Double? {
        let first = max(0, Int((lower.timeIntervalSince(start) / Self.interval).rounded(.down)))
        let last = min(bpm.count - 1, Int((upper.timeIntervalSince(start) / Self.interval).rounded(.down)))
        guard first <= last else { return nil }
        let values = bpm[first...last].filter { $0 != 0 }
        guard !values.isEmpty else { return nil }
        return Double(values.reduce(0) { $0 + Int($1) }) / Double(values.count)
    }

    /// Only the slots inside `range`, so a workout that ran longer than the ride adds nothing
    /// to the ride's storage. Nil when too few readings remain.
    func trimmed(to range: ClosedRange<Date>) -> HeartRateTrace? {
        let first = max(0, Int((range.lowerBound.timeIntervalSince(start) / Self.interval).rounded(.down)))
        let last = min(bpm.count - 1, Int((range.upperBound.timeIntervalSince(start) / Self.interval).rounded(.down)))
        guard first <= last else { return nil }
        var slice = Data(bpm[first...last])
        // Leading and trailing gaps carry no information.
        while slice.first == 0 { slice.removeFirst() }
        while slice.last == 0 { slice.removeLast() }
        guard let offset = bpm[first...last].firstIndex(where: { $0 != 0 }) else { return nil }
        let trace = HeartRateTrace(start: start.addingTimeInterval(Double(offset) * Self.interval), bpm: slice)
        return trace.isUsable ? trace : nil
    }
}

/// What a ride keeps in the defaults blob, which device backups include: that heart rate exists,
/// and no bpm values. The readings, and everything shown from them, come from the ride's file.
struct HeartRateSummary: Codable, Equatable, Sendable {
    /// Readings in the file, so a changed file reloads the ride's analysis.
    let count: Int

    private enum CodingKeys: String, CodingKey { case count = "n" }

    init?(_ trace: HeartRateTrace) {
        guard trace.isUsable else { return nil }
        count = trace.count
    }
}

/// Collects live workout readings into 5-second slots, keeping each slot's highest reading so a
/// short spike isn't averaged away. Memory only: nothing is written during a ride.
struct HeartRateRecorder: Sendable {
    let start: Date
    private(set) var slots: [UInt8] = []

    init(start: Date) {
        self.start = start
    }

    mutating func add(_ bpm: Double, at time: Date) {
        guard bpm.isFinite else { return }
        let value = Int(bpm.rounded())
        guard HeartRateTrace.validBPM.contains(value) else { return }
        let offset = time.timeIntervalSince(start)
        guard offset >= 0 else { return }
        let index = Int(offset / HeartRateTrace.interval)
        guard index < HeartRateTrace.maximumSlots else { return }
        if index >= slots.count { slots += [UInt8](repeating: 0, count: index - slots.count + 1) }
        slots[index] = max(slots[index], UInt8(value))
    }

    /// Nil when the workout gathered too few readings, for example when Health access to heart
    /// rate was denied.
    var trace: HeartRateTrace? {
        let trace = HeartRateTrace(start: start, bpm: Data(slots))
        return trace.isUsable ? trace : nil
    }
}

/// What the Watch sends once, when its workout ends. `transferUserInfo` queues it, so it arrives
/// even if Coast on iPhone is suspended or the phone is out of range until later.
struct WatchHeartRate: Codable, Equatable, Sendable {
    static let key = "coast.heartRate"
    /// Six hours of slots as base64 plus the envelope stays well under this.
    static let maximumBytes = 16_384

    /// Start of the iPhone ride the workout joined, when the Watch knew it.
    let rideStart: Date?
    let trace: HeartRateTrace

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    static func decode(_ data: Data) -> WatchHeartRate? {
        guard data.count <= maximumBytes, let payload = try? JSONDecoder().decode(Self.self, from: data),
              payload.trace.isUsable else { return nil }
        return payload
    }

    /// What the Watch shares after a saved workout: only with heart rate sharing known to be on,
    /// and only for the iPhone ride the workout joined, trimmed to that ride. A walk or a trip without a ride, or
    /// readings around the ride, share nothing, so they can't take a real ride's place in the phone's waiting slots.
    static func forRide(_ trace: HeartRateTrace, ride: ClosedRange<Date>?, settings: WatchDashboard?) -> WatchHeartRate? {
        guard settings?.showsHeartRate == true, let ride, let trimmed = trace.trimmed(to: ride) else { return nil }
        return WatchHeartRate(rideStart: ride.lowerBound, trace: trimmed)
    }
}
