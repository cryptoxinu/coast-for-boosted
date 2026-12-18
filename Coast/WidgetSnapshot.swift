import Foundation

/// The last readings the iPhone app received, for the widget extension. No board or battery
/// identifiers, location or command fields are part of this file.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    struct Sample<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
        var value: Value
        var date: Date
    }

    struct RideSummary: Codable, Equatable, Identifiable, Sendable {
        var start: Date
        var end: Date
        var miles: Double
        var spent: Int
        var interrupted: Bool
        var id: Date { start }
        var minutes: Int { Int((max(0, end.timeIntervalSince(start)) / 60).rounded()) }
    }

    enum Status: Equatable {
        case empty, riding, charging, recent, old
    }

    /// How long a ride may be called ongoing after its last reading.
    static let liveWindow: TimeInterval = 5 * 60
    static let chargingWindow: TimeInterval = 30 * 60
    /// Battery at rest changes slowly, so dim only once the reading is from another part of the day.
    static let oldAfter: TimeInterval = 6 * 3600
    /// Other readings must be about as recent as the charge shown above them.
    static let companionWindow: TimeInterval = 10 * 60
    static let rideLimit = 7

    /// The name before any board is detected.
    static let unnamed = "Boosted board"

    var name = unnamed
    var setup = ""
    /// The model's picture stem, for example "mini-x". Nil in files from older versions.
    var art: String?
    var metric = false
    var reserve = 15
    var connected = false
    var recording = false
    var battery: Sample<Int>?
    var charging: Sample<Bool>?
    var range: Sample<Double>?
    var odometer: Sample<Double>?
    var mode: Sample<String>?
    var lights: Sample<Bool>?
    var rides: [RideSummary] = []

    var asOf: Date? { battery?.date ?? odometer?.date }
    var shortName: String {
        name.hasPrefix("Boosted ") && name != Self.unnamed ? String(name.dropFirst("Boosted ".count)) : name
    }

    func current<Value>(_ sample: Sample<Value>?) -> Value? {
        guard let sample, let asOf, sample.date >= asOf.addingTimeInterval(-Self.companionWindow) else { return nil }
        return sample.value
    }

    func age(at time: Date) -> TimeInterval? { asOf.map { max(0, time.timeIntervalSince($0)) } }

    func isCharging(at time: Date) -> Bool {
        guard current(charging) == true, let age = age(at: time) else { return false }
        return age < Self.chargingWindow
    }

    func status(at time: Date) -> Status {
        guard let age = age(at: time) else { return .empty }
        // Coast drops the link soon after it leaves the screen, so only a ride counts as ongoing.
        if connected, recording, age < Self.liveWindow { return .riding }
        if isCharging(at: time) { return .charging }
        return age < Self.oldAfter ? .recent : .old
    }

    var belowReserve: Bool { battery.map { $0.value <= reserve } ?? false }
}

// MARK: - Text

extension WidgetSnapshot {
    var unit: String { metric ? "km" : "mi" }

    /// Matches Preferences.number, which the extension doesn't compile.
    func distance(_ miles: Double?) -> String {
        guard let miles else { return "—" }
        return (miles * (metric ? 1.609344 : 1)).formatted(.number.precision(.fractionLength(1)))
    }

    func ageText(at time: Date) -> String {
        guard let asOf, let age = age(at: time) else { return "No reading yet" }
        switch age {
        case ..<300: return "Just now"
        case ..<3600: return "\(Int(age / 300) * 5) min ago"
        case ..<86400: return "\(Int(age / 3600)) hr ago"
        case ..<(7 * 86400):
            let days = Int(age / 86400)
            return days == 1 ? "1 day ago" : "\(days) days ago"
        default: return asOf.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    /// For the circular Lock Screen widget, which fits about four characters.
    func shortAge(at time: Date) -> String {
        guard let age = age(at: time) else { return "—" }
        switch age {
        case ..<300: return "now"
        case ..<3600: return "\(Int(age / 300) * 5)m"
        case ..<86400: return "\(Int(age / 3600))h"
        default: return "\(min(99, Int(age / 86400)))d"
        }
    }

    func statusText(at time: Date) -> String {
        let age = ageText(at: time)
        switch status(at: time) {
        case .empty: return "Connect in Coast"
        case .riding: return "Riding · \(age)"
        case .charging: return "Charging · \(age)"
        case .recent, .old: return age
        }
    }

    /// Moments when the age text or status changes. Text is computed per entry, so these cost no reloads.
    func changes(after now: Date) -> [Date] {
        guard let asOf else { return [] }
        let steps = (1..<12).map { Double($0) * 300 } + (1..<24).map { Double($0) * 3600 }
            + (1...7).map { Double($0) * 86400 }
        return steps.map(asOf.addingTimeInterval).filter { $0 > now }
    }
}

// MARK: - Metrics

enum WidgetMetric: String, Codable, CaseIterable, Sendable {
    case range, odometer, mode, lights, lastRide, setup

    var title: String {
        switch self {
        case .range: "Range"
        case .odometer: "Stock odometer"
        case .mode: "Mode"
        case .lights: "Beams"
        case .lastRide: "Last ride"
        case .setup: "Wheels"
        }
    }

    var icon: String {
        switch self {
        case .range: "location.north.fill"
        case .odometer: "gauge.with.dots.needle.67percent"
        case .mode: "dial.medium"
        case .lights: "headlight.low.beam.fill"
        case .lastRide: "flag.checkered"
        case .setup: "circle.circle"
        }
    }

    var route: CoastRoute {
        switch self {
        case .lights: .beams
        case .lastRide: .rides
        default: .board
        }
    }

    func value(_ snapshot: WidgetSnapshot) -> (text: String, unit: String) {
        func miles(_ value: Double?) -> (String, String) {
            (snapshot.distance(value), value == nil ? "" : snapshot.unit)
        }
        switch self {
        case .range: return miles(snapshot.current(snapshot.range))
        case .odometer: return miles(snapshot.current(snapshot.odometer))
        case .mode: return (snapshot.current(snapshot.mode) ?? "—", "")
        case .lights: return (snapshot.current(snapshot.lights).map { $0 ? "On" : "Off" } ?? "—", "")
        case .lastRide: return miles(snapshot.rides.first?.miles)
        case .setup: return (snapshot.setup.isEmpty ? "—" : snapshot.setup, "")
        }
    }

    func text(_ snapshot: WidgetSnapshot) -> String {
        let value = value(snapshot)
        return value.unit.isEmpty ? value.text : value.text + " " + value.unit
    }
}

// MARK: - Links

/// Widgets open a screen. They never carry a command or a parameter.
enum CoastRoute: String, CaseIterable, Sendable {
    case board, rides, beams, trip

    var url: URL { URL(string: "coast://" + rawValue)! }

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "coast", let host = parts.host?.lowercased(),
              ["", "/"].contains(parts.path), parts.query == nil, parts.fragment == nil,
              parts.user == nil, parts.port == nil else { return nil }
        self.init(rawValue: host)
    }
}

// MARK: - Storage

struct WidgetStore: Sendable {
    static let group = "group.org.example.coast"
    static let kind = "CoastBoard"
    static let shared = WidgetStore(url: FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: group)?.appending(path: "widget.json"))

    /// Nil when the app group isn't provisioned.
    let url: URL?

    func read() -> WidgetSnapshot? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    func write(_ snapshot: WidgetSnapshot) throws {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        // Lock Screen widgets read this while the phone is locked.
        try JSONEncoder().encode(snapshot)
            .write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
