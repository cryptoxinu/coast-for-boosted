import Foundation

extension TripPlanner {
    /// The planner the Plan tab starts with. Debug launch arguments keep UI tests and screenshots off the network:
    /// `-plan-sample` uses fixed routes and weather and plans the sample trip (`-plan-rain` adds rain, `-plan-short` plans
    /// a few blocks instead), `-plan-offline`
    /// then takes the routes and weather away, `-plan-live-sample` adds made-up train times, and `-plan-clock HH:MM`
    /// starts the planner's clock at that New York time today, so schedule-based tests pass at any hour.
    @MainActor static var forLaunch: TripPlanner {
        #if DEBUG
        forArguments(ProcessInfo.processInfo.arguments)
        #else
        var planner = TripPlanner()
        planner.timetables = TripPlanner.refreshTimetable
        return planner
        #endif
    }

    #if DEBUG
    static func forArguments(_ arguments: [String], now: Date = .now) -> TripPlanner {
        var planner = TripPlanner()
        planner.timetables = TripPlanner.refreshTimetable
        if arguments.contains("-plan-sample") {
            planner = TripPlanner(routes: SampleRoutes(),
                                  forecast: SampleForecast(rain: arguments.contains("-plan-rain")), live: NoLiveTimes())

        }
        // Applied after the sample, so the two together give the sample trip with no routes or weather.
        if arguments.contains("-plan-offline") {
            planner.timetables = { false }
            planner.routes = OfflineRoutes()
            planner.forecast = NoForecast()
            planner.live = NoLiveTimes()
        }
        if arguments.contains("-plan-live-sample") {
            planner.live = SampleLiveTimes()
            planner.timetables = { false }
        }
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
/// Domino Park over the Williamsburg Bridge, then Apple's quickest way up Delancey, the Bowery and Third Avenue, and
/// a calmer one up First Avenue's protected lane. Other legs go straight.
private struct SampleRoutes: RouteSource {
    private static let quickRoute = [
        Spot(lat: 40.7146, lon: -73.9681), Spot(lat: 40.7106, lon: -73.9622), Spot(lat: 40.7105, lon: -73.9635),
        Spot(lat: 40.7148, lon: -73.9759), Spot(lat: 40.71811, lon: -73.98652), Spot(lat: 40.71924, lon: -73.99021),
        Spot(lat: 40.72023, lon: -73.99401), Spot(lat: 40.72705, lon: -73.99163), Spot(lat: 40.72956, lon: -73.98993),
        Spot(lat: 40.7504, lon: -73.9747), Spot(lat: 40.7536, lon: -73.9832)
    ]
    private static let bridgeRoute = [
        Spot(lat: 40.7146, lon: -73.9681), Spot(lat: 40.7106, lon: -73.9622), Spot(lat: 40.7105, lon: -73.9635),
        Spot(lat: 40.7148, lon: -73.9759), Spot(lat: 40.7180, lon: -73.9868), Spot(lat: 40.7190, lon: -73.9905),
        Spot(lat: 40.7223, lon: -73.9890), Spot(lat: 40.7316, lon: -73.9822), Spot(lat: 40.7444, lon: -73.9729),
        Spot(lat: 40.7473, lon: -73.9707), Spot(lat: 40.7524, lon: -73.9862), Spot(lat: 40.7536, lon: -73.9832)
    ]

    /// The street each piece of the path is on, in order.
    private static let quickStreets = ["Bedford Ave", "S 5th St", "Williamsburg Bridge", "Delancey St", "Delancey St", "Delancey St",
                                       "Bowery", "3rd Ave", "3rd Ave", "E 42nd St"]
    private static let bridgeStreets = ["Bedford Ave", "S 5th St", "Williamsburg Bridge", "Delancey St", "Delancey St", "Allen St",
                                        "1st Ave", "1st Ave", "1st Ave", "E 41st St", "5th Ave"]

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
        let sketches = from.miles(to: Self.bridgeRoute[0]) < 0.2 && to.miles(to: Self.bridgeRoute.last!) < 0.2 && !walking
            ? [(Self.quickRoute, Self.quickStreets), (Self.bridgeRoute, Self.bridgeStreets)] : [([from, to], [""])]
        return sketches.map { path, streets in
            let route = FrozenRoute.sketch(path, streets: streets, mode: walking ? .walking : .cycling)
            return PlannedRoute(path: path, miles: route.miles, notices: [], walking: walking, frozen: route)
        }
    }

    func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date { leaving.addingTimeInterval(34 * 60) }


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

extension FrozenRoute {
    /// Apple-style steps for a sample path: one per street, turning left or right by the line's own bearing.
    static func sketch(_ path: [Spot], streets: [String], mode: Mode) -> FrozenRoute {
        var steps: [FrozenStep] = [], piece = [path[0]], instruction = ""
        for index in 1..<path.count {
            piece.append(path[index])
            let next = streets.indices.contains(index) ? streets[index] : nil
            guard next != streets[index - 1] else { continue }
            steps.append(FrozenStep(instructions: instruction, notice: nil, meters: Spot.length(piece), path: piece))
            piece = [path[index]]
            if let next {
                let before = path[index - 1].bearing(to: path[index]), after = path[index].bearing(to: path[index + 1])
                let turn = (after - before + 540).truncatingRemainder(dividingBy: 360) - 180
                instruction = abs(turn) < 30 ? "Continue onto \(next)" : "Turn \(turn < 0 ? "left" : "right") onto \(next)"
            }
        }
        steps.append(FrozenStep(instructions: "Arrive at the destination", notice: nil, meters: 0, path: [path[path.count - 1]]))
        return FrozenRoute(path: path, steps: steps, mode: mode, meters: Spot.length(path), notices: [])
    }
}
#endif
