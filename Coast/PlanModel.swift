import CoreLocation
import MapKit
import Observation

struct PlanPlace: Equatable, Sendable {
    let name: String
    let spot: Spot
    var isHere = false
}

struct PlannedRoute: Equatable, Sendable {
    let path: [Spot]
    let miles: Double
    let notices: [String]
    /// Apple had no cycling route, so this is its walking path. It says nothing about bike lanes.
    var walking = false
    /// Apple's route with its turns, kept so the leg follows the exact route the rider accepts.
    var frozen: FrozenRoute?
}

enum PlanFailure: Error, Equatable {
    case offline, noRoute, busy, timeout

    init(_ error: any Error) {
        if let failure = error as? PlanFailure { self = failure; return }
        switch (error as? MKError)?.code {
        case .loadingThrottled: self = .busy
        case .directionsNotFound, .placemarkNotFound: self = .noRoute
        default: self = .offline
        }
    }

    var message: String {
        switch self {
        case .offline: "Can’t reach Apple Maps. Check your connection."
        case .noRoute: "No route found."
        case .busy: "Apple Maps is busy. Try again in a few minutes."
        case .timeout: "Apple Maps took too long. Try again."
        }
    }
}

protocol RouteSource: Sendable {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute]
    /// Routes already fetched between the same points, which cost Apple nothing. Nil when there are none.
    func saved(from: Spot, to: Spot, walking: Bool) async -> [PlannedRoute]?
    /// When Apple's transit directions arrive, leaving at `leaving`. Only the time: MapKit gives no transit steps.
    func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date

}

extension RouteSource {
    func saved(from: Spot, to: Spot, walking: Bool) async -> [PlannedRoute]? { nil }
    /// Sources that never give Apple's transit time, as in most tests and offline.
    func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date { throw PlanFailure.noRoute }
}

/// Remembers routes between the same two points, so a new plan doesn't repeat requests. Apple limits them.
private actor RouteMemory {
    private struct Key: Hashable { let from: Spot; let to: Spot; let walking: Bool }
    private var saved: [Key: [PlannedRoute]] = [:]
    func get(_ from: Spot, _ to: Spot, _ walking: Bool) -> [PlannedRoute]? { saved[Key(from: from, to: to, walking: walking)] }
    func set(_ from: Spot, _ to: Spot, _ walking: Bool, _ routes: [PlannedRoute]) {
        if saved.count > 200 { saved = [:] }
        saved[Key(from: from, to: to, walking: walking)] = routes
    }
}

/// Apple Maps routes. Cycling directions are the closest match to how a board travels.
struct AppleRoutes: RouteSource {
    private let memory = RouteMemory()
    static func request(_ from: Spot, _ to: Spot, _ type: MKDirectionsTransportType) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = item(from)
        request.destination = item(to)
        request.transportType = type
        return request
    }
    private static func item(_ spot: Spot) -> MKMapItem {
        MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: spot.lat, longitude: spot.lon)))
    }

    func saved(from: Spot, to: Spot, walking: Bool) async -> [PlannedRoute]? { await memory.get(from, to, walking) }

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
        if let saved = await memory.get(from, to, walking) { return saved }
        let found = try await load(from, to, walking)
        await memory.set(from, to, walking, found)
        return found
    }

    private func load(_ from: Spot, _ to: Spot, _ walking: Bool) async throws -> [PlannedRoute] {
        if !walking {
            do { return try await calculate(from, to, .cycling) } catch {
                // Some places have no cycling data. Other failures would repeat, so report them.
                guard PlanFailure(error) == .noRoute else { throw error }
            }
        }
        return try await calculate(from, to, walking ? .walking : .walkingFallback)
    }

    private func calculate(_ from: Spot, _ to: Spot, _ mode: FrozenRoute.Mode) async throws -> [PlannedRoute] {
        try await Self.limited {
            let request = Self.request(from, to, mode == .cycling ? .cycling : .walking)
            request.requestsAlternateRoutes = mode == .cycling
            // Cycling routes come back labelled as car routes, so transportType can’t be checked here.
            return try await MKDirections(request: request).calculate().routes.map { route in
                // The turns are copied now, so the route the rider accepts needs no second request.
                let frozen = FrozenRoute(route, mode: mode)
                return PlannedRoute(path: frozen.path, miles: route.distance / 1609.344, notices: route.advisoryNotices,
                                    walking: mode != .cycling, frozen: frozen)
            }
        }
    }

    /// Asked for the plan's leave time, not now, so Apple and Coast are timed from the same moment. With a departure
    /// date, MapKit's arrival is that date plus the travel time (`ETAResponse.expectedArrivalDate`).
    func transitArrival(from: Spot, to: Spot, leaving: Date) async throws -> Date {
        try await Self.limited {
            let request = Self.request(from, to, .transit)
            request.departureDate = leaving
            return try await MKDirections(request: request).calculateETA().expectedArrivalDate
        }
    }

    /// MapKit's answer, or `PlanFailure.timeout` once `seconds` pass, whether or not MapKit has answered.
    static func limited<T: Sendable>(seconds: Double = 15, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Deadline.race(.seconds(seconds), else: PlanFailure.timeout, work)
    }
}

/// One location fix per request. Nothing runs after the fix arrives or the tab closes.
@MainActor @Observable
final class PlanLocator: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum State: Equatable { case idle, finding, found(Spot), denied, approximate, failed }
    private(set) var state = State.idle
    @ObservationIgnored private var manager: CLLocationManager?

    func find() {
        guard state != .finding else { return }
        let manager = CLLocationManager()
        self.manager = manager
        state = .finding
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.delegate = self
    }

    func stop() {
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        if state == .finding { state = .idle }
    }

    private func finish(_ state: State) {
        stop()
        self.state = state
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === self.manager else { return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            if manager.accuracyAuthorization == .fullAccuracy { manager.requestLocation() } else { finish(.approximate) }
        default: finish(.denied)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === self.manager, let point = locations.last, point.horizontalAccuracy >= 0,
              abs(point.timestamp.timeIntervalSinceNow) < 120 else { return }
        finish(.found(Spot(lat: point.coordinate.latitude, lon: point.coordinate.longitude)))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        guard manager === self.manager else { return }
        finish((error as? CLError)?.code == .denied ? .denied : .failed)
    }
}

@MainActor @Observable
final class PlanSearch: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private(set) var results: [MKLocalSearchCompletion] = []
    private(set) var failed = false
    @ObservationIgnored private let completer = MKLocalSearchCompleter()
    static let region = MKCoordinateRegion(center: .init(latitude: 40.73, longitude: -73.95),
                                           span: .init(latitudeDelta: 0.45, longitudeDelta: 0.5))

    override init() {
        super.init()
        completer.delegate = self
        completer.region = Self.region
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func update(_ text: String) {
        failed = false
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { completer.cancel(); results = [] } else { completer.queryFragment = text }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) { results = completer.results }
    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: any Error) {
        results = []
        failed = (error as? MKError)?.code != .placemarkNotFound
    }

    static func resolve(_ request: MKLocalSearch.Request) async throws -> PlanPlace? {
        request.region = region
        guard let item = try await MKLocalSearch(request: request).start().mapItems.first else { return nil }
        let point = item.placemark.coordinate
        return PlanPlace(name: item.name ?? "Destination", spot: Spot(lat: point.latitude, lon: point.longitude))
    }
}

/// Map and schedule data. Loaded off the main thread the first time the tab opens.
struct PlanData: Sendable {
    let streets: StreetMap?
    let terrain: Terrain?
    let transit: TransitMap?
    let subwayExpired: Bool
    let busExpired: Bool

    static func load(_ bundle: Bundle = .main, at date: Date = .now) async -> PlanData {
        await Task.detached(priority: .userInitiated) {
            func file(_ name: String) -> Data? { bundle.url(forResource: name, withExtension: "json").flatMap { try? Data(contentsOf: $0) } }
            let transit = await TransitMap.load(at: date)
            return PlanData(streets: file("PlanStreets").flatMap { try? StreetMap(data: $0) },
                            terrain: file("PlanElevation").flatMap(Terrain.init),
                            transit: transit,
                            subwayExpired: transit?.covers(.subway, at: date) != true, busExpired: transit?.covers(.bus, at: date) != true)
        }.value
    }
}

/// Everything the planner takes from the board and settings, copied once per plan.
struct PlanRider: Equatable, Sendable {
    var charge: ChargeReading?
    var reserve = 15
    var mode: Int?
    /// The mode numbers the board has. Nil when unknown, which allows every mode the range model has.
    var modes: [Int]?
    var energy: RangeModel?
    var pace = SkatePace()
    /// The wheels and pulley the pace was learned on. A skate leg's check teaches only its own setup.
    var setup: Setup?
    /// Ignores when the battery was read, so a repeat of the same level doesn't start a new plan.
    var undated: PlanRider {
        var copy = self
        copy.charge = charge.map { ChargeReading(percent: $0.percent, date: .distantPast) }
        return copy
    }
}

/// What weather and daylight are judged from, kept with the plan so every update covers the trips as timed.
struct TripWindow: Sendable {
    let hours: [WeatherHour]
    let start: Spot
    let end: Spot
    /// The straight-line skate estimate, the shortest window judged. Seconds.
    let estimate: TimeInterval

    /// Weather where `option` is outside, as timed, and daylight at its start and arrival. An option without timed street legs, such as Apple's, is judged over its whole time.
    func context(for option: TripOption, at now: Date) -> TripContext {
        guard !option.outside.isEmpty else { return context(at: now, minutes: option.minutes) }
        let arrives = now.addingTimeInterval(option.minutes * 60)
        return TripContext(weather: RideWeather.assess(hours, outside: option.outside, from: now, to: arrives),
                           dark: Daylight.isDark(now, at: start) || Daylight.isDark(arrives, at: end))
    }

    /// Weather and daylight from `now` until the longest trip arrives, waits and changes included.
    func context(at now: Date, minutes: Double) -> TripContext {
        let length = max(estimate, minutes * 60)
        return TripContext(weather: RideWeather.assess(hours, from: now, to: now.addingTimeInterval(length)),
                           dark: Daylight.isDark(now, at: start) || Daylight.isDark(now.addingTimeInterval(length), at: end))
    }
}

struct TripPlan: Sendable {
    /// Options with real street routes.
    private let detailed: [TripOption]
    /// Rougher ones, kept only to say what a shortcut saves.
    private let compared: [TripOption]
    private let window: TripWindow
    /// The outlook over the longest timed option, for the plan as a whole. Each option is judged on its own.
    private(set) var context = TripContext()
    /// Each option's weather and daylight, from now until it arrives.
    private(set) var contexts: [String: TripContext] = [:]
    private(set) var verdicts: [String: TripScore.Verdict] = [:]
    let credit: WeatherCredit?
    let created: Date
    /// Tells this plan's comparison from another's without keeping when it was made.
    let id = UUID()
    let subwayExpired: Bool
    let busExpired: Bool
    /// Apple Maps was throttling or paused, so some routes are straight-line guesses or missing.
    let mapsBusy: Bool
    /// Notes about the timetable's age, shown under the options.
    let dataNotes: [String]
    /// The lines the plan's one extra search left out, because they weren't running or were suspended. Empty when
    /// it ran none.
    let banned: Set<String>
    /// Apple's transit time, set by `PlanModel` once MapKit answers. The plan never waits for it.
    var apple = AppleTime.checking
    /// The leave time Apple's known time was asked from. Its arrival is anchored here, never to a later clock.
    var appleAsked: Date?
    /// The start and end Apple's time was asked for.
    var applePlaces: [Spot]?
    /// Coast's way and runs when Apple answered. The verdict holds only while they stay.
    var appleAgainst: TransitPair.Against?
    /// Coast's best transit way beside Apple's. Nil without both.
    private(set) var pair: TransitPair?

    private(set) var options: [TripOption] = []
    private(set) var best: String?
    /// The quickest option the rider could take, when it isn't `best` and saves at least 2 minutes.
    private(set) var fastest: String?
    private(set) var reason = ""
    /// What the hero says about `best`.
    private(set) var headline = ""
    /// One line for every other shown option.
    private(set) var notes: [String: String] = [:]
    private(set) var updated: Date
    private(set) var live = LiveTransit()

    init(detailed: [TripOption], compared: [TripOption], window: TripWindow,
         credit: WeatherCredit?, created: Date, subwayExpired: Bool, busExpired: Bool, mapsBusy: Bool = false,
         dataNotes: [String] = [], banned: Set<String> = []) {
        self.detailed = detailed
        self.compared = compared
        self.window = window
        context = window.context(at: created, minutes: 0)
        self.credit = credit
        self.created = created
        self.subwayExpired = subwayExpired
        self.busExpired = busExpired
        self.mapsBusy = mapsBusy
        self.dataNotes = dataNotes
        self.banned = banned
        updated = created
    }

    var rides: [TransitRide] { (options.isEmpty ? detailed : options).flatMap(\.draft.rides) }
    var recommended: TripOption? { options.first { $0.id == best } }

    func context(for option: TripOption) -> TripContext { contexts[option.id] ?? context }
    /// Ruled out by ice or the battery, so the plan shouldn't send the rider off on it.
    func isBlocked(_ option: TripOption) -> Bool { verdicts[option.id]?.blocker != nil }
    var smoothest: String? { TripScore.smoothest(options, context(for:)) }

    /// The banner for the selected option, when rain, snow or ice meets it. It names the recommended way.
    func banner(for option: TripOption) -> String? {
        guard let weather = context(for: option).weather, let lead = weather.warning(at: updated),
              let most = options.map(\.skateMinutes).max(), most > 0.5 else { return nil }
        guard let recommended else { return lead + (weather.road == .ice ? " Don’t skate." : " Skate with care.") }
        // The recommended way skates less, or arrives before the weather does.
        let drier = recommended.id != option.id && context(for: recommended).weather.map { $0.warning(at: updated) == nil } == true
        return recommended.skateMinutes < most || drier ? "\(lead) \(TripScore.mode(recommended)) recommended." : "\(lead) Skate with care."
    }

    private func appleOption(_ id: String) -> TripOption {
        var option = TripOption(id: id, kind: .apple, fixedMinutes: apple.minutes ?? 0)
        option.fixedAt = apple.minutes == nil ? nil : appleAsked
        return option
    }

    /// New battery, mode or train times, with no new routes.
    mutating func update(_ rider: PlanRider, mode: Int?, live: LiveTransit, at now: Date) {
        var timed = detailed.map { option in
            option.kind == .apple ? appleOption(option.id) : option.timed(rider, mode: mode, live: live, at: now)
        }
        // Two skate routes: say which is calmer and which is quicker, in the minutes as timed now.
        if let a = timed.firstIndex(where: { $0.id == "skate" }), let b = timed.firstIndex(where: { $0.id == TripOption.alternateSkate }) {
            func streets(_ option: TripOption) -> Double { TripScore.streetWeight(option.quality, option.roads) }
            let (calm, busy) = streets(timed[b]) < streets(timed[a]) ? (b, a) : (a, b)
            (timed[calm].routeNote, timed[busy].routeNote) = TripScore.routes(calm: timed[calm], busy: timed[busy],
                                                                              window.context(for: timed[a], at: now), now: now)
        }
        let others = compared.map { $0.timed(rider, mode: mode, live: live, at: now) }
        context = window.context(at: now, minutes: timed.filter(\.running).map(\.minutes).max() ?? 0)
        contexts = Dictionary(timed.map { ($0.id, window.context(for: $0, at: now)) }, uniquingKeysWith: { first, _ in first })
        verdicts = Dictionary(timed.map { ($0.id, TripScore.judge($0, context(for: $0))) }, uniquingKeysWith: { first, _ in first })
        // Apple's transit card has no steps, so Coast can't guide it: it is never ranked or recommended.
        var ranked = TripScore.ranked(timed, context(for:))
        let apple = timed.first { $0.kind == .apple }
        // A short walk beats carrying the board for a few minutes saved.
        if let walk = ranked.first(where: { TripScore.isShortWalk($0, among: timed) }), ranked.first?.kind == .skate {
            ranked.removeAll { $0.id == walk.id }
            ranked.insert(walk, at: 0)
        }
        let winner = ranked.first
        fastest = Self.fastest(timed, best: winner, verdicts: verdicts)
        // Keep the skate even when it's ruled out, so the rider can see why.
        let skate = timed.filter { option in option.kind == .skate && !ranked.contains { $0.id == option.id } }
        var shown = Self.distinct(ranked, keeping: Set([winner?.id, fastest].compactMap { $0 }))
        // Apple's way sits beside Coast's quickest transit, on top when it is faster. With no Coast
        // transit at all, it leads the list.
        pair = nil
        if let apple {
            if let coast = TransitPair.coastSide(shown) {
                let lead = TransitPair.comparable(coast: shown[coast], apple: self.apple.minutes, asked: appleAsked, against: appleAgainst, now: now)
                    .map { TransitPair.lead(coast: $0.coast, apple: $0.apple) }
                let pair = TransitPair(coast: shown[coast].id, lead: lead)
                shown.insert(apple, at: pair.appleFirst ? coast : coast + 1)
                self.pair = pair
            } else {
                shown.insert(apple, at: 0)
            }
        }
        options = shown + skate
        best = winner?.id
        let stuck = skate.isEmpty ? "Transit directions are in Apple Maps."
            : skate.first.map { context(for: $0) }?.weather?.road == .ice ? "Streets may be icy. Don’t skate." : "Not enough battery to skate there."
        reason = winner.map { TripScore.reason($0, among: options + others, context(for:)) } ?? stuck
        notes = [:]
        headline = reason
        if let winner, let won = verdicts[winner.id] {
            for option in options where option.id != winner.id {
                notes[option.id] = TripScore.note(option, verdicts[option.id] ?? .init(), best: winner, won, fastest: option.id == fastest, now: now)
            }
            if !TripScore.isShortWalk(winner, among: timed), let quick = options.first(where: { $0.id == fastest }), let verdict = verdicts[quick.id],
               let text = TripScore.headline(winner, won, fastest: quick, verdict, now: now) { headline = text }
        }
        // Apple's row is compared with Coast's best transit, never with the Recommended way. Alone, it says why.
        if let apple { notes[apple.id] = pair == nil ? TransitPair.noCoastTransit : nil }
        updated = now
        self.live = live
    }

    func shortcut(_ option: TripOption) -> String? { TripScore.shortcut(option, among: detailed.isEmpty ? [] : options + compared) }

    /// The quickest option that isn't ruled out by ice or the battery, Apple's excepted, when it beats `best` by 2 shown minutes.
    private static func fastest(_ options: [TripOption], best: TripOption?, verdicts: [String: TripScore.Verdict]) -> String? {
        guard let best else { return nil }
        let quickest = options.filter { $0.running && $0.kind != .apple && verdicts[$0.id]?.blocker == nil }
            .min { $0.minutes == $1.minutes ? $0.id < $1.id : $0.minutes < $1.minutes }
        guard let quickest, quickest.id != best.id, Int(best.minutes.rounded()) - Int(quickest.minutes.rounded()) >= 2 else { return nil }
        return quickest.id
    }

    /// Live times can turn two options into the same trains. Show the better one. Every skate, walk and Apple option
    /// stays, with up to four transit ways: the recommended and fastest ones, the best of skate and transit, subway
    /// and bus, then the next best. The best of each family is kept before repeats are dropped, and a repeat is the
    /// same family on the same lines between the same stops: a change at another station is another way.
    private static func distinct(_ ranked: [TripOption], keeping pinned: Set<String>) -> [TripOption] {
        var kept = pinned, families: Set<String> = []
        for option in ranked where option.kind == .transit && families.insert(TripScore.family(option)).inserted { kept.insert(option.id) }
        var seen: Set<String> = []
        let unique = ranked.filter { option in
            guard option.kind == .transit else { return true }
            let key = TripScore.family(option) + option.rides.map { "\($0.line)@\($0.from.id)>\($0.to.id)" }.joined(separator: "/")
            return seen.insert(key).inserted || kept.contains(option.id)
        }
        var room = 4 - unique.filter { $0.kind == .transit && kept.contains($0.id) }.count
        return unique.filter { option in
            guard option.kind == .transit, !kept.contains(option.id) else { return true }
            room -= 1
            return room >= 0
        }
    }
}

extension TransitMove {
    /// The street part of a leg into or out of a station goes to the entrance the timetable names, not the platform.
    var atEntrance: TransitMove {
        guard let entrance, !inStation else { return self }
        let entering = entrance.spot.miles(to: to) <= entrance.spot.miles(to: from)
        var move = TransitMove(from: entering ? from : entrance.spot, to: entering ? entrance.spot : to, toward: toward, miles: miles,
                               minutes: minutes, station: station, inStation: inStation, walking: walking, quality: quality, safety: safety,
                               timing: timing, route: route)
        move.entrance = entrance
        move.unverified = unverified
        return move
    }
}

extension TransitRide {
    /// Drawn straight from stop to stop, because the timetable has no shape for this run: buses, and subway runs
    /// whose shape is blank.
    var approximatePath: Bool { !calls.isEmpty && path == calls.map(\.spot) }
}

/// Gathers routes, weather and schedules for one trip.
struct TripPlanner: Sendable {
    var routes: any RouteSource = AppleRoutes()
    var forecast: any ForecastSource = BestForecast.shared
    var live: any LiveSource = RelayTransit.configured.map { RelayTransit(base: $0) } ?? NoLiveTimes()
    /// The planner's clock. Always the real time in release builds; debug UI tests can start it at a set hour.
    var now: @Sendable () -> Date = { .now }
    /// Fetches a newer timetable when one is due; true when one was activated. Nothing by default, so tests and
    /// samples stay off the network; the app's planner uses `refreshTimetable`, with or without a live relay.
    var timetables: @Sendable () async -> Bool = { false }

    /// The timetable server's check, and the schedule warning updated after a new timetable.
    static let refreshTimetable: @Sendable () async -> Bool = {
        guard await TransitMap.refreshIfDue() else { return false }
        await ScheduleStatus.shared.check()
        return true
    }
    /// How long a plan waits for live train times before going on with the schedule.
    var liveDeadline = Duration.seconds(4)
    var maps: MapsPause = .shared
    /// Apple transit times asked per pair of places, shared with a trip's pre-boarding check.
    var appleLimit: AppleTransitLimit = .shared
    /// Apple's transit arrival for the pair beside Coast's transit. Never part of a plan, so a plan never waits for it.
    var appleCheck: AppleTransitCheck { AppleTransitCheck(routes: routes, maps: maps, limit: appleLimit) }
    /// Street routes for transit legs in one plan, leading options first. Apple throttles apps that ask too often;
    /// a leg past the budget keeps its straight-line guess.
    static let legRoutes = 8
    static let farthestSkate = 25.0
    /// Straight-line miles. Farther than this, walking the whole way isn't worth offering.
    static let farthestWalk = 1.5

    func plan(from start: Spot, to end: Spot, rider: PlanRider, mode: Int? = nil, data: PlanData, at now: Date) async throws -> TripPlan {
        let straight = start.miles(to: end), apple = AppleAsk(maps: maps, now: now)
        async let weatherResult = try? forecast.hours(at: start, around: now)
        async let skateResult: Result<[PlannedRoute], PlanFailure> = straight > Self.farthestSkate
            ? .failure(.noRoute) : result { try await route(start, end, walking: false, apple) }
        let speed = rider.pace.mph(mode: mode ?? rider.mode ?? 2)
        // Transit is worth a search past 0.4 straight miles. Apple's row is offered on every plan.
        let transitTrip = straight > Self.nearestTransit
        async let found = transitTrip ? Self.search(data.transit, from: start, to: end, at: now, mph: speed) : TransitOptions.Found()

        let search = await found
        var drafts = search.options
        // Scheduled runs re-time each ride where no live feed does, from before the first timing.
        let scheduled = LiveTransit(schedule: data.transit)
        // Live times only refine the schedule, so a slow relay mustn't hold street routing. The live refresh catches up.
        let rides = drafts.flatMap(\.draft.rides)
        let times = (try? await Deadline.race(liveDeadline, else: PlanFailure.timeout) { [live] in
            await live.update(scheduled, for: rides, at: now)
        }) ?? scheduled
        // One more search without the lines that aren't running or are suspended where the rider would use them.
        var banned: Set<String> = []
        if let map = data.transit, let lines = TransitOptions.extraBan(drafts.map { $0.timed(rider, mode: mode, live: times, at: now) },
                                                                      after: search.bans) {
            banned = lines
            let extra = await Self.banning(lines, map, from: start, to: end, at: now, mph: speed)
            drafts += extra.filter { option in !drafts.contains { $0.id == option.id } }
        }
        let (hours, credit) = await weatherResult ?? ([], nil)
        // A first guess for choosing routes. `TripPlan.update` judges again over the timed options.
        let window = TripWindow(hours: hours, start: start, end: end, estimate: max(10, straight * Self.streetDetour / speed * 60) * 60)
        let context = window.context(at: now, minutes: 0)
        let weather = context.weather

        var detailed: [TripOption] = []
        let skate = await skateResult
        let routed = (try? skate.get()) ?? []
        let skates = routed.map { skating($0, id: "skate", from: start, to: end, data: data, weather: weather) }
        // Real streets for the leading options only.
        let leading = TripScore.ranked(drafts.map { $0.timed(rider, mode: mode, live: times, at: now) }, context)
        // One of each family first, so a kind of way isn't lost before its streets are asked for.
        var chosen = TripScore.shortlist(leading, count: 4)
        if let walk = leading.first(where: { $0.walkMiles > 0 }), !chosen.contains(where: { $0.id == walk.id }) { chosen.append(walk) }
        // The leg budget goes to the leading options first.
        var left = Self.legRoutes
        let quotas = chosen.map { option in
            let wanted = option.draft.moves.filter { !$0.inStation && $0.from.miles(to: $0.to) > TripLeg.streetRouteMiles }.count
            defer { left -= min(left, wanted) }
            return min(left, wanted)
        }
        let streets = await withTaskGroup(of: TripOption.self) { group in
            for (option, quota) in zip(chosen, quotas) {
                group.addTask { await detail(option, data: data, weather: weather, mph: speed, quota: quota, apple) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let candidates = skates.map { $0.timed(rider, mode: mode, live: times, at: now) }
        // Apple's alternates, judged like options: time, traffic and surface. Apple's first is only its quickest.
        func order(_ option: TripOption) -> Double { (TripScore.cost(option, context) ?? option.minutes + 1000) + TripScore.roadWeight(option) }
        if let pick = candidates.indices.min(by: { order(candidates[$0]) < order(candidates[$1]) }) {
            // The other route stays one tap away, so the rider makes the call. `TripPlan.update` says which is which.
            if let index = Self.alternate(to: pick, among: candidates, routes: routed) {
                detailed.append(skating(routed[index], id: TripOption.alternateSkate, from: start, to: end, data: data, weather: weather))
            }
            detailed.append(candidates[pick])
            if straight <= Self.farthestWalk { detailed.append(await walking(routed[pick], from: start, to: end, apple)) }
        }
        detailed += streets
        try Task.checkCancellation()
        // Apple's transit card is always offered, apart from Coast's own ways, even when Coast has no way at all. Its time comes later, from `PlanModel`, and a failed one leaves the card without minutes. Offline on a trip too short for transit, there is nothing to show, so the plan says so instead.
        if detailed.isEmpty, !transitTrip, case .failure(.offline) = skate { throw PlanFailure.offline }
        detailed.append(TripOption(id: "apple", kind: .apple))
        var plan = TripPlan(detailed: detailed, compared: drafts.filter { draft in !chosen.contains { $0.id == draft.id } }, window: window,
                            credit: credit, created: now, subwayExpired: data.subwayExpired, busExpired: data.busExpired,
                            mapsBusy: await apple.busy, dataNotes: data.transit?.notes ?? [], banned: banned)
        plan.update(rider, mode: mode, live: times, at: now)
        return plan
    }

    /// Straight miles. Closer than this, Coast searches no transit of its own. Apple's card is still offered.
    static let nearestTransit = 0.4

    @concurrent private static func search(_ map: TransitMap?, from start: Spot, to end: Spot, at now: Date, mph: Double) async -> TransitOptions.Found {
        map.map { TransitOptions.search($0, from: start, to: end, at: now, skateMPH: mph) } ?? TransitOptions.Found()
    }

    @concurrent private static func banning(_ lines: Set<String>, _ map: TransitMap, from start: Spot, to end: Spot, at now: Date,
                                            mph: Double) async -> [TripOption] {
        TransitOptions.banning(lines, map, from: start, to: end, at: now, skateMPH: mph)
    }

    /// One plan's Apple Maps requests: refused during the app's Maps pause, which they start when Apple throttles
    /// (`MapsPause`, shared with a trip's reroutes).
    private actor AppleAsk {
        let maps: MapsPause
        let now: Date
        private(set) var busy = false
        init(maps: MapsPause, now: Date) { (self.maps, self.now) = (maps, now) }

        func ask<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
            guard maps.allows(at: now) else { busy = true; throw PlanFailure.busy }
            do {
                let answer = try await work()
                maps.answered(asked: now)
                return answer
            } catch {
                if PlanFailure(error) == .busy {
                    busy = true
                    maps.throttled(at: now)
                }
                throw error
            }
        }
    }

    /// A street route: one already fetched costs nothing, otherwise it is an Apple request. Without `apple`, only
    /// one already fetched.
    private func route(_ from: Spot, _ to: Spot, walking: Bool, _ apple: AppleAsk?) async throws -> [PlannedRoute] {
        if let saved = await routes.saved(from: from, to: to, walking: walking) { return saved }
        guard let apple else { throw PlanFailure.noRoute }
        return try await apple.ask { try await routes.routes(from: from, to: to, walking: walking) }
    }

    private func result<T: Sendable>(_ work: @Sendable () async throws -> T) async -> Result<T, PlanFailure> {
        do { return .success(try await work()) } catch { return .failure(PlanFailure(error)) }
    }

    private func conditions(_ path: [Spot], data: PlanData, weather: RideWeather?) -> TripConditions {
        let hills = data.terrain?.climb(along: path)
        let bearing = path.first.flatMap { a in path.last.map { a.bearing(to: $0) } } ?? 0
        return TripConditions(climb: hills?.up ?? 0, descent: hills?.down ?? 0, celsius: weather?.celsius,
                              headwindMPH: weather?.headwind(bearing: bearing) ?? 0,
                              hillsKnown: (hills?.covered ?? 0) >= Self.knownHills)
    }

    /// Below this share of the route with known height, a hill may be missing.
    static let knownHills = 0.8

    private typealias StreetProfile = (quality: RouteQuality, safety: RoadSafety)

    private func profile(_ route: PlannedRoute, _ data: PlanData) -> StreetProfile? {
        guard !route.walking, let start = route.path.first, data.terrain?.contains(start) == true,
              let stretches = data.streets?.stretches(of: route.path), let mix = StreetMap.profile(stretches) else { return nil }
        return (mix.quality, mix.safety)
    }

    /// What the skate clock adds to a leg with street data: the climb where terrain covers it.
    private static func timing(_ streets: StreetProfile?, _ leg: TripConditions) -> LegTiming? {
        streets.map { _ in LegTiming(climb: leg.hillsKnown ? leg.climb : nil) }
    }

    private func skating(_ route: PlannedRoute, id: String, from start: Spot, to end: Spot, data: PlanData, weather: RideWeather?) -> TripOption {
        let streets = profile(route, data), conditions = conditions(route.path, data: data, weather: weather)
        var move = TransitMove(from: start, to: end, toward: "", miles: route.miles, minutes: 0, quality: streets?.quality, safety: streets?.safety,
                               timing: Self.timing(streets, conditions))
        move.route = route.frozen
        var option = TripOption(id: id, kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
        option.paths = [TripPath(spots: route.path, style: .skate)]
        option.notices = route.notices
        option.conditions = conditions
        if route.walking { option.routeNote = Self.walkingPath }
        return option
    }

    static let walkingPath = "No bike route here; using a walking path."

    /// The quickest route by Coast's own timing when Coast picked another, whatever Apple's order, or
    /// else a route with clearly calmer, smoother streets. When Coast picked a route other than Apple's first and
    /// neither applies, Apple's first stays one tap away. A walking path says nothing about lanes, so it is never
    /// offered as the other route.
    static func alternate(to pick: Int, among candidates: [TripOption], routes: [PlannedRoute]) -> Int? {
        guard !routes[pick].walking else { return nil }
        let others = candidates.indices.filter { $0 != pick && !routes[$0].walking }
        if let quickest = others.min(by: { candidates[$0].minutes < candidates[$1].minutes }),
           candidates[quickest].minutes < candidates[pick].minutes { return quickest }
        guard pick == 0 else { return routes[0].walking ? nil : 0 }
        func streets(_ option: TripOption) -> Double { TripScore.streetWeight(option.quality, option.roads) }
        // A twentieth of a minute per skated minute: a minute on a 20-minute ride.
        return candidates.indices.dropFirst().filter { !routes[$0].walking && streets(candidates[$0]) < streets(candidates[0]) - 0.05 }
            .min { streets(candidates[$0]) < streets(candidates[$1]) }
    }

    /// Street miles per straight mile, for a trip without a street route.
    static let streetDetour = 1.3
    static let walkEstimate = "Walking time is an estimate: Apple Maps had no walking route."

    /// Walk on Apple's walking route. The skate's route is reused only when it already was Apple's walking
    /// answer; otherwise one walking request. Without one, the time is an estimate and there are no turns.
    private func walking(_ skate: PlannedRoute, from start: Spot, to end: Spot, _ apple: AppleAsk) async -> TripOption {
        var foot = skate.frozen?.walked
        if foot == nil { foot = (try? await route(start, end, walking: true, apple))?.first?.frozen?.walked }
        var move = TransitMove(from: start, to: end, toward: "", miles: foot?.miles ?? start.miles(to: end) * Self.streetDetour,
                               minutes: 0, walking: true)
        move.route = foot
        move.unverified = foot == nil
        var option = TripOption(id: "walk", kind: .walk, draft: Itinerary(steps: [.move(move)], extraFares: 0))
        if let foot {
            option.paths = [TripPath(spots: foot.path, style: .walk)]
        } else {
            option.paths = [TripPath(spots: [start, end], style: .walk, approximate: true)]
            option.routeNote = Self.walkEstimate
        }
        return option
    }

    /// Replaces straight-line guesses with street routes, for up to `quota` legs. A leg that fails or is past the
    /// quota keeps its guess.
    private func detail(_ option: TripOption, data: PlanData, weather: RideWeather?, mph: Double, quota: Int, _ apple: AppleAsk) async -> TripOption {
        var draft = option.draft, paths: [TripPath] = [], notices: [String] = [], walkingPath = false, quota = quota
        var total = TripConditions(celsius: weather?.celsius), wind = 0.0
        for index in draft.steps.indices {
            switch draft.steps[index] {
            case .ride(let ride): paths.append(TripPath(spots: ride.path, style: .ride(ride.line), approximate: ride.approximatePath))
            case .move(let leg):
                guard !leg.inStation else { continue }
                var move = leg.atEntrance
                var path = [move.from, move.to], routed = false
                var streets: StreetProfile?
                let far = move.from.miles(to: move.to) > TripLeg.streetRouteMiles, asking = far && quota > 0
                if asking { quota -= 1 }
                // Past the quota, only a route already fetched.
                if far, let route = await street(move, data: data, mph: mph, asking ? apple : nil) {
                    move.miles = route.miles
                    streets = move.walking ? nil : profile(route, data)
                    move.quality = streets?.quality
                    move.safety = streets?.safety
                    path = route.path
                    move.route = route.frozen
                    routed = true
                    notices += route.notices
                    walkingPath = walkingPath || (!move.walking && route.walking)
                }
                if !move.walking {
                    let leg = conditions(path, data: data, weather: weather)
                    move.timing = Self.timing(streets, leg)
                    total.climb += leg.climb
                    total.descent += leg.descent
                    // A straight-line guess has no street path, so its hills are unknown.
                    total.hillsKnown = total.hillsKnown && leg.hillsKnown && (routed || move.from.miles(to: move.to) <= TripLeg.streetRouteMiles)
                    wind += leg.headwindMPH * move.miles
                }
                draft.steps[index] = .move(move)
                paths.append(TripPath(spots: path, style: move.walking ? .walk : .skate))
            }
        }
        var result = TripOption(id: option.id, kind: .transit, draft: draft)
        if result.skateMiles > 0 { total.headwindMPH = wind / result.skateMiles }
        result.conditions = total
        result.paths = paths
        result.notices = Array(Set(notices)).sorted()
        if walkingPath { result.routeNote = Self.walkingPath }
        return result
    }

    /// The leg's street route. For skating, the alternate with the least time, traffic and rough surface, judged
    /// as `TripScore` judges a skate. Uses the alternates already returned, so it asks Apple for nothing more.
    private func street(_ move: TransitMove, data: PlanData, mph: Double, _ apple: AppleAsk?) async -> PlannedRoute? {
        guard let found = try? await route(move.from, move.to, walking: move.walking, apple) else { return nil }
        guard !move.walking else { return found.first }
        return found.min { a, b in
            func cost(_ route: PlannedRoute) -> Double {
                route.miles / mph * 60 * Self.streetFactor(route.path, walking: route.walking, data: data)
            }
            return cost(a) < cost(b)
        }
    }

    /// 1 plus the traffic and rough-surface weight of a skate route, from the street map already loaded. Plan picks a
    /// leg's streets by time times this; a mid-trip reroute picks the same way (S22), with no new requests.
    static func streetFactor(_ path: [Spot], walking: Bool, data: PlanData?) -> Double {
        guard !walking, let data, let start = path.first, data.terrain?.contains(start) == true,
              let stretches = data.streets?.stretches(of: path), let mix = StreetMap.profile(stretches) else { return 1 }
        return 1 + TripScore.streetWeight(mix.quality, mix.safety)
    }
}

@MainActor @Observable
final class PlanModel {
    enum Phase: Equatable { case empty, locating, planning, ready, failed(String), needsStart(String) }
    let locator = PlanLocator()
    let search = PlanSearch()
    private(set) var data: PlanData?
    /// The schedule update `data` was loaded from.
    @ObservationIgnored private var dataUpdates = 0
    private(set) var phase = Phase.empty
    private(set) var plan: TripPlan?
    private(set) var destination: PlanPlace?
    private(set) var origin: PlanPlace?
    var selected: String?
    /// A ride mode being compared. It never changes the board.
    private(set) var preview: Int?
    private(set) var promise: TripPromise?
    /// When the Plan tab asked for a ride to start. A start takes a few seconds at most.
    @ObservationIgnored private var expected: Date?
    /// The session's recording ride, as `follow` last saw it.
    @ObservationIgnored private var recording: UUID?
    /// The plan's own plain ride is recording, so the plan holds still under the riding view: no replan, and its
    /// card stays selected.
    private var riding: Bool { promise?.ride != nil && promise?.ride == recording }
    private(set) var checks: [TripCheck]
    /// A copy of the board's state, so drawing the screen doesn't rebuild the range model.
    private(set) var rider = PlanRider()
    /// A search result being looked up.
    private(set) var resolving = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lookup: Task<Void, Never>?
    /// Apple transit requests still out. Each answer is kept only for the places it was asked for.
    @ObservationIgnored private var appleAsking = 0
    /// Apple has beaten Coast by 3 minutes or more at least 3 times between these places, in history not deleted since.
    var appleUsuallyFaster: Bool { usuallyFaster == comparisons.mark }
    /// The comparisons' `mark` when they last said Apple is usually faster here, or nil.
    private var usuallyFaster: Int?
    @ObservationIgnored private let planner: TripPlanner
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let comparisons: TransitComparisons

    init(planner: TripPlanner = TripPlanner(), defaults: UserDefaults = .standard,
         comparisons: TransitComparisons = .shared) {
        self.comparisons = comparisons
        self.planner = planner
        self.defaults = defaults
        checks = TripCheckStore.all(in: defaults)
        promise = Self.read(TripPromise.self, "plan.promise", defaults)

    }

    var option: TripOption? { plan?.options.first { $0.id == selected } ?? plan?.options.first }
    /// Where live times come from, for trip guidance.
    var liveSource: any LiveSource { planner.live }
    /// The planner's clock, for trip guidance and departure times.
    var clock: @Sendable () -> Date { planner.now }
    /// Apple's transit arrival, under the Plan's own limits: at most once per 2 minutes for the same places, and nothing
    /// while Apple throttles. For a guided trip's pre-boarding comparison.
    var appleCheck: AppleTransitCheck { planner.appleCheck }

    /// Loads the timetable, and a newer one when it is due or was activated elsewhere (`ScheduleStatus.updates`).
    /// A plan already showing is made again on the new timetable.
    func load() async {
        var changed = false
        if data == nil || dataUpdates != ScheduleStatus.shared.updates {
            changed = data != nil
            dataUpdates = ScheduleStatus.shared.updates
            data = await PlanData.load()
        }
        if await planner.timetables() {
            data = await PlanData.load()
            changed = true
        }
        if changed, plan != nil, phase == .ready { replan(rider) }
    }

    /// Looks up a search result, then plans to or from it. `done` gets nil when a place was found, otherwise
    /// what went wrong. Cancelling the search drops the answer, so nothing locates or plans afterwards.
    func choose(asStart: Bool, find: @escaping @MainActor () async throws -> PlanPlace?, done: @escaping @MainActor (String?) -> Void) {
        cancelSearch()
        resolving = true
        lookup = Task {
            let place: PlanPlace?, problem: String?
            do {
                place = try await find()
                problem = place == nil ? "No results." : nil
            } catch {
                place = nil
                problem = (error as? MKError)?.code == .placemarkNotFound ? "No results." : PlanFailure(error).message
            }
            guard !Task.isCancelled else { return }
            lookup = nil
            resolving = false
            done(problem)
            guard let place else { return }
            if asStart { start(from: place) } else { go(to: place) }
        }
    }

    func cancelSearch() {
        lookup?.cancel()
        lookup = nil
        resolving = false
    }

    func go(to place: PlanPlace) {
        stopWork()
        destination = place
        plan = nil
        selected = nil
        preview = nil
        if let origin, !origin.isHere { planEndpoints() } else { locate() }
    }

    func start(from place: PlanPlace) {
        stopWork()
        origin = place
        plan = nil
        if destination == nil { phase = .empty } else { planEndpoints() }
    }

    func useMyLocation() {
        cancelSearch()
        stopWork()
        origin = nil
        if destination != nil { plan = nil; locate() }
    }

    /// The view plans when the phase becomes `.planning`, so when it already is, plan here.
    private func planEndpoints() {
        if phase == .planning { replan(rider) } else { phase = .planning }
    }

    /// Drops a plan or location fix in progress, so an older answer can't land under new endpoints.
    private func stopWork() {
        task?.cancel()
        task = nil
        locator.stop()
    }

    func clear() {
        close()
        destination = nil
        plan = nil
        selected = nil
        preview = nil
        phase = .empty
    }

    /// Called when the tab closes. Drops any request in progress.
    func close() {
        cancelSearch()
        stopWork()
        if phase == .locating || phase == .planning { phase = plan == nil ? .empty : .ready }
    }

    private func locate() {
        phase = .locating
        locator.find()
    }

    func locationChanged() {
        guard phase == .locating else { return }
        switch locator.state {
        case .found(let spot): origin = PlanPlace(name: "My location", spot: spot, isHere: true); phase = .planning
        case .denied: phase = .needsStart("Location is off for Coast. Choose a starting point.")
        case .approximate: phase = .needsStart("Precise Location is off. Choose a starting point.")
        case .failed: phase = .needsStart("Can’t find your location. Choose a starting point.")
        case .idle, .finding: break
        }
    }

    func replan(_ rider: PlanRider) {
        adopt(rider)
        guard let origin, let destination, phase == .planning || phase == .ready else { return }
        guard origin.spot.miles(to: destination.spot) > 0.05 else { phase = .failed("You’re already there."); return }
        task?.cancel()
        if plan == nil { phase = .planning }
        task = Task { [planner] in
            if data == nil { data = await PlanData.load() }
            guard let data, !Task.isCancelled else { return }
            do {
                var result = try await planner.plan(from: origin.spot, to: destination.spot, rider: rider, mode: preview, data: data,
                                                    at: planner.now())
                guard !Task.isCancelled, isCurrent(origin, destination) else { return }
                // Apple's last time stays until a new one arrives, for the same places and only within its life, so an
                // old or moved answer is never shown or compared.
                if let plan, plan.apple.minutes != nil, plan.applePlaces == [origin.spot, destination.spot], let asked = plan.appleAsked,
                   planner.now().timeIntervalSince(asked) < Self.planLife {
                    (result.apple, result.appleAsked, result.applePlaces, result.appleAgainst) = (plan.apple, asked, plan.applePlaces, plan.appleAgainst)
                }
                // The battery or preview may have changed while routes loaded.
                result.update(self.rider, mode: preview, live: result.live, at: planner.now())
                show(result)
                phase = .ready
                usuallyFaster = comparisons.appleUsuallyFaster(from: origin.spot, to: destination.spot) ? comparisons.mark : nil
                checkApple()
            } catch {
                guard !Task.isCancelled, isCurrent(origin, destination) else { return }
                plan = nil
                phase = .failed(PlanFailure(error).message)
            }
        }
    }

    /// A plan is published only for the endpoints it was started with.
    private func isCurrent(_ origin: PlanPlace, _ destination: PlanPlace) -> Bool {
        self.origin == origin && self.destination == destination
    }

    private func show(_ new: TripPlan) {
        if riding, let id = promise?.option, new.options.contains(where: { $0.id == id }) {
            plan = new
            selected = id
            return
        }
        // Follow the best option until the rider picks one.
        let following = selected == nil || selected == plan?.best
        // A picked skate route stays on the same streets when a new plan, perhaps from a few steps on, swaps which
        // one Coast prefers.
        let picked = following ? nil : option.flatMap { $0.kind == .skate ? $0.followRoutes[0] : nil }
        plan = new
        if let picked, let same = FrozenRoute.closest(to: picked, among: new.options.filter { $0.kind == .skate }, by: { $0.followRoutes[0] }) {
            selected = same.id
        } else if following || !new.options.contains(where: { $0.id == selected }) { selected = new.best ?? new.options.first?.id }
    }

    /// New battery level, reserve or mode.
    func update(_ rider: PlanRider) {
        guard rider != self.rider else { return }
        let changed = rider.undated != self.rider.undated
        adopt(rider)
        if changed { recalculate() }
    }

    private func adopt(_ rider: PlanRider) {
        self.rider = rider
        // A board with fewer modes than the one being compared, or a board now in the compared mode.
        if let preview, rider.modes?.contains(preview) == false || rider.mode == preview { self.preview = nil }
    }

    func preview(_ mode: Int) {
        preview = mode == rider.mode ? nil : mode
        recalculate()
    }

    private func recalculate() {
        guard var next = plan else { return }
        next.update(rider, mode: preview, live: next.live, at: planner.now())
        show(next)
        checkApple()
    }

    /// The app came to the front or Plan appeared again: live times now, whatever the refresh timer says (S23), and
    /// Apple's time when its 2 minutes are up.
    func reappeared() async {
        // A plan with rides asks Apple after its times refresh. One without asks now.
        if plan?.rides.isEmpty == false { await refreshTimes() } else { checkApple() }
    }

    /// Asks Apple for its transit time from the plan's leave time, for the pair beside Coast's transit. Called after
    /// each plan and re-time, at Start and on returning to the app. Never awaited: the plan shows first, and an answer
    /// for other places is dropped. Skipped within 2 minutes of the last ask for the same places, and while Apple
    /// throttles.
    func checkApple() {
        guard let plan, plan.options.contains(where: { $0.kind == .apple }), let origin, let destination else { return }
        let leaving = plan.updated, check = planner.appleCheck, now = planner.now(), mark = comparisons.mark
        appleAsking += 1
        Task {
            let answer = await check.arrival(from: origin.spot, to: destination.spot, leaving: leaving, now: now)
            appleAsking -= 1
            guard isCurrent(origin, destination), var next = self.plan else {
                // Dropped for places no longer shown. With nothing else out, the row shown stops checking.
                if appleAsking == 0, var shown = self.plan, shown.apple == .checking {
                    shown.apple = .failed
                    shown.update(rider, mode: preview, live: shown.live, at: shown.updated)
                    show(shown)
                }
                return
            }
            switch answer {
            case .arrives(let arrival):
                next.apple = .known(minutes: max(0, arrival.timeIntervalSince(leaving) / 60))
                next.appleAsked = leaving
                next.applePlaces = [origin.spot, destination.spot]
                // The Coast way and runs on screen now are what this answer is compared with.
                next.appleAgainst = next.pair.flatMap { pair in next.options.first { $0.id == pair.coast } }.map(TransitPair.Against.init)
            // A failure keeps a time already shown for these places. With none, the row is Maps without minutes.
            case .failed where next.apple == .checking: next.apple = .failed
            // Nothing will answer: the 2 minutes aren't up from another plan's ask, or Apple is throttling.
            case .skipped where next.apple == .checking && appleAsking == 0: next.apple = .failed
            case .failed, .skipped: return
            }
            next.update(rider, mode: preview, live: next.live, at: next.updated)
            show(next)
            if case .arrives = answer { compare(next, from: origin, to: destination, leaving: leaving, since: mark) }
        }
    }

    /// Keeps this plan's comparison on this iPhone. One per plan, the latest. Nothing when the history was deleted
    /// after Apple was asked (`mark`). Both sides are kept as the badge compared them, from Apple's leave time, so a
    /// stored win is the verdict shown.
    private func compare(_ plan: TripPlan, from origin: PlanPlace, to destination: PlanPlace, leaving: Date, since mark: Int) {
        guard let pair = plan.pair, pair.lead != nil, let coast = plan.options.first(where: { $0.id == pair.coast }),
              let basis = TransitPair.comparable(coast: coast, apple: plan.apple.minutes, asked: plan.appleAsked,
                                                 against: plan.appleAgainst, now: plan.updated) else { return }
        let comparison = TransitComparison(from: TransitComparison.cell(origin.spot), to: TransitComparison.cell(destination.spot),
                                           hour: TransitComparison.hour(leaving), coast: basis.coast, apple: basis.apple,
                                           live: coast.isLive, plan: plan.id)
        guard comparisons.record(comparison, since: mark) else { return }
        usuallyFaster = comparisons.appleUsuallyFaster(from: origin.spot, to: destination.spot) ? mark : nil
    }

    /// How long a plan stands before it is planned again, Apple's time with it.
    nonisolated static let planLife: TimeInterval = 600

    /// Failed live refreshes in a row, for backoff.
    private(set) var refreshFailures = 0
    /// Seconds until the next refresh: 30, doubling after each failure up to 5 minutes, as in trip guidance.
    var refreshDelay: Double { min(300, 30 * pow(2, Double(min(refreshFailures, 4)))) }

    /// Called while a plan is on screen, every `refreshDelay` seconds. A plan with no train or bus fetches nothing.
    func refreshTimes() async {
        guard phase == .ready, let current = plan else { return }
        if planner.now().timeIntervalSince(current.created) > Self.planLife, !riding { refresh(); return }
        guard !current.rides.isEmpty else { return }
        let live = await planner.live.update(current.live, for: current.rides, at: planner.now())
        guard !Task.isCancelled, phase == .ready, var next = plan, next.created == current.created else { return }
        refreshFailures = live.isNewer(than: current.live) ? 0 : refreshFailures + 1
        next.update(rider, mode: preview, live: live, at: planner.now())
        show(next)
        checkApple()
    }

    /// Plans again, from the rider's new position when the trip starts there. Keeps the old plan on screen meanwhile.
    func refresh() {
        guard destination != nil, phase == .ready else { return }
        if origin?.isHere == true { locate() } else { phase = .planning }
    }

    // MARK: Promises and results

    /// The Plan tab's record button. Only a ride that starts soon after it gets a promise, so a Dashboard or
    /// Watch start while a plan is open isn't mistaken for this trip.
    func expectRide() { expected = .now }

    /// `PromiseKeeper` calls this at launch and whenever the rides or the guided trip change. `board` is nil for the
    /// demo, whose rides never become checks. `guiding` holds a guided trip's promise while the guide is open or the
    /// trip waits to resume. Settling comes first, and a new ride never replaces a promise still pending.
    func follow(_ active: Ride?, rides: [Ride], board: String?, guiding: Bool) {
        recording = active?.id
        settle(active: active, rides: rides, guiding: guiding)
        if let active, active.tripID == nil, promise == nil, let expected, Date.now.timeIntervalSince(expected) < 30 {
            self.expected = nil
            began(active, board: board)
        }
    }

    /// The board a ride's checks are kept for. Nil for the demo.
    static func checkBoard(_ session: BoardSession) -> String? { session.demo ? nil : session.savedID?.uuidString }

    private func began(_ ride: Ride, board: String?) {
        guard let option, option.kind == .skate, let battery = option.battery, option.skateMiles > 0.3, battery.mode == ride.mode
        else { keep(nil); return }
        var promise = TripPromise(start: ride.start, miles: option.skateMiles, mode: battery.mode, usage: battery.usage,
                                  minutes: option.skateMinutes)
        promise.option = option.id
        promise.ride = ride.id
        promise.board = board
        promise.legs = option.predictions(scale: rider.pace.scale, setup: rider.setup)
        keep(promise)
    }

    /// The planned weather of the ride this plan promised, so the saved ride teaches the range model its cold. The
    /// session keeps the first temperature only.
    func temperature(of ride: Ride) -> Double? {
        guard let promise, promise.ride == ride.id else { return nil }
        return plan?.options.first { $0.id == promise.option }?.conditions.celsius
    }

    /// Call when a guided trip starts. Its skate legs are compared together once it arrives. `started` is the option
    /// as it was at Start, when a new plan may have moved the selection since.
    func guided(_ trip: UUID, board: String?, started: TripOption? = nil) {
        // An arrived trip is compared once its ride saves. A second Start never drops that comparison: the new trip
        // goes without one.
        if let pending = promise, pending.arrived, let other = pending.trip, other != trip { return }
        guard let option = started ?? option, let battery = option.battery, option.skateMiles > 0.3 else { keep(nil); return }
        var promise = TripPromise(start: planner.now(), miles: option.skateMiles, mode: battery.mode, usage: battery.usage,
                                  minutes: option.skateMinutes)
        promise.option = option.id
        promise.trip = trip
        promise.board = board
        promise.legs = option.predictions(scale: rider.pace.scale, setup: rider.setup)
        keep(promise)
    }

    /// Call when a guided trip's ride starts on skate leg `leg` of `option`, counting skate legs from 0. That ride
    /// alone is compared with that leg's time. A ride on another way than the promised one means the rider switched,
    /// so no leg's time applies any more.
    func bind(ride: UUID, option: String, leg: Int) {
        guard var promise, promise.trip != nil, promise.legs != nil else { return }
        if promise.option == option {
            promise.bind(ride: ride, leg: leg)
        } else {
            forget(&promise)
        }
        keep(promise)
    }

    /// The rider took another way mid-trip. Its miles and battery aren't the ride's any more, so the trip is compared
    /// with nothing: no battery check and no leg times.
    func switched(trip: UUID) {
        guard var promise, promise.trip == trip else { return }
        forget(&promise)
        keep(promise)
    }

    private func forget(_ promise: inout TripPromise) {
        promise.legs = nil
        promise.bound = nil
        promise.board = nil
    }

    /// Call when the guide closes. An ended trip may be partial, so it isn't compared.
    func guideClosed(arrived: Bool) {
        guard var promise, promise.trip != nil else { return }
        guard arrived else { keep(nil); return }
        promise.arrived = true
        keep(promise)
    }

    /// Compares the promise with its saved rides once nothing of it is still recording, then drops it. A promise
    /// whose ride never saved, from an older build, or for a trip that never arrived is dropped unchecked.
    private func settle(active: Ride?, rides: [Ride], guiding: Bool) {
        guard let promise else { return }
        let finished: [Ride]
        if let id = promise.ride {
            guard active?.id != id else { return }
            finished = rides.filter { $0.id == id }
        } else if let trip = promise.trip {
            guard !guiding, active?.tripID != trip else { return }
            // A stretch cut short when Coast was killed says nothing true about the plan: the rest is still compared.
            finished = promise.arrived ? rides.filter { $0.tripID == trip && !$0.interrupted } : []
        } else { finished = [] }
        if let board = promise.board, let check = promise.check(finished) {
            checks = TripCheckStore.add(check, board: board, in: defaults)
        }
        if let board = promise.board {
            let legs = promise.timing(finished)
            if !legs.isEmpty { write(Array((timing(for: board) + legs).suffix(Self.keptTiming)), Self.timingKey(board)) }
        }
        keep(nil)
    }

    private func keep(_ promise: TripPromise?) {
        self.promise = promise
        if let promise { write(promise, "plan.promise") } else { defaults.removeObject(forKey: "plan.promise") }
    }

    /// The arrival while riding the planned ride, or a guided trip's skate leg, from the charge it has used so far.
    /// Nil for any other ride, and once a mode change or gap means the plan's rate no longer applies.
    func progress(_ ride: Ride) -> Arrival? {
        guard let promise, promise.ride == ride.id || promise.bound?[ride.id] != nil, ride.clean, !ride.interrupted, ride.segments == nil else { return nil }
        return promise.arrival(ride, reserve: rider.reserve)
    }

    /// The one arrival every card shows. While a ride records, only the planned option has one, and it is the
    /// riding figure, never the whole trip charged again from the current level.
    func arrival(_ option: TripOption, riding ride: Ride?) -> Arrival? {
        guard let ride else { return option.battery?.oneWay }
        return promise?.option == option.id ? progress(ride) : nil
    }

    /// This board's checks, oldest first. The demo and checks saved before boards were kept have none.
    func checks(for board: String?) -> [TripCheck] { TripCheckStore.checks(for: board, among: checks) }

    /// This board's timed skate legs, oldest first. The demo has none.
    func timing(for board: String?) -> [TimingCheck] {
        board.flatMap { Self.read([TimingCheck].self, Self.timingKey($0), defaults) } ?? []
    }
    static let keptTiming = 30
    private static func timingKey(_ board: String) -> String { "plan.timing." + board }

    private static func read<T: Decodable>(_ type: T.Type, _ key: String, _ defaults: UserDefaults) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
    private func write<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    func retry() { if destination != nil { plan = nil; if origin == nil { locate() } else { phase = .planning } } }

    // The last battery reading, kept so a plan works before the board connects.
    func savedCharge(_ board: String?) -> ChargeReading? {
        guard let board, let data = defaults.data(forKey: "plan.charge." + board) else { return nil }
        return try? JSONDecoder().decode(ChargeReading.self, from: data)
    }
    func save(_ charge: ChargeReading, board: String?) {
        guard let board, let data = try? JSONEncoder().encode(charge) else { return }
        defaults.set(data, forKey: "plan.charge." + board)
    }
}

extension BoardSession {
    /// Forget board also removes what Plan learned about the board. CoastApp wires it to the plan it shows.
    func forgetsPlanLearning(in plan: PlanModel) {
        onForget = { [weak plan] board in plan?.forget(board: board) }
    }
}

extension PlanModel {
    /// Forget board in Garage: everything Plan learned about the board goes, from memory and storage. Its trip checks (the range band), its timed skate legs (the pace) and its saved charge. A planned trip
    /// still open for it can no longer teach it. Other boards keep theirs.
    func forget(board: String) {
        checks = TripCheckStore.forget(board, in: defaults)
        defaults.removeObject(forKey: Self.timingKey(board))
        defaults.removeObject(forKey: "plan.charge." + board)
        if var promise, promise.board == board {
            forget(&promise)
            keep(promise)
        }
    }
}

extension PlanRider {
    /// Reads the session’s public state. Nothing here changes the board.
    @MainActor
    init(_ session: BoardSession, saved: ChargeReading?, timing: [TimingCheck] = []) {
        let board = session.board
        let live = board.byte(.battery).flatMap { percent in board.dates[.battery].map { ChargeReading(percent: percent, date: $0) } }
        let ridden = session.lastRide.map { ChargeReading(percent: $0.remaining, date: $0.end) }
        // The dashboard's offline figure. Kept by the session, so it's current even if Plan never opened.
        let stored = session.demo ? nil : session.lastReading.flatMap { reading in
            reading.board == session.savedID ? ChargeReading(percent: reading.battery, date: reading.date) : nil
        }
        charge = ChargeReading.latest([live, saved, stored, ridden], at: .now)
        reserve = session.prefs.reserve
        mode = session.lastMode
        modes = session.modeSlots
        // Carries this board's trip checks as misses, so Plan and Board show one band.
        energy = session.rangeModel
        setup = session.prefs.setup
        pace = SkatePace(history: session.prefs.rides, source: session.rangeSource, setup: session.prefs.setup, timing: timing)
    }
}

/// The trip session tells the plan about its guided trip, whichever tab is showing.
extension PlanModel: TripPromising {
    func bind(ride: UUID, option: String, leg: Int, trip: UUID) {
        guard promise?.trip == trip else { return }
        bind(ride: ride, option: option, leg: leg)
    }

    func closed(trip: UUID, arrived: Bool) {
        guard promise?.trip == trip else { return }
        guideClosed(arrived: arrived)
    }

    /// Coast took a new route mid-trip (S22). The check stays, noted, and a skate leg is compared with its new way.
    func rerouted(trip: UUID, skating: (leg: Int, way: LegReroute)?) {
        guard var promise, promise.trip == trip else { return }
        promise.rerouted = true
        if let skating { promise.reroute(leg: skating.leg, skating.way) }
        keep(promise)
    }

    func arrival(riding ride: Ride) -> Arrival? { progress(ride) }
}
