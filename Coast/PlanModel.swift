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
        case .busy: "Apple Maps is busy. Try again in a minute."
        case .timeout: "Apple Maps took too long. Try again."
        }
    }
}

protocol RouteSource: Sendable {
    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute]
    func transitMinutes(from: Spot, to: Spot) async throws -> Double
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
    private static func request(_ from: Spot, _ to: Spot, _ type: MKDirectionsTransportType) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = item(from)
        request.destination = item(to)
        request.transportType = type
        return request
    }
    private static func item(_ spot: Spot) -> MKMapItem {
        MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: spot.lat, longitude: spot.lon)))
    }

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
        return try await calculate(from, to, .walking)
    }

    private func calculate(_ from: Spot, _ to: Spot, _ type: MKDirectionsTransportType) async throws -> [PlannedRoute] {
        try await Self.limited {
            let request = Self.request(from, to, type)
            request.requestsAlternateRoutes = type == .cycling
            // Cycling routes come back labelled .automobile, so transportType can’t be checked here.
            return try await MKDirections(request: request).calculate().routes.map { route in
                let points = UnsafeBufferPointer(start: route.polyline.points(), count: route.polyline.pointCount)
                return PlannedRoute(path: points.map { Spot(lat: $0.coordinate.latitude, lon: $0.coordinate.longitude) },
                                    miles: route.distance / 1609.344, notices: route.advisoryNotices)
            }
        }
    }

    func transitMinutes(from: Spot, to: Spot) async throws -> Double {
        try await Self.limited {
            let eta = try await MKDirections(request: Self.request(from, to, .transit)).calculateETA()
            // Includes the wait for the first departure.
            return max(eta.expectedTravelTime, eta.expectedArrivalDate.timeIntervalSinceNow) / 60
        }
    }

    private static func limited<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: work)
            group.addTask { try await Task.sleep(for: .seconds(15)); throw PlanFailure.timeout }
            defer { group.cancelAll() }
            return try await group.next()!
        }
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
            let subway = ScheduleStore.load("PlanSubway", bundle: bundle), bus = ScheduleStore.load("PlanBus", bundle: bundle)
            return PlanData(streets: file("PlanStreets").flatMap { try? StreetMap(data: $0) },
                            terrain: file("PlanElevation").flatMap(Terrain.init),
                            transit: TransitMap(subway: subway, bus: bus, at: date),
                            subwayExpired: subway?.covers(date) != true, busExpired: bus?.covers(date) != true)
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
    /// Judged over the longest timed option, so the banner and the ice ruling cover the last leg of every trip.
    private(set) var context = TripContext()
    let credit: WeatherCredit?
    let created: Date
    let subwayExpired: Bool
    let busExpired: Bool

    private(set) var options: [TripOption] = []
    private(set) var best: String?
    private(set) var reason = ""
    private(set) var updated: Date
    private(set) var live = LiveTransit()

    init(detailed: [TripOption], compared: [TripOption], window: TripWindow, credit: WeatherCredit?, created: Date,
         subwayExpired: Bool, busExpired: Bool) {
        self.detailed = detailed
        self.compared = compared
        self.window = window
        context = window.context(at: created, minutes: 0)
        self.credit = credit
        self.created = created
        self.subwayExpired = subwayExpired
        self.busExpired = busExpired
        updated = created
    }

    var rides: [TransitRide] { (options.isEmpty ? detailed : options).flatMap(\.draft.rides) }

    /// New battery, mode or train times, with no new routes.
    mutating func update(_ rider: PlanRider, mode: Int?, live: LiveTransit, at now: Date) {
        let timed = detailed.map { $0.timed(rider, mode: mode, live: live, at: now) }
        let others = compared.map { $0.timed(rider, mode: mode, live: live, at: now) }
        context = window.context(at: now, minutes: timed.filter(\.running).map(\.minutes).max() ?? 0)
        var ranked = TripScore.ranked(timed, context)
        // Without steps it only helps when Coast found nothing close.
        if let apple = ranked.first(where: { $0.kind == .apple }),
           ranked.contains(where: { $0.kind == .transit && $0.minutes < apple.minutes + 5 }) { ranked.removeAll { $0.kind == .apple } }
        // Keep the skate even when it's ruled out, so the rider can see why.
        let skate = timed.filter { option in option.kind == .skate && !ranked.contains { $0.id == option.id } }
        options = Self.distinct(ranked) + skate
        best = ranked.first?.id
        reason = ranked.first.map { TripScore.reason($0, among: options + others, context) }
            ?? (context.weather?.road == .ice ? "Streets may be icy. Don’t skate." : "Not enough battery to skate there.")
        updated = now
        self.live = live
    }

    func shortcut(_ option: TripOption) -> String? { TripScore.shortcut(option, among: detailed.isEmpty ? [] : options + compared) }

    /// Live times can turn two options into the same trains. Show the better one, and four in all.
    private static func distinct(_ ranked: [TripOption]) -> [TripOption] {
        var seen: Set<String> = []
        return Array(ranked.filter { option in
            guard option.kind == .transit else { return true }
            return seen.insert("\(option.walkMiles > 0)" + option.rides.map(\.line).joined(separator: "/")).inserted
        }.prefix(5))
    }
}

/// Gathers routes, weather and schedules for one trip.
struct TripPlanner: Sendable {
    var routes: any RouteSource = AppleRoutes()
    var forecast: any ForecastSource = BestForecast.shared
    var live: any LiveSource = RelayTransit.configured.map { RelayTransit(base: $0) } ?? NoLiveTimes()
    /// The planner's clock. Always the real time in release builds; debug UI tests can start it at a set hour.
    var now: @Sendable () -> Date = { .now }
    static let farthestSkate = 25.0

    func plan(from start: Spot, to end: Spot, rider: PlanRider, mode: Int? = nil, data: PlanData, at now: Date) async throws -> TripPlan {
        let straight = start.miles(to: end)
        async let weatherResult = try? forecast.hours(at: start, around: now)
        async let transitResult = result { try await routes.transitMinutes(from: start, to: end) }
        async let skateResult: Result<[PlannedRoute], PlanFailure> = straight > Self.farthestSkate
            ? .failure(.noRoute) : result { try await routes.routes(from: start, to: end, walking: false) }
        let speed = rider.pace.mph(mode: mode ?? rider.mode ?? 2)
        async let found = straight > 0.4 ? Self.search(data.transit, from: start, to: end, at: now, mph: speed) : []

        let drafts = await found
        let times = await live.update(LiveTransit(), for: drafts.flatMap(\.draft.rides), at: now)
        let (hours, credit) = await weatherResult ?? ([], nil)
        // A first guess for choosing routes. `TripPlan.update` judges again over the timed options.
        let window = TripWindow(hours: hours, start: start, end: end, estimate: max(10, straight * 1.3 / speed * 60) * 60)
        let context = window.context(at: now, minutes: 0)
        let weather = context.weather

        var detailed: [TripOption] = []
        let skate = await skateResult
        if let found = try? skate.get() {
            let candidates = found.map { skating($0, from: start, to: end, data: data, weather: weather).timed(rider, mode: mode, live: times, at: now) }
            func order(_ option: TripOption) -> Double { TripScore.cost(option, context) ?? option.minutes + 1000 }
            if let chosen = candidates.min(by: { order($0) < order($1) }) { detailed.append(chosen) }
        }
        // Real streets for the leading options only.
        let leading = TripScore.ranked(drafts.map { $0.timed(rider, mode: mode, live: times, at: now) }, context)
        var chosen = Array(leading.prefix(4))
        if let walk = leading.first(where: { $0.walkMiles > 0 }), !chosen.contains(where: { $0.id == walk.id }) { chosen.append(walk) }
        detailed += await withTaskGroup(of: TripOption.self) { group in
            for option in chosen { group.addTask { await detail(option, data: data, weather: weather) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let transit = await transitResult
        if let minutes = try? transit.get(), minutes > 0 { detailed.append(TripOption(id: "apple", kind: .apple, fixedMinutes: minutes)) }
        try Task.checkCancellation()
        guard !detailed.isEmpty else {
            if case .failure(let failure) = skate { throw failure }
            throw PlanFailure.noRoute
        }
        var plan = TripPlan(detailed: detailed, compared: drafts.filter { draft in !chosen.contains { $0.id == draft.id } }, window: window,
                            credit: credit, created: now, subwayExpired: data.subwayExpired, busExpired: data.busExpired)
        plan.update(rider, mode: mode, live: times, at: now)
        return plan
    }

    @concurrent private static func search(_ map: TransitMap?, from start: Spot, to end: Spot, at now: Date, mph: Double) async -> [TripOption] {
        map.map { TransitOptions.find($0, from: start, to: end, at: now, skateMPH: mph) } ?? []
    }

    private func result<T: Sendable>(_ work: @Sendable () async throws -> T) async -> Result<T, PlanFailure> {
        do { return .success(try await work()) } catch { return .failure(PlanFailure(error)) }
    }

    private func conditions(_ path: [Spot], data: PlanData, weather: RideWeather?) -> TripConditions {
        let hills = data.terrain?.climb(along: path)
        let bearing = path.first.flatMap { a in path.last.map { a.bearing(to: $0) } } ?? 0
        return TripConditions(climb: hills?.up ?? 0, descent: hills?.down ?? 0, celsius: weather?.celsius,
                              headwindMPH: weather?.headwind(bearing: bearing) ?? 0)
    }

    private func quality(_ route: PlannedRoute, _ data: PlanData) -> RouteQuality? {
        guard let start = route.path.first, data.terrain?.contains(start) == true else { return nil }
        return data.streets?.quality(of: route.path)
    }

    private func skating(_ route: PlannedRoute, from start: Spot, to end: Spot, data: PlanData, weather: RideWeather?) -> TripOption {
        let move = TransitMove(from: start, to: end, toward: "", miles: route.miles, minutes: 0, quality: quality(route, data))
        var option = TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [.move(move)], extraFares: 0))
        option.paths = [TripPath(spots: route.path, style: .skate)]
        option.notices = route.notices
        option.conditions = conditions(route.path, data: data, weather: weather)
        return option
    }

    /// Replaces straight-line guesses with street routes. A leg that fails keeps its guess.
    private func detail(_ option: TripOption, data: PlanData, weather: RideWeather?) async -> TripOption {
        var draft = option.draft, paths: [TripPath] = [], notices: [String] = []
        var total = TripConditions(celsius: weather?.celsius), wind = 0.0
        for index in draft.steps.indices {
            switch draft.steps[index] {
            case .ride(let ride): paths.append(TripPath(spots: ride.path, style: .ride(ride.line)))
            case .move(var move):
                guard !move.inStation else { continue }
                var path = [move.from, move.to]
                if move.from.miles(to: move.to) > 0.05,
                   let route = try? await routes.routes(from: move.from, to: move.to, walking: move.walking).first {
                    move.miles = route.miles
                    move.quality = move.walking ? nil : quality(route, data)
                    path = route.path
                    notices += route.notices
                }
                draft.steps[index] = .move(move)
                paths.append(TripPath(spots: path, style: move.walking ? .walk : .skate))
                if !move.walking {
                    let leg = conditions(path, data: data, weather: weather)
                    total.climb += leg.climb
                    total.descent += leg.descent
                    wind += leg.headwindMPH * move.miles
                }
            }
        }
        var result = TripOption(id: option.id, kind: .transit, draft: draft)
        if result.skateMiles > 0 { total.headwindMPH = wind / result.skateMiles }
        result.conditions = total
        result.paths = paths
        result.notices = Array(Set(notices)).sorted()
        return result
    }
}

@MainActor @Observable
final class PlanModel {
    enum Phase: Equatable { case empty, locating, planning, ready, failed(String), needsStart(String) }
    let locator = PlanLocator()
    let search = PlanSearch()
    private(set) var data: PlanData?
    private(set) var phase = Phase.empty
    private(set) var plan: TripPlan?
    private(set) var destination: PlanPlace?
    private(set) var origin: PlanPlace?
    var selected: String?
    /// A ride mode being compared. It never changes the board.
    private(set) var preview: Int?
    private(set) var promise: TripPromise?
    private(set) var checks: [TripCheck]
    /// A copy of the board's state, so drawing the screen doesn't rebuild the range model.
    private(set) var rider = PlanRider()
    /// A search result being looked up.
    private(set) var resolving = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private let planner: TripPlanner
    @ObservationIgnored private let defaults: UserDefaults

    init(planner: TripPlanner = TripPlanner(), defaults: UserDefaults = .standard) {
        self.planner = planner
        self.defaults = defaults
        checks = Self.read([TripCheck].self, "plan.checks", defaults) ?? []
        promise = Self.read(TripPromise.self, "plan.promise", defaults)
    }

    var option: TripOption? { plan?.options.first { $0.id == selected } ?? plan?.options.first }
    /// Where live times come from, for trip guidance.
    var liveSource: any LiveSource { planner.live }
    /// The planner's clock, for trip guidance and departure times.
    var clock: @Sendable () -> Date { planner.now }

    func load() async {
        if data == nil { data = await PlanData.load() }
        guard let relay = planner.live as? RelayTransit, await ScheduleStore.refresh(relay, at: .now) else { return }
        data = await PlanData.load()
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
                // The battery or preview may have changed while routes loaded.
                result.update(self.rider, mode: preview, live: result.live, at: planner.now())
                show(result)
                phase = .ready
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
        // Follow the best option until the rider picks one.
        let following = selected == nil || selected == plan?.best
        plan = new
        if following || !new.options.contains(where: { $0.id == selected }) { selected = new.best ?? new.options.first?.id }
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
        // A board with fewer modes than the one being compared.
        if let preview, rider.modes?.contains(preview) == false { self.preview = nil }
    }

    func preview(_ mode: Int) {
        preview = mode == rider.mode ? nil : mode
        recalculate()
    }

    private func recalculate() {
        guard var next = plan else { return }
        next.update(rider, mode: preview, live: next.live, at: planner.now())
        show(next)
    }

    /// Failed live refreshes in a row, for backoff.
    private(set) var refreshFailures = 0
    /// Seconds until the next refresh: 30, doubling after each failure up to 5 minutes, as in trip guidance.
    var refreshDelay: Double { min(300, 30 * pow(2, Double(min(refreshFailures, 4)))) }

    /// Called while a plan is on screen, every `refreshDelay` seconds. A plan with no train or bus fetches nothing.
    func refreshTimes() async {
        guard phase == .ready, let current = plan else { return }
        if planner.now().timeIntervalSince(current.created) > 600 { refresh(); return }
        guard !current.rides.isEmpty else { return }
        let live = await planner.live.update(current.live, for: current.rides, at: planner.now())
        guard !Task.isCancelled, phase == .ready, var next = plan, next.created == current.created else { return }
        refreshFailures = live.isNewer(than: current.live) ? 0 : refreshFailures + 1
        next.update(rider, mode: preview, live: live, at: planner.now())
        show(next)
    }

    /// Plans again, from the rider's new position when the trip starts there. Keeps the old plan on screen meanwhile.
    func refresh() {
        guard destination != nil, phase == .ready else { return }
        if origin?.isHere == true { locate() } else { phase = .planning }
    }

    // MARK: Promises and results

    /// Call when a recorded ride starts.
    func began(_ ride: Ride) {
        guard let option, let battery = option.battery, option.skateMiles > 0.3, battery.mode == ride.mode else { promise = nil; return }
        promise = TripPromise(start: ride.start, miles: option.skateMiles, mode: battery.mode, usage: battery.usage, minutes: option.skateMinutes)
        write(promise, "plan.promise")
    }

    /// Call when it ends. The saved ride shows how close the plan was.
    func ended(_ rides: [Ride]) {
        guard let promise else { return }
        if let ride = rides.first(where: { abs($0.start.timeIntervalSince(promise.start)) < 1 }), let check = promise.check(ride) {
            checks = (checks + [check]).suffix(20)
            write(checks, "plan.checks")
        }
        self.promise = nil
        defaults.removeObject(forKey: "plan.promise")
    }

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

extension PlanRider {
    /// Reads the session’s public state. Nothing here changes the board.
    @MainActor
    init(_ session: BoardSession, saved: ChargeReading?, checks: [TripCheck] = []) {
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
        energy = session.rangeModel
        energy?.misses = checks.map(\.miss)
        pace = SkatePace(history: session.prefs.rides, source: session.rangeSource, setup: session.prefs.setup)
    }
}
