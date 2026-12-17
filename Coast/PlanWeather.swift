import CoreLocation
import Foundation

struct WeatherHour: Equatable, Sendable {
    let date: Date
    var chance = 0.0
    var millimeters = 0.0
    var celsius = 20.0
    var windMPH = 0.0
    /// Where the wind comes from, in degrees.
    var windFrom = 0.0
    var snow = false

    var isWet: Bool { millimeters >= 0.2 || snow }
    var rainLikely: Bool { chance >= 0.4 || (chance >= 0.3 && millimeters >= 0.2) }
}

struct RideWeather: Equatable, Sendable {
    enum Road: Equatable, Sendable { case dry, wet, rain(Date), ice }
    let road: Road
    /// Rain after arrival, within three hours. It matters for the ride home.
    let later: Date?
    let celsius: Double?
    let windMPH: Double
    let windFrom: Double
    /// The rain during the ride is snow, sleet or freezing rain.
    var snow = false

    static func assess(_ hours: [WeatherHour], from start: Date, to end: Date) -> RideWeather? {
        let hours = hours.sorted { $0.date < $1.date }
        guard let now = hours.last(where: { $0.date <= start }), start.timeIntervalSince(now.date) < 5400 else { return nil }
        func overlaps(_ hour: WeatherHour, _ a: Date, _ b: Date) -> Bool { hour.date < b && hour.date.addingTimeInterval(3600) > a }
        let during = hours.filter { overlaps($0, start, max(end, start.addingTimeInterval(1))) }
        let past = hours.filter { $0.date < now.date }
        let coldest = during.map(\.celsius).min() ?? now.celsius
        let recent = past.filter { $0.date > start.addingTimeInterval(-12 * 3600) }
        let road: Road
        if coldest <= 1, recent.contains(where: \.isWet) || during.contains(where: \.rainLikely) || during.contains(where: \.snow) {
            road = .ice
        } else if let rain = during.first(where: \.rainLikely) {
            road = .rain(max(rain.date, start))
        } else if past.contains(where: { $0.isWet && $0.date > start.addingTimeInterval(-3 * 3600) }) {
            road = .wet
        } else { road = .dry }
        let later = hours.first { $0.date >= end && $0.date < end.addingTimeInterval(3 * 3600) && $0.rainLikely }?.date
        return RideWeather(road: road, later: later, celsius: now.celsius, windMPH: now.windMPH, windFrom: now.windFrom,
                           snow: during.contains { $0.snow && $0.rainLikely })
    }

    /// The "don't skate" banner for a trip starting at `now`. Only for rain, snow or ice during the trip.
    func warning(at now: Date) -> String? {
        switch road {
        case .ice: return "Streets may be icy. Don’t skate. Take transit."
        case .rain(let date):
            let when = date <= now.addingTimeInterval(300) ? "now" : "at " + date.formatted(date: .omitted, time: .shortened)
            return "\(snow ? "Snow" : "Rain") likely \(when). Wet roads are slippery on a board. Consider transit."
        case .wet, .dry: return nil
        }
    }

    func headwind(bearing: Double) -> Double { windMPH * cos((windFrom - bearing) * .pi / 180) }
}

/// Sunrise and sunset from the date and place, so night riding works without a forecast.
enum Daylight {
    static func sun(on date: Date, at spot: Spot) -> (rise: Date, set: Date)? {
        let day = (date.timeIntervalSince1970 / 86400 + 2_440_587.5 - 2_451_545.0 + spot.lon / 360).rounded()
        let noon = day - spot.lon / 360
        let rad = Double.pi / 180
        let anomaly = (357.5291 + 0.98560028 * noon).truncatingRemainder(dividingBy: 360) * rad
        let center = 1.9148 * sin(anomaly) + 0.02 * sin(2 * anomaly) + 0.0003 * sin(3 * anomaly)
        let longitude = (anomaly / rad + center + 282.9372) * rad
        let transit = noon + 0.0053 * sin(anomaly) - 0.0069 * sin(2 * longitude)
        let declination = asin(sin(longitude) * sin(23.4397 * rad))
        let cosine = (sin(-0.833 * rad) - sin(spot.lat * rad) * sin(declination)) / (cos(spot.lat * rad) * cos(declination))
        guard abs(cosine) <= 1 else { return nil }
        let half = acos(cosine) / (2 * .pi)
        func moment(_ value: Double) -> Date { Date(timeIntervalSince1970: (value + 2_451_545.0 - 2_440_587.5) * 86400) }
        return (moment(transit - half), moment(transit + half))
    }

    static func isDark(_ date: Date, at spot: Spot) -> Bool {
        guard let sun = sun(on: date, at: spot) else { return false }
        return date < sun.rise || date > sun.set
    }
}

struct WeatherCredit: Equatable, Sendable {
    let name: String
    let page: URL
}

protocol ForecastSource: Sendable {
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit)
}

/// The National Weather Service. Free, US only, no key. It gets the location rounded to about half a mile.
struct NationalWeather: ForecastSource {
    struct Points: Decodable {
        struct Properties: Decodable { let forecastHourly: URL; let observationStations: URL }
        let properties: Properties
    }
    struct Hourly: Decodable {
        struct Period: Decodable {
            struct Amount: Decodable { let value: Double? }
            let startTime: Date
            let temperature: Double
            let temperatureUnit: String
            let windSpeed: String?
            let windDirection: String?
            let shortForecast: String?
            let probabilityOfPrecipitation: Amount?
        }
        struct Properties: Decodable { let periods: [Period] }
        let properties: Properties
    }
    struct Stations: Decodable {
        struct Feature: Decodable { struct Properties: Decodable { let stationIdentifier: String }; let properties: Properties }
        let features: [Feature]
    }
    struct Observations: Decodable {
        struct Feature: Decodable {
            struct Properties: Decodable {
                struct Amount: Decodable { let value: Double? }
                let timestamp: Date
                let textDescription: String?
                let temperature: Amount?
            }
            let properties: Properties
        }
        let features: [Feature]
    }

    static let host = "api.weather.gov"
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    private static func fetch(_ url: URL?) async throws -> Data {
        guard let url, url.scheme == "https", url.host() == host else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 10)
        // The service asks for a name, and needs nothing personal.
        request.setValue("Coast", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func mentions(_ text: String?, _ words: [String]) -> Bool {
        let text = text?.lowercased() ?? ""
        return words.contains(where: text.contains)
    }
    private static let frozen = ["snow", "sleet", "ice", "icy", "freezing", "wintry"]
    private static let wet = frozen + ["rain", "drizzle", "shower", "storm"]

    static func forecast(_ data: Data) throws -> [WeatherHour] {
        let directions = ["N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"]
        return try decode(Hourly.self, data).properties.periods.prefix(24).map { period in
            let wind = (period.windSpeed ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Double($0) }.max() ?? 0
            let direction = directions.firstIndex(of: period.windDirection ?? "") ?? 0
            return WeatherHour(date: period.startTime, chance: (period.probabilityOfPrecipitation?.value ?? 0) / 100,
                               celsius: period.temperatureUnit == "F" ? (period.temperature - 32) / 1.8 : period.temperature,
                               windMPH: wind, windFrom: Double(direction) * 22.5, snow: mentions(period.shortForecast, frozen))
        }
    }

    /// What already fell, which decides whether streets are wet now.
    static func past(_ data: Data) throws -> [WeatherHour] {
        try decode(Observations.self, data).features.map(\.properties).map { item in
            WeatherHour(date: item.timestamp, millimeters: mentions(item.textDescription, wet) ? 1 : 0,
                        celsius: item.temperature?.value ?? 10, snow: mentions(item.textDescription, frozen))
        }
    }

    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
        let place = String(format: "%.2f,%.2f", spot.lat, spot.lon)
        let points = try await Self.decode(Points.self, Self.fetch(URL(string: "https://\(Self.host)/points/\(place)"))).properties
        async let past = try? observed(points.observationStations)
        let next = try await Self.forecast(Self.fetch(points.forecastHourly))
        guard let first = next.first else { throw URLError(.cannotParseResponse) }
        // Observations can overlap the first forecast hour. Keep the forecast for that hour.
        let before = (await past ?? []).filter { $0.date < first.date }
        return (before + next, WeatherCredit(name: "National Weather Service", page: URL(string: "https://www.weather.gov")!))
    }

    private func observed(_ list: URL) async throws -> [WeatherHour] {
        guard let id = try await Self.decode(Stations.self, Self.fetch(list)).features.first?.properties.stationIdentifier,
              id.allSatisfy({ $0.isLetter || $0.isNumber }) else { return [] }
        return try await Self.past(Self.fetch(URL(string: "https://\(Self.host)/stations/\(id)/observations?limit=12")))
    }
}

/// The National Weather Service, the only forecast Coast uses. Coast has no WeatherKit capability, so it
/// never asks Apple Weather. Tries each source in order and keeps one answer for 15 minutes. Plan and Board
/// share `shared`, so Board can reuse the forecast Plan already fetched.
actor BestForecast: ForecastSource {
    static let shared = BestForecast()
    /// A slow service shouldn't hold up a plan. Routes are limited to 15 seconds; weather gets less.
    static let deadline: Duration = .seconds(8)
    private let sources: [any ForecastSource]
    private let deadline: Duration
    private var saved: (spot: Spot, date: Date, value: ([WeatherHour], WeatherCredit))?

    init(_ sources: [any ForecastSource] = [NationalWeather()], deadline: Duration = BestForecast.deadline) {
        self.sources = sources
        self.deadline = deadline
    }

    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
        if let saved, saved.spot.miles(to: spot) < 2, abs(date.timeIntervalSince(saved.date)) < 900 { return saved.value }
        for source in sources {
            do {
                let value = try await Self.limited(deadline) { try await source.hours(at: spot, around: date) }
                saved = (spot, date, value)
                return value
            } catch {
                try Task.checkCancellation()
            }
        }
        throw URLError(.resourceUnavailable)
    }

    /// The last forecast fetched, if it's no older than `age` and, when `near` is known, within 2 miles of it. Never fetches.
    func recent(at now: Date, near spot: Spot? = nil, within age: TimeInterval = 3600) -> [WeatherHour]? {
        guard let saved, now.timeIntervalSince(saved.date) < age, now >= saved.date.addingTimeInterval(-60),
              spot.map({ saved.spot.miles(to: $0) < 2 }) ?? true else { return nil }
        return saved.value.0
    }

    private static func limited<T: Sendable>(_ deadline: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: work)
            group.addTask { try await Task.sleep(for: deadline); throw URLError(.timedOut) }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

/// The inline note Board shows once a ride has started. It never blocks the ride and never asks for anything.
/// It needs a recent location fix that Core Location already has: then it reuses Plan's forecast if that was
/// for somewhere near the fix, or makes one forecast request there. No fix, no note. No polling and no
/// background work.
enum StartWeather {
    struct Note: Equatable, Sendable {
        let text: String
        let symbol: String
    }

    /// A cached fix older than this may be from somewhere the rider left. Apple: check the fix's timestamp.
    static let oldestFix: TimeInterval = 15 * 60
    /// Worse than this, a cached fix could be a cell tower miles away.
    static let worstAccuracy = 1000.0

    /// Rain or snow likely within the hour, or icy streets.
    static func note(_ hours: [WeatherHour], at now: Date) -> Note? {
        guard let weather = RideWeather.assess(hours, from: now, to: now.addingTimeInterval(3600)) else { return nil }
        switch weather.road {
        case .ice: return Note(text: "Streets may be icy.", symbol: "snowflake")
        case .rain: return weather.snow ? Note(text: "Snow likely within the hour.", symbol: "cloud.snow.fill")
            : Note(text: "Rain likely within the hour.", symbol: "cloud.rain.fill")
        case .wet, .dry: return nil
        }
    }

    /// Where the rider is, from a fix that is recent and accurate enough. Nil otherwise.
    static func spot(_ fix: TripFix?, at now: Date) -> Spot? {
        guard let fix, (0...worstAccuracy).contains(fix.accuracy), now.timeIntervalSince(fix.time) < oldestFix,
              fix.time <= now.addingTimeInterval(60) else { return nil }
        return fix.spot
    }

    /// The note for Core Location's cached fix.
    @MainActor
    static func check(fetch: Bool, forecast: BestForecast = .shared, at now: Date = .now) async -> Note? {
        await check(fetch: fetch, forecast: forecast, at: now, fix: lastKnownFix())
    }

    /// Plan's forecast is reused only when the fix places it nearby.
    static func check(fetch: Bool, forecast: BestForecast, at now: Date, fix: TripFix?) async -> Note? {
        guard let spot = spot(fix, at: now) else { return nil }
        if let hours = await forecast.recent(at: now, near: spot) { return note(hours, at: now) }
        guard fetch, let hours = try? await forecast.hours(at: spot, around: now).0 else { return nil }
        return note(hours, at: now)
    }

    /// Core Location's cached fix. Reading it doesn't start location services or ask for permission.
    @MainActor
    private static func lastKnownFix() -> TripFix? {
        let manager = CLLocationManager()
        guard [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus), let fix = manager.location else { return nil }
        return TripFix(fix)
    }
}

/// Board's rain check waits for the ride it was asked for. A start that fails, or never begins, checks nothing.
struct StartWeatherGate: Equatable {
    private(set) var waiting = false

    /// The rider tapped Start ride.
    mutating func requested() { waiting = true }

    /// Call after the tap and whenever the session's ride or pending start changes. Returns the ride to check
    /// the weather for, once, when it has started.
    mutating func update(ride: UUID?, awaiting: Bool) -> UUID? {
        guard waiting else { return nil }
        if let ride { waiting = false; return ride }
        if !awaiting { waiting = false }
        return nil
    }
}
