import Foundation

enum WatchMetric: String, Codable, CaseIterable, Sendable {
    case speed, odometer, trip, ride, battery, range, mode

    var title: String {
        switch self {
        case .speed: "Board speed"
        case .ride: "This ride"
        case .range: "Est. range"
        case .odometer: "Stock odometer"
        default: rawValue.capitalized
        }
    }

    var icon: String {
        switch self {
        case .speed: "speedometer"
        case .odometer: "gauge.with.dots.needle.67percent"
        case .trip: "flag.checkered"
        case .ride: "figure.skateboarding"
        case .battery: "battery.75percent"
        case .range: "location.north.fill"
        case .mode: "dial.medium"
        }
    }
}

enum WatchAccent: String, Codable, CaseIterable, Sendable {
    case orange, mint, blue, white
}

enum WatchPage: String, Codable, CaseIterable, Sendable {
    case board, gps, dashboard, ride
    var title: String {
        switch self {
        case .board: "Board speed"
        case .gps: "iPhone GPS"
        case .dashboard: "Dashboard"
        case .ride: "Ride"
        }
    }

    var icon: String {
        switch self {
        case .board: "speedometer"
        case .gps: "location.fill"
        case .dashboard: "square.grid.2x2.fill"
        case .ride: "figure.skateboarding"
        }
    }
}

/// What the round and corner complications lead with.
enum WatchComplicationFocus: String, Codable, CaseIterable, Sendable {
    case battery, range, odometer
    var title: String {
        switch self {
        case .battery: "Battery"
        case .range: "Est. range"
        case .odometer: "Stock odometer"
        }
    }
}

struct WatchDashboard: Codable, Equatable, Sendable {
    // Optional so older saved dashboards and ride histories decode unchanged.
    /// Older Watch apps know only board, gps and dashboard here, and drop the whole packet on
    /// any other value. The Ride page is stored in `opensOnRide` instead.
    var firstPage: WatchPage?
    /// Added for the Ride page, which older Watch apps ignore.
    var opensOnRide: Bool?
    var openingPage: WatchPage {
        get { opensOnRide == true || firstPage == .ride ? .ride : (firstPage ?? .board) }
        set {
            opensOnRide = newValue == .ride ? true : nil
            firstPage = newValue == .board || newValue == .ride ? nil : newValue
        }
    }
    var main = WatchMetric.speed
    var left = WatchMetric.battery
    var right = WatchMetric.odometer
    var mainIcon: String?
    var leftIcon: String?
    var rightIcon: String?
    var accent = WatchAccent.orange
    var showIcons = true
    var showSetup = true
    // Added later. Optional fields keep older saved dashboards decoding, and
    // default values are stored as nil so a reset dashboard still equals WatchDashboard().
    var pageOrder: [WatchPage]?
    var autoStart: Bool?
    var healthSaving: Bool?
    var heartRateShown: Bool?
    var complicationFocus: WatchComplicationFocus?
    /// Added in build 20. Nil is On, so dashboards saved before it decode as On.
    var tripWorkouts: Bool?

    static let defaultPages: [WatchPage] = [.ride, .board, .gps, .dashboard]

    /// Pages in watch order. The Ride page always stays so a ride can be started and ended.
    var pages: [WatchPage] {
        get { Self.normalized(pageOrder) }
        set {
            let pages = Self.normalized(newValue)
            pageOrder = pages == Self.defaultPages ? nil : pages
        }
    }

    /// The opening page, or the first reading page when the chosen one is hidden.
    var startPage: WatchPage {
        let pages = pages
        if pages.contains(openingPage) { return openingPage }
        return pages.first { $0 != .ride } ?? .ride
    }

    var startsWithPhoneRide: Bool {
        get { autoStart ?? false }
        set { autoStart = newValue ? true : nil }
    }

    var savesToHealth: Bool {
        get { healthSaving ?? true }
        set { healthSaving = newValue ? nil : false }
    }

    var showsHeartRate: Bool {
        get { heartRateShown ?? true }
        set { heartRateShown = newValue ? nil : false }
    }

    /// "Track trips as Watch workouts". On by default.
    var tracksTrips: Bool {
        get { tripWorkouts ?? true }
        set { tripWorkouts = newValue ? nil : false }
    }

    var complication: WatchComplicationFocus {
        get { complicationFocus ?? .battery }
        set { complicationFocus = newValue == .battery ? nil : newValue }
    }

    /// Encodes only values an older Watch app can decode in `firstPage`, whatever was decoded.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let opening = openingPage
        try container.encodeIfPresent(opening == .board || opening == .ride ? nil : opening, forKey: .firstPage)
        try container.encodeIfPresent(opening == .ride ? true : nil, forKey: .opensOnRide)
        try container.encode(main, forKey: .main)
        try container.encode(left, forKey: .left)
        try container.encode(right, forKey: .right)
        try container.encodeIfPresent(mainIcon, forKey: .mainIcon)
        try container.encodeIfPresent(leftIcon, forKey: .leftIcon)
        try container.encodeIfPresent(rightIcon, forKey: .rightIcon)
        try container.encode(accent, forKey: .accent)
        try container.encode(showIcons, forKey: .showIcons)
        try container.encode(showSetup, forKey: .showSetup)
        try container.encodeIfPresent(pageOrder, forKey: .pageOrder)
        try container.encodeIfPresent(autoStart, forKey: .autoStart)
        try container.encodeIfPresent(healthSaving, forKey: .healthSaving)
        try container.encodeIfPresent(heartRateShown, forKey: .heartRateShown)
        try container.encodeIfPresent(complicationFocus, forKey: .complicationFocus)
        try container.encodeIfPresent(tripWorkouts, forKey: .tripWorkouts)
    }

    static func normalized(_ order: [WatchPage]?) -> [WatchPage] {
        guard let order, !order.isEmpty else { return defaultPages }
        var seen = Set<WatchPage>()
        var pages = order.filter { seen.insert($0).inserted }
        if !pages.contains(.ride) { pages.append(.ride) }
        return pages
    }
}

extension WatchMetric {
    /// Slow-changing readings may be shown as last known with their age. Speed never is.
    var keepsLastKnown: Bool { self != .speed && self != .ride }
}

struct WatchReading: Codable, Equatable, Sendable {
    let value: String
    let unit: String
    let validUntil: Date
    static let missing = WatchReading(value: "—", unit: "", validUntil: .distantPast)
}

/// Only formatted instrument readings cross the device boundary. No board identifiers,
/// coordinates, command fields or historical rides are part of this message.
struct WatchPacket: Codable, Equatable, Sendable {
    static let refresh = Data("coast.refresh".utf8)

    static func reply(to request: Data, latest: Self?) throws -> Data {
        guard request == refresh, let latest else { return Data() }
        return try JSONEncoder().encode(latest)
    }

    func refreshKey(visible: Bool) -> Date? {
        visible && connected ? sentAt : nil
    }

    let sentAt: Date
    let connected: Bool
    let recording: Bool
    let dashboard: WatchDashboard
    let setup: String
    let readings: [WatchMetric: WatchReading]

    // Keep the existing metric keys compatible with a companion that updates later.
    var gpsSpeed: WatchReading?
    var gpsAccuracy: String?
    var gpsHint: String?
    /// Start of the iPhone's recorded ride, even while the board link is briefly down.
    /// Lets the watch end its workout only when the phone has actually finished the ride.
    var rideStart: Date?
    /// Why the iPhone gave up on the Watch's ride request, for about a minute after.
    var rideNotice: String?
    /// The rider's low-battery level from iPhone. Optional so an older counterpart still decodes;
    /// without it the Watch uses `defaultReserve`.
    var reserve: Int?

    static let defaultReserve = 15

    /// True after Forget board, so the Watch drops the old board's last readings. Older Watches ignore it.
    var noBoard: Bool?
    /// The recording ride's own Watch workout choice: false for a ride the guide started on a trip whose workouts are
    /// off, in every packet for that ride. Nil for a ride the rider started.
    var rideWorkout: Bool?

    /// Sent recently enough to act on, whether or not the board is connected.
    func isRecent(at time: Date) -> Bool {
        time >= sentAt.addingTimeInterval(-5) && time < expiresAt
    }

    /// The last value the phone reported, for slow metrics only, with no freshness check.
    /// Callers must label it with `sentAt` as its age.
    func lastKnown(_ metric: WatchMetric) -> WatchReading? {
        guard connected, metric.keepsLastKnown, let sample = readings[metric], sample.value != "—" else { return nil }
        return sample
    }

    func liveGPS(at time: Date) -> WatchReading {
        guard recording, isFresh(at: time), let gpsSpeed, time < gpsSpeed.validUntil else { return .missing }
        return gpsSpeed
    }

    var expiresAt: Date { sentAt.addingTimeInterval(8) }
    var expirations: [Date] {
        let dates = readings.values.map(\.validUntil) + [gpsSpeed?.validUntil].compactMap { $0 }
        return Array(Set([expiresAt] + dates.filter { $0 > sentAt && $0 < expiresAt })).sorted()
    }

    func isFresh(at time: Date) -> Bool {
        connected && time >= sentAt && time < expiresAt
    }

    func reading(_ metric: WatchMetric, at time: Date) -> WatchReading {
        guard isFresh(at: time), let sample = readings[metric], time < sample.validUntil else { return .missing }
        return sample
    }
}

#if os(iOS)
extension Setup {
    var watchLabel: String { "\(diameter) mm · \(teeth)T" }
}

extension Preferences {
    func locationReading(_ sample: GPSSpeed) -> WatchReading {
        WatchReading(value: number(sample.mph), unit: speedUnit, validUntil: sample.expiresAt)
    }

    func uncertainty(_ sample: GPSSpeed) -> String {
        "±" + number(sample.accuracyMPH) + " " + speedUnit
    }

    var watchLayout: WatchDashboard {
        get { watchDashboard ?? WatchDashboard() }
        set { watchDashboard = newValue }
    }
}

extension BoardSession {
    var ridingSetup: Setup { active?.setup ?? prefs.setup }

    var gpsHint: String {
        if !prefs.useGPS { return "Enable GPS in Garage" }
        if active == nil { return "Start a ride on iPhone" }
        if gps.status == "Recording" { return "Waiting for a fix" }
        return gps.status
    }

    func correctedSpeed(at time: Date) -> Double? {
        guard ridingSetup.valid else { return nil }
        if !demo {
            guard let date = board.dates[.speed], (0..<3).contains(time.timeIntervalSince(date)) else { return nil }
        }
        return board.stockMPH.map { abs($0) * ridingSetup.factor }
    }

    func watchPacket(at now: Date) -> WatchPacket {
        let layout = prefs.watchLayout
        let online = state == .live && needsClock && board.model != nil
        var readings: [WatchMetric: WatchReading] = [:]
        if online {
            func add(_ metric: WatchMetric, _ value: String, _ unit: String, _ fields: [Field], _ age: Double) {
                guard value != "—", let date = fields.compactMap({ board.dates[$0] }).min(),
                      fields.allSatisfy({ board.values[$0] != nil && board.fresh($0, at: now, seconds: age) }) else { return }
                readings[metric] = WatchReading(value: value, unit: unit, validUntil: date.addingTimeInterval(age))
            }
            // The Watch keeps a reading as long as the iPhone does. Parked, the odometer is read
            // about every 30 s, so a riding-length window would blank it between reads.
            let limits = Snapshot.telemetryLimits(parked: active == nil)
            let odometer = limits[.odometer] ?? 10
            add(.speed, prefs.number(correctedSpeed(at: now)), prefs.speedUnit, [.speed], 3)
            add(.battery, board.byte(.battery).map(String.init) ?? "—", "%", [.battery], limits[.battery] ?? 35)
            add(.mode, board.modeName ?? "—", "", [.mode, .modeCount], limits[.mode] ?? 35)
            let mileage = currentMileage
            add(.odometer, prefs.number(mileage?.total), prefs.unit, [.odometer], odometer)
            add(.trip, prefs.number(mileage?.shownTrip(on: prefs.setup)?.miles), prefs.unit, [.odometer], odometer)
            add(.ride, prefs.number(active?.miles), prefs.unit, [.odometer], odometer)
            // Complications show range whatever the dashboard layout is.
            add(.range, prefs.number(rangeEstimate?.miles), prefs.unit, [.battery, .mode, .modeCount], limits[.battery] ?? 35)
        }
        let location = online && active != nil && prefs.useGPS ? gps.liveSpeed(at: now) : nil
        return WatchPacket(sentAt: now, connected: online, recording: online && active != nil,
                           dashboard: layout, setup: ridingSetup.watchLabel, readings: readings,
                           gpsSpeed: location.map(prefs.locationReading), gpsAccuracy: location.map(prefs.uncertainty),
                           gpsHint: online ? gpsHint : nil, rideStart: active?.start,
                           rideNotice: watchRideNotice(at: now), reserve: prefs.reserve,
                           noBoard: savedID == nil && !demo ? true : nil)
    }
}
#endif
