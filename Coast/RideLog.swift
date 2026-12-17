import CoreLocation
import Foundation

/// One board reading during a ride. `stockMPH` is the controller's signed speed before
/// the wheel profile, timestamped when the reading arrived.
struct BoardSample: Codable, Equatable, Sendable {
    var time: Date
    var stockMPH: Double?
    var battery: Int?
    var mode: Int?
    var charging: Bool?
    /// "Motor output (raw)", only while a fresh value exists. Units unverified.
    var power: Int?

    private enum CodingKeys: String, CodingKey {
        case time = "t", stockMPH = "v", battery = "b", mode = "m", charging = "c", power = "p"
    }
}

/// GPS speed and its quality, without coordinates. Used for the GPS speed check.
struct GPSSpeedSample: Codable, Equatable, Sendable {
    var time: Date
    /// m/s
    var speed: Double
    var speedAccuracy: Double
    var horizontalAccuracy: Double
    /// Degrees, when Core Location reports a valid course.
    var course: Double?
    var courseAccuracy: Double?

    private enum CodingKeys: String, CodingKey {
        case time = "t", speed = "s", speedAccuracy = "sa", horizontalAccuracy = "ha", course = "c", courseAccuracy = "ca"
    }

    init(time: Date, speed: Double, speedAccuracy: Double, horizontalAccuracy: Double,
         course: Double? = nil, courseAccuracy: Double? = nil) {
        self.time = time
        self.speed = speed
        self.speedAccuracy = speedAccuracy
        self.horizontalAccuracy = horizontalAccuracy
        self.course = course
        self.courseAccuracy = courseAccuracy
    }

    init?(_ fix: CLLocation) {
        guard fix.speed >= 0, fix.speedAccuracy >= 0 else { return nil }
        self.init(time: fix.timestamp, speed: fix.speed, speedAccuracy: fix.speedAccuracy,
                  horizontalAccuracy: fix.horizontalAccuracy,
                  course: fix.course >= 0 && fix.courseAccuracy >= 0 ? fix.course : nil,
                  courseAccuracy: fix.course >= 0 && fix.courseAccuracy >= 0 ? fix.courseAccuracy : nil)
    }
}

/// Board telemetry for one ride, kept even when route saving is off. No coordinates.
struct RideLog: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maximumSamples = 20_000
    /// Readings closer together than this are skipped.
    static let minimumBoardInterval = 0.4

    var version = Self.currentVersion
    var rideID: UUID
    var start: Date
    var board: [BoardSample] = []
    var gps: [GPSSpeedSample] = []
    var finished = false
    var interrupted = false

    /// Adds a board reading when the speed reading is new. Returns whether it was kept.
    @discardableResult
    mutating func record(_ snapshot: Snapshot, at now: Date) -> Bool {
        guard let speedTime = snapshot.dates[.speed], snapshot.fresh(.speed, at: now), speedTime >= start,
              speedTime.timeIntervalSince(board.last?.time ?? .distantPast) >= Self.minimumBoardInterval else { return false }
        board.append(BoardSample(
            time: speedTime, stockMPH: snapshot.stockMPH,
            battery: snapshot.fresh(.battery, at: now, seconds: 35) ? snapshot.byte(.battery) : nil,
            mode: snapshot.fresh(.mode, at: now, seconds: 35) ? snapshot.selection : nil,
            charging: snapshot.fresh(.charging, at: now, seconds: 25) ? snapshot.byte(.charging).map { $0 == 1 } : nil,
            power: snapshot.rawPower(at: now)))
        if board.count > Self.maximumSamples { board = Self.halve(board) }
        return true
    }

    @discardableResult
    mutating func record(_ fix: CLLocation, now: Date) -> Bool {
        guard RouteSampler.usable(fix, rideStart: start, now: now), let sample = GPSSpeedSample(fix),
              sample.time > (gps.last?.time ?? .distantPast) else { return false }
        gps.append(sample)
        if gps.count > Self.maximumSamples { gps = Self.halve(gps) }
        return true
    }

    static func halve<T>(_ items: [T]) -> [T] {
        items.enumerated().filter { $0.offset.isMultiple(of: 2) || $0.offset == items.count - 1 }.map(\.element)
    }
}
