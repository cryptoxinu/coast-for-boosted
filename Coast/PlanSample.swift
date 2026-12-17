import Foundation

extension TripPlanner {
    /// The planner the Plan tab starts with. Debug launch arguments keep UI tests and screenshots off the network:
    /// `-plan-sample` uses fixed routes and weather and plans the sample trip (`-plan-rain` adds rain), `-plan-offline`
    /// then takes the routes and weather away, `-plan-live-sample` adds made-up train times, and `-plan-clock HH:MM`
    /// starts the planner's clock at that New York time today, so schedule-based tests pass at any hour.
    @MainActor static var forLaunch: TripPlanner {
        #if DEBUG
        forArguments(ProcessInfo.processInfo.arguments)
        #else
        TripPlanner()
        #endif
    }

    #if DEBUG
    static func forArguments(_ arguments: [String], now: Date = .now) -> TripPlanner {
        var planner = TripPlanner()
        if arguments.contains("-plan-sample") {
            planner = TripPlanner(routes: SampleRoutes(), forecast: SampleForecast(rain: arguments.contains("-plan-rain")), live: NoLiveTimes())
        }
        // Applied after the sample, so the two together give the sample trip with no routes or weather.
        if arguments.contains("-plan-offline") {
            planner.routes = OfflineRoutes()
            planner.forecast = NoForecast()
            planner.live = NoLiveTimes()
        }
        if arguments.contains("-plan-live-sample") { planner.live = SampleLiveTimes() }
        if let flag = arguments.firstIndex(of: "-plan-clock"), arguments.indices.contains(flag + 1),
           let pinned = pinnedTime(arguments[flag + 1], today: now) {
            let offset = pinned.timeIntervalSince(now)
            planner.now = { Date.now.addingTimeInterval(offset) }
        }
        return planner
    }

    /// "HH:MM" today in New York, the timetable's time zone.
    static func pinnedTime(_ text: String, today: Date) -> Date? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: today)
    }
    #endif
}

#if DEBUG
/// Domino Park over the Williamsburg Bridge, up First Avenue and across to Bryant Park. Other legs go straight.
private struct SampleRoutes: RouteSource {
    private static let bridgeRoute = [
        Spot(lat: 40.7146, lon: -73.9681), Spot(lat: 40.7106, lon: -73.9622), Spot(lat: 40.7105, lon: -73.9635),
        Spot(lat: 40.7148, lon: -73.9759), Spot(lat: 40.7180, lon: -73.9868), Spot(lat: 40.7190, lon: -73.9905),
        Spot(lat: 40.7223, lon: -73.9890), Spot(lat: 40.7316, lon: -73.9822), Spot(lat: 40.7444, lon: -73.9729),
        Spot(lat: 40.7473, lon: -73.9707), Spot(lat: 40.7524, lon: -73.9862), Spot(lat: 40.7536, lon: -73.9832)
    ]

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
        let path = from.miles(to: Self.bridgeRoute[0]) < 0.2 && to.miles(to: Self.bridgeRoute.last!) < 0.2 ? Self.bridgeRoute : [from, to]
        return [PlannedRoute(path: path, miles: Spot.length(path) / 1609.344, notices: [])]
    }

    func transitMinutes(from: Spot, to: Spot) async throws -> Double { 34 }
}

private struct SampleForecast: ForecastSource {
    let rain: Bool
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
        let hours = (-6...6).map { offset in
            WeatherHour(date: date.addingTimeInterval(Double(offset) * 3600 - 60), chance: rain && offset >= 0 ? 0.7 : 0, celsius: 4,
                        windMPH: 6, windFrom: 315)
        }
        return (hours, WeatherCredit(name: "National Weather Service", page: URL(string: "https://www.weather.gov")!))
    }
}
#endif
