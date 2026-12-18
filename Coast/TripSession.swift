import ActivityKit
import Foundation
import Observation

/// Where navigation goes on the Watch. `WatchSender` is the real one; tests use a fake.
@MainActor
protocol NavSending: AnyObject {
    func send(nav: WatchNav)
}

/// Starts the Coast Watch app's workout for a guided trip. Production asks HealthKit's
/// `startWatchApp(with:)`, which launches or wakes the Watch app with the configuration; the Watch reuses a ride
/// workout already running and never starts a second.
@MainActor
protocol TripWorkoutStarting: AnyObject {
    /// A Watch is paired with this iPhone. Read from WatchConnectivity alone, never HealthKit.
    var paired: Bool { get }
    /// The Coast Watch app is on the paired Watch. Read from WatchConnectivity alone.
    var installed: Bool { get }
    /// Health available, a paired Watch with Coast installed, and saving workouts not denied.
    var ready: Bool { get }
    /// Skating sports when the trip has a skate leg, else walking; outdoor. False when the Watch app didn't start.
    func start(skating: Bool) async -> Bool
}

/// The plan's promise for a guided trip. `PlanModel` is the real one; the app owns it, so a trip resumed after a
/// relaunch binds its rides and closes its promise without the Plan tab. Each call names its trip, and a promise for
/// another trip ignores it.
@MainActor
protocol TripPromising: AnyObject {
    /// A ride recording skate leg `leg` (counting skate legs from 0) of `option`.
    func bind(ride: UUID, option: String, leg: Int, trip: UUID)
    /// The rider took another way: the promised one no longer describes the trip.
    func switched(trip: UUID)
    /// The trip closed. Only an arrived trip is compared.
    func closed(trip: UUID, arrived: Bool)
    /// Coast took a new route on its own. The check stays, noted as rerouted (S22). On a skate leg (counting skate
    /// legs from 0), the leg is compared with its new way from here.
    func rerouted(trip: UUID, skating: (leg: Int, way: LegReroute)?)
    /// Battery left at the destination while `ride` records a leg of the promised trip: the Plan's own figure.
    func arrival(riding ride: Ride) -> Arrival?
}

/// Apple's transit arrival from where the rider is now, for the re-check before boarding.
@MainActor
protocol AppleTransitChecking: AnyObject {
    /// Apple Maps' expected arrival by transit at `to`, leaving at `leaving`, from the current location. Nil when Apple
    /// gives no time, fails or is throttled.
    func transitArrival(to: Spot, leaving: Date) async -> Date?
    /// The one-tap handoff: Apple Maps' transit directions from the current location to `to`.
    func handoff(to: Spot, name: String) -> DirectionsHandoff
}

/// The haptic and notification for a trip that ends on its own (S22). `SystemTripAlerts` is the real one.
@MainActor
protocol TripAlerting: AnyObject {
    func haptic(success: Bool)
    /// Posted only if the rider allows notifications.
    func notify(_ body: String)
}

/// The followed trip, from Start to End or arrival. Owns the trip's one location stream, the route
/// follower for the current street leg, spoken turns, the trip Live Activity and the Watch's navigation.
/// `TripGuide` still owns legs and ride boundaries; nothing here writes to the board. A recording ride
/// runs its own `RideGPS` and is never restarted by anything here.
@MainActor @Observable
final class TripSession {
    private(set) var guide: TripGuide?
    /// The accepted street routes, by leg number. Changed by an automatic reroute or a new way, never by a view.
    private(set) var routes: [Int: FrozenRoute] = [:]
    private(set) var navigator = Navigator.coast
    private(set) var follower: RouteFollower?
    /// Bumped on every leg change, accepted route or navigator switch.
    private(set) var revision = 0
    /// A launch failure, said once under the banner.
    private(set) var problem: String?
    /// A trip Coast was closed during, offered once at launch.
    private(set) var resumable: TripSnapshot?
    /// Stops passed on the current train or bus, from fixes near its stops. Zero when unknown.
    private(set) var stopsPassed = 0
    let voice: TurnVoice
    let recovery = RouteRecovery()
    /// Why the trip ended on its own, and until when Resume is offered (S22).
    struct Ending: Equatable {
        let reason: TripMonitor.Reason
        let at: Date
        var resumable: Bool
        var until: Date { at + TripSession.resumeWindow }
    }
    private(set) var ending: Ending?
    /// "New route · 2 min longer" after a reroute, or "L running 6 min late · arrive 2:15 AM" after new live times,
    /// shown for a minute.
    struct RouteNote: Equatable { let text: String; let at: Date }
    private(set) var note: RouteNote?
    /// One line in the trip view when a paired Watch has no workout to keep this trip's turns on the wrist (S18).
    /// Never on a phone without a Watch.
    private(set) var watchNote: String?
    static let watchOpenNote = "Watch turns need the Coast Watch app open."
    /// With no Coast Watch app there's nothing to open.
    static let watchInstallNote = "Install the Coast Watch app for turns on your wrist."
    /// Starts the Watch workout for a trip. Nil in previews.
    @ObservationIgnored var workouts: (any TripWorkoutStarting)?
    /// "Track trips as Watch workouts", read at each Start so a change applies from the next trip. Nil in Demo, which
    /// opens no workout and doesn't fix the trip's choice either.
    @ObservationIgnored var tracksTrips: () -> Bool? = { true }
    /// This trip is a Watch workout: the setting was on at Start and the Watch app started.
    @ObservationIgnored private var workout = false
    /// This start's try at the Watch workout, in tenths of a second since the trip began: a Resume of the same trip is a
    /// new attempt, and the answer to an earlier one is ignored. Sent with the trip's packets.
    @ObservationIgnored private var attempt: Int?
    /// "Track trips as Watch workouts", fixed at the trip's first Start: Resume, after an end or a relaunch, keeps it. A change applies from the next trip.
    @ObservationIgnored private var consent: (trip: UUID, tracks: Bool)?
    /// Whether this trip asked the Watch for its workout, and whether the Watch has said it runs.
    @ObservationIgnored private var launched = false
    /// The rider handed the rest of the trip to another app: Apple's transit, or a missed connection's recovery.
    /// Until they follow in Coast again or a leg brings Coast back, Coast's own runs are neither fetched nor spoken of:
    /// they contradict the way the rider chose.
    @ObservationIgnored private var restElsewhere = false
    /// The start of the guide's ride on a trip without a Watch workout. It keeps that choice after the trip.
    @ObservationIgnored private var quietRide: Date?
    /// When the guide asked for a ride with trip workouts Off, until that start lands or fails. The start can land after
    /// the rider taps "I've arrived" or closes the trip, and its ride still carries the choice.
    @ObservationIgnored private var quietStart: Date?
    /// The board takes a start's odometer reading only within 6 s of asking (`BoardSession.boundaryReceived`); this
    /// adds room for the hops to the main actor. A start not landed by then failed, so a later ride is the rider's own.
    static let quietStartFor: TimeInterval = 10
    @ObservationIgnored private var watchRuns = false
    /// "Apple Maps now 6 min faster", before boarding (S21): minutes Apple would save. Shown with Open in Maps; Coast
    /// never switches on its own.
    private(set) var appleFaster: Int?
    /// Set by the app for guided trips. Nil: no re-check.
    @ObservationIgnored weak var apple: (any AppleTransitChecking)?
    /// The timetable for a resumed trip's re-timing. Tests give a fixed one.
    @ObservationIgnored var loadSchedule: @MainActor () async -> (any ScheduleSource)? = { await TransitMap.load(at: .now) }
    /// The live fetch in flight, and the resumed trip's timetable load. Tests await them.
    @ObservationIgnored private(set) var fetching: Task<Void, Never>?
    @ObservationIgnored private(set) var loading: Task<Void, Never>?
    @ObservationIgnored private(set) var checking: Task<Void, Never>?
    /// When live times are fetched next, on the trip's one timer (S23).
    @ObservationIgnored private(set) var refreshAt: Date?
    /// When the live time on the Lock Screen and Watch stops being live: its feed's expiry, also the Live Activity's
    /// stale date. Underground nothing else redraws them.
    @ObservationIgnored private var staleAt: Date?
    /// A live notice's Lock Screen alert, waiting for the next publish. Off screen it goes out even with turn voice off:
    /// the haptic can't play there, and the alert is all the rider would feel.
    @ObservationIgnored private var noticeAlert: AlertConfiguration?
    @ObservationIgnored private var appleAsked = Date.distantPast
    /// Apple's check runs at most this often.
    static let appleEvery: TimeInterval = 120
    /// Apple must save at least this much to be offered.
    static let appleBetter: TimeInterval = 5 * 60
    /// When the one timer wakes next: a turn pause, the trip's deadline, the end of Resume or the arrived screen's close.
    private(set) var wakeAt: Date?

    @ObservationIgnored let location: any TripLocating
    @ObservationIgnored private let activity: TripActivity
    @ObservationIgnored private weak var watch: (any NavSending)?
    @ObservationIgnored private let store: TripStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let routeSource: any FollowRouteSource
    @ObservationIgnored let clock: () -> Date
    @ObservationIgnored var metric: () -> Bool = { false }
    /// Set by the app. Told about every guided trip this session runs, started or resumed.
    @ObservationIgnored weak var promises: (any TripPromising)?
    @ObservationIgnored private var leg = -1
    @ObservationIgnored private var live = false
    @ObservationIgnored private var wake: Task<Void, Never>?
    @ObservationIgnored private var monitor: TripMonitor?
    /// Drops fixes from before Start, from the future, stale or out of order, before anything sees them.
    @ObservationIgnored private var fresh = FreshFixes(since: .distantPast)
    /// A resume with no recent fix to ask from owes a reroute: settled by joining the line or by a request the gate
    /// admits, never by a fix that can't tell the street.
    @ObservationIgnored private var pendingReroute = false
    /// Coast was away: the trip monitor's progress counts again from the first good fix.
    @ObservationIgnored private var rebasing = false
    @ObservationIgnored private(set) var gate = RerouteGate()
    @ObservationIgnored private var closeAt: Date?
    @ObservationIgnored private var savedAt = Date.distantPast
    @ObservationIgnored private let alerts: any TripAlerting
    /// Traffic and rough-surface weight of a route, as Plan picks a skate leg's streets. Set by the app.
    /// Plan's clock for ranking a reroute's alternates, with what the plan has loaded now.
    @ObservationIgnored var ranking: () -> RerouteRanking = { RerouteRanking() }
    /// Apple Maps' pause after it throttles, shared with Plan's requests.
    @ObservationIgnored var maps = MapsPause.shared
    /// With the old route kept after a reroute: Apple's way back, and where on it and on the route the two join. Kept
    /// until the rider is back on route, a new route lands or the leg changes.
    @ObservationIgnored private var joining: (leg: Int, way: RouteIndex, lead: Double, merge: Double)?
    @ObservationIgnored private var sequence: Int64 = 0
    @ObservationIgnored private var lastNav: WatchNav?
    /// Bumped to drop an observation of the board session that belongs to a closed trip.
    @ObservationIgnored private var observing = 0
    /// Coast is on screen, passed to each trip's guide.
    @ObservationIgnored private var foreground = true {
        didSet { guide?.foreground = foreground }
    }

    static let navigatorKey = "trip.navigator"
    /// Resume is offered this long after a trip ends on its own.
    nonisolated static let resumeWindow: TimeInterval = 600
    /// The arrived screen closes itself after this.
    static let arrivedFor: TimeInterval = 60
    /// The note under the banner after a reroute.
    static let noteFor: TimeInterval = 60
    /// How often the resume file follows the trip monitor between leg changes.
    static let saveEvery: TimeInterval = 30

    init(location: any TripLocating, voice: TurnVoice, activity: TripActivity, watch: (any NavSending)?, store: TripStore,
         routes: any FollowRouteSource = AppleFollowRoutes(), defaults: UserDefaults = .standard,
         alerts: any TripAlerting = SystemTripAlerts(), clock: @escaping () -> Date = { .now }) {
        self.location = location
        self.voice = voice
        self.activity = activity
        self.watch = watch
        self.store = store
        self.defaults = defaults
        self.routeSource = routes
        self.alerts = alerts
        self.clock = clock
        voice.clock = clock
        // Low Power Mode turned on or off: the next live fetch is timed again. Posted on any thread.
        // The session lives as long as the app, so the observer stays.
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.retime() }
        }
    }

    /// The last navigator the rider picked. Coast until they pick another.
    var preferred: Navigator { defaults.string(forKey: Self.navigatorKey).flatMap(Navigator.init) ?? .coast }

    var active: Bool { guide?.state == .active }
    var canResume: Bool { ending?.resumable == true }
    var rerouteNote: String? { note.flatMap { clock().timeIntervalSince($0.at) < Self.noteFor ? $0.text : nil } }
    var followed: FrozenRoute? { guide.flatMap { routes[$0.leg.id] } }
    /// A ride the guide asked for belongs to the trip. With the trip's workouts off, "Start with iPhone rides" doesn't
    /// open the Watch workout for it. A ride the rider starts on their own stays theirs.
    var guidedRideWithoutWorkout: Bool {
        guard live, let guide, let consent, consent.trip == guide.id, !consent.tracks else { return false }
        return guide.wantsRide || guide.recording
    }
    var external: Bool { navigator != .coast }
    /// The rest of the trip is in Maps: the phone's step card shows that, with no step haptic or announcement of Coast's
    /// own legs.
    var restInMaps: Bool { silent }

    /// Marks a packet's ride with the trip's workout choice: false for the guide's ride on a trip whose workouts are
    /// off, in every packet for that ride, reconnects and the time after the trip included, so neither the phone's
    /// launcher nor the Watch's own join opens a workout for it. Other rides carry nothing.
    func stampRide(_ packet: inout WatchPacket) {
        guard let ride = packet.rideStart else { return }
        if guidedRideWithoutWorkout {
            quietRide = ride
            quietStart = nil
        } else if let asked = quietStart, ride >= asked, clock() <= asked + Self.quietStartFor {
            // The guide's own start, landing after the trip stopped guiding.
            quietRide = ride
            quietStart = nil
        }
        packet.rideWorkout = ride == quietRide ? false : nil
    }

    // MARK: Lifecycle

    /// From the foreground, after the rider picked how to navigate. An external navigator opens separately.
    func start(_ guide: TripGuide, routes: [Int: FrozenRoute], navigator: Navigator, remembers: Bool = true,
               monitor: TripMonitor? = nil, gate: RerouteGate = RerouteGate()) {
        if live { stop(arrived: false) }
        if canResume { settleEnded() }
        self.guide = guide
        self.monitor = monitor ?? guide.destinationSpot.map {
            TripMonitor(from: guide.fix?.spot ?? guide.origin ?? $0, to: $0, started: guide.started, planned: guide.planned())
        }
        self.gate = gate
        ending = nil
        note = nil
        closeAt = nil
        self.routes = routes
        self.navigator = navigator
        restElsewhere = false
        // An older trip's start still waiting is not this trip's.
        quietStart = nil
        if remembers { remember(navigator) }
        resumable = nil
        problem = nil
        recovery.cancel()
        voice.reset()
        live = true
        leg = -1
        // Numbered from the trip's own start, so a resumed trip's packets follow the ones the Watch already has.
        sequence = tenths
        let trip = guide.id
        guide.claimed = { [weak self] ride, option, leg in self?.promises?.bind(ride: ride, option: option, leg: leg, trip: trip) }
        guide.foreground = foreground
        guide.begin()
        // A start can land before anything else runs. From here on the board session is followed by the model.
        guide.sync()
        observeBoard()
        fresh = FreshFixes(since: clock())
        pendingReroute = false
        rebasing = false
        location.onFixes = { [weak self] fixes in self?.ingest(fixes) }
        beginWorkout(guide)
        appleFaster = nil
        appleAsked = .distantPast
        // The plan's times are fresh when the trip starts, so the first refresh waits.
        fetchedAt = clock()
        refreshAt = guide.refreshes ? clock() + refreshDelay(guide) : nil
        activity.start(state, at: clock(), deadline: deadline)
        refresh()
        armWake()
    }

    /// The chooser: what Coast keeps, what each app would get for the first leg, and the last pick if it can
    /// still open. Google only when installed. Legs with no street route are named before Start.
    func choices(_ guide: TripGuide, routes: [Int: FrozenRoute], opener: any MapsOpening)
        -> (preferred: Navigator, coast: String, maps: DirectionsHandoff, google: DirectionsHandoff?) {
        func handoff(_ app: Navigator) -> DirectionsHandoff {
            DirectionsHandoff(app: app, leg: guide.leg, route: routes[guide.leg.id], along: nil, here: nil, waypoints: opener.waypoints)
        }
        let google = opener.hasGoogle ? handoff(.google) : nil
        let streets = guide.legs.filter(\.needsStreetRoute), missing = streets.filter { routes[$0.id] == nil }
        let none = "No street directions for \(missing.map(\.title).formatted(.list(type: .and)))."
        let coast = missing.isEmpty ? Self.keeps : missing.count == streets.count ? none : "\(Self.keeps) \(none)"
        // Coast routed the trains and buses itself, so it guides them by default; Maps stays one tap away (S21 item 8).
        let pick = guide.legs.contains { $0.kind == .ride } ? .coast : preferred
        return (pick == .google && google == nil ? .coast : pick, coast, handoff(.apple), google)
    }

    static let keeps = "Keeps this exact route."

    /// From the chooser. Coast keeps the trip either way; another app opens for the first leg, and only
    /// a pick that opened is remembered.
    func start(_ guide: TripGuide, routes: [Int: FrozenRoute], choosing navigator: Navigator, opener: any MapsOpening) async {
        start(guide, routes: routes, navigator: .coast, remembers: navigator == .coast)
        await handOff(to: navigator, opener: opener)
    }

    /// At launch: removes a trip activity left by a closed Coast, and offers that trip again.
    func loadResumable() {
        guard !live else { return }
        activity.sweep()
        resumable = store.load(at: clock())
        // A trip that ended on its own is kept only while Resume is offered; after that its promise closes unchecked.
        // The offer on screen lapses with it.
        if let until = offerUntil, clock() >= until { expireOffer() }
        armWake()
    }

    /// When the launch offer for a trip that ended on its own lapses: the end of its Resume window.
    private var offerUntil: Date? { resumable?.ended.map { $0.at + Self.resumeWindow } }

    /// The offer lapsed: it goes from the screen, the promise closes unchecked and the file goes.
    private func expireOffer() {
        guard let snapshot = resumable, let ended = snapshot.ended else { return }
        resumable = nil
        store.clear()
        promises?.closed(trip: snapshot.id, arrived: false)
        // The Watch may never have heard the end: tell it again, so its workout can't run on. Resume has lapsed, so no
        // tap.
        endWatch(snapshot, text: "Trip ended · \(ended.reason.text)", tap: nil)
    }

    /// The last word to the Watch about a trip Coast no longer has on screen: ended, its workout too.
    private func endWatch(_ snapshot: TripSnapshot, text: String, tap: WatchNav.Tap.Kind?) {
        guard let watch, snapshot.workout == true else { return }
        let now = clock()
        watch.send(nav: .end(trip: snapshot.id, sequence: Int64(max(1, now.timeIntervalSince(snapshot.started) * 10)), at: now,
                             text: text, tap: tap.map { WatchNav.Tap(id: "end", kind: $0) }, workout: true, attempt: nil))
    }

    func resume(control: any TripRideControl, source: any LiveSource) {
        guard let snapshot = resumable else { return }
        // A tap on an offer whose window passed while Coast slept resumes nothing.
        if let until = offerUntil, clock() >= until {
            expireOffer()
            armWake()
            return
        }
        let guide = TripGuide(option: snapshot.option, alternatives: [], destination: snapshot.destination, live: LiveTransit(),
                              control: control, source: source, clock: clock, id: snapshot.id)
        guide.resume(at: snapshot.leg, started: snapshot.started, legStarted: snapshot.legStarted, platform: snapshot.platform,
                     exclusions: snapshot.exclusions ?? [])
        if let tracks = snapshot.tracks { consent = (snapshot.id, tracks) }
        // Ended on its own, then Coast was killed: the rider's Resume is the one Resume would have given on screen.
        if let ended = snapshot.ended {
            self.guide = guide
            routes = snapshot.routes
            resumable = nil
            monitor = snapshot.monitor
            gate = snapshot.gate ?? RerouteGate()
            guide.end()
            ending = Ending(reason: ended.reason, at: ended.at, resumable: true)
            resumeEnded()
            return
        }
        // The deadline first: a trip that ran out while Coast was closed ends here, with no ride and no Watch turns.
        let now = clock()
        if let monitor = snapshot.monitor, let reason = monitor.check(guide.moment(at: now)) {
            let at = min(now, monitor.deadline(guide.moment(at: snapshot.saved)))
            self.guide = guide
            routes = snapshot.routes
            // Resume keeps the trip's requests so far: the 12 are a trip's, not a launch's.
            gate = snapshot.gate ?? RerouteGate()
            self.monitor = monitor
            resumable = nil
            guide.end()
            ending = Ending(reason: reason, at: at, resumable: now < at + Self.resumeWindow)
            // The Watch's workout for this trip ends with it.
            workout = snapshot.workout == true
            sendWatch(ended: true)
            // Kept, as after any end on its own, so a second kill inside the 10 min still offers Resume.
            if canResume {
                store.save(TripSnapshot(guide, routes: routes, navigator: navigator, at: now, monitor: monitor, gate: gate,
                                        ended: .init(reason: reason, at: at), workout: workout, tracks: consent?.tracks))
            } else {
                store.clear()
            }
            if !canResume { promises?.closed(trip: guide.id, arrived: false) }
            armWake()
            return
        }
        // Another navigator had the turns. Coast follows on return, as after "Follow in Coast".
        start(guide, routes: snapshot.routes, navigator: .coast, remembers: false, monitor: snapshot.monitor, gate: snapshot.gate ?? RerouteGate())
        // Coast was closed for a while: if the rider is now far from the route, the first fix that can tell asks for a
        // new one.
        pendingReroute = followed != nil
        rebasing = pendingReroute
        reloadTimes(guide)
    }

    /// The live times were lost with Coast: the timetable comes back for the rides still ahead, then a fetch at once.
    private func reloadTimes(_ guide: TripGuide) {
        guard guide.legs[guide.index...].contains(where: { $0.kind == .ride }) else { return }
        let load = loadSchedule
        loading = Task { [weak self] in
            let schedule = await load()
            guard let self, self.guide === guide, guide.state == .active else { return }
            if let schedule { guide.adopt(schedule) }
            self.loading = nil
            self.fetchLive()
            self.publish()
        }
    }

    /// Resume after an automatic end, within 10 min: follows again from here on a new route, the same trip and
    /// promise. A skate leg offers its ride; nothing starts one without a tap.
    func resumeEnded() {
        guard let guide, guide.state == .ended, let ending, ending.resumable else { return }
        let now = clock()
        guard now < ending.until else { settleEnded(); return }
        guard let monitor = rebasedMonitor(guide) else { return }
        let here = recentSpot(guide)
        // Only a fix that can tell the street says where to ask from.
        let street = guide.fix.flatMap { here != nil && (0...RouteFollower.worstAccuracy).contains($0.accuracy) ? $0.spot : nil }
        self.ending = nil
        guide.reopen()
        start(guide, routes: routes, navigator: .coast, remembers: false, monitor: monitor, gate: gate)
        // Relaunched, the trip has no timetable yet: the rides ahead get it back, and the run boarded is found again in
        // it from here.
        if guide.live.schedule == nil { reloadTimes(guide) }
        guard followed != nil else { return }
        // Owed until a request is admitted or the follower joins, so a gate still backing off leaves a pointer, not a
        // stranded follower.
        pendingReroute = true
        rebasing = here == nil
        guard let street else { return }
        if mayReroute() {
            pendingReroute = false
            reroute(from: street)
        } else {
            recovery.back()
        }
    }

    /// The Watch workout for this trip, when the setting was on at its first Start. Off, nothing
    /// reaches HealthKit: no readiness check, no launch, no permission request. Without one, the trip view says so in
    /// a line, but only to a rider with a paired Watch.
    private func beginWorkout(_ guide: TripGuide) {
        workout = false
        attempt = nil
        watchNote = nil
        launched = false
        watchRuns = false
        if consent?.trip != guide.id { consent = tracksTrips().map { (guide.id, $0) } }
        // Demo: no workout, no line, and nothing decided for a Resume after it.
        guard let tracks = consent?.tracks else { return }
        guard let workouts, workouts.paired else { return }
        guard workouts.installed else { watchNote = Self.watchInstallNote; return }
        guard tracks, workouts.ready else { watchNote = Self.watchOpenNote; return }
        workout = true
        let this = Int(tenths)
        attempt = this
        launched = true
        let skating = guide.legs.contains(where: \.skates)
        let trip = guide.id
        Task { [weak self] in
            let started = await workouts.start(skating: skating)
            // Only this trip's attempt: another trip's first attempt has the same number. The Watch's own word that the
            // workout runs outranks a launch that answered late or wrongly.
            guard let self, self.guide?.id == trip, self.attempt == this, !started, !self.watchRuns else { return }
            self.workout = false
            self.watchNote = Self.watchOpenNote
            self.publish()
        }
    }

    /// The Watch's word on the workout this trip asked for: it runs, or it couldn't start, as when Health is refused on
    /// the Watch. Only for this trip and attempt. Without a launch, nothing changes.
    func watchWorkout(_ ack: WatchWorkoutAck) {
        // A definitive answer names this trip and this attempt: one naming no trip, even within the launch's window,
        // could be another trip's.
        guard live, let guide, launched, consent?.trip == guide.id, consent?.tracks == true,
              ack.trip == guide.id, let answered = ack.attempt, answered == attempt else { return }
        switch ack.state {
        case .running:
            watchRuns = true
            workout = true
            watchNote = nil
        case .refused:
            watchRuns = false
            workout = false
            watchNote = Self.watchOpenNote
        }
        publish()
    }

    /// Where the rider is, from a fix of the last 2 min.
    private func recentSpot(_ guide: TripGuide) -> Spot? {
        guide.fix.flatMap { clock().timeIntervalSince($0.time) < 120 ? $0.spot : nil }
    }

    /// A trip monitor counted from here and now, for what is left of the trip: after Resume, or another option.
    private func rebasedMonitor(_ guide: TripGuide) -> TripMonitor? {
        guard let destination = guide.destinationSpot else { return nil }
        return TripMonitor(from: recentSpot(guide) ?? guide.origin ?? destination, to: destination, started: guide.now,
                           planned: guide.planned(from: guide.index))
    }

    func dropResumable() {
        if let snapshot = resumable { endWatch(snapshot, text: "Trip ended", tap: .turn) }
        resumable = nil
        store.clear()
    }

    /// Scene active: restarts location that was denied, made approximate or stopped while away, and fetches live times
    /// at once, whatever the timer says (S23).
    func becameActive() {
        foreground = true
        voice.reset()
        guard live, let guide, guide.state == .active else { return }
        location.start(precision)
        fetchLive()
    }

    /// The scene left the screen. A station radius no longer ends a recording on its own (Release20-Bluetooth M1).
    func resignedActive() {
        foreground = false
        retime()
    }

    /// Done on the arrived screen, or after End.
    func close() {
        if live { end() }
        if canResume { settleEnded() }
        observing += 1
        guide = nil
        routes = [:]
        follower = nil
        joining = nil
        ending = nil
        note = nil
        appleFaster = nil
        closeAt = nil
        refreshAt = nil
        staleAt = nil
        fetching?.cancel()
        fetching = nil
        loading?.cancel()
        loading = nil
        checking?.cancel()
        checking = nil
        wake?.cancel()
        wakeAt = nil
    }

    /// Resume is no longer offered: the trip's promise closes now, unchecked, and the kept resume file goes.
    private func settleEnded() {
        guard var ending, ending.resumable, let guide else { return }
        ending.resumable = false
        self.ending = ending
        store.clear()
        promises?.closed(trip: guide.id, arrived: false)
    }

    // MARK: Rider actions

    func next() {
        guide?.next()
        refresh()
    }

    func startSkating() { guide?.startSkating() }

    func endRide() {
        guide?.endRide()
        refresh()
    }

    /// The Plan's arrival for the ride recording this trip's skate leg, for the step card (Release20-Plan M5).
    func arrival(riding ride: Ride?) -> Arrival? {
        guard let ride, guide != nil else { return nil }
        return promises?.arrival(riding: ride)
    }

    func end() {
        guide?.end()
        refresh()
    }

    func choose(_ option: TripOption, routes: [Int: FrozenRoute]) {
        guard let guide else { return }
        let was = guide.option.id
        guide.choose(option)
        guard guide.option.id == option.id else { return }
        if was != option.id {
            // Apple's time was compared with the way the rider left.
            appleFaster = nil
            promises?.switched(trip: guide.id)
            // The deadline belongs to the way now taken.
            monitor = rebasedMonitor(guide)
        }
        self.routes = routes
        leg = -1
        refresh()
    }

    func setVoice(_ on: Bool) { voice.set(on: on) }

    /// The rider's tap on "Apple Maps now 6 min faster": the rest of the trip in Apple Maps by transit. Coast's turns
    /// pause as for any handoff and "Follow in Coast" brings them back.
    func openAppleTransit(opener: any MapsOpening) async {
        guard let guide, guide.state == .active, let apple, let end = guide.destinationSpot else { return }
        await open(apple.handoff(to: end, name: guide.destination), opener: opener, remembers: false, rest: true)
    }

    /// Hands the current leg to Maps or Google Maps. The trip, its recording and the accepted route stay.
    func handOff(to app: Navigator, opener: any MapsOpening) async {
        guard let guide, guide.state == .active, app != .coast else { return }
        let handoff = DirectionsHandoff(app: app, leg: guide.leg, route: followed, along: follower?.along,
                                        here: guide.fix?.spot, waypoints: opener.waypoints)
        await open(handoff, opener: opener, remembers: true)
    }

    /// The rider's tap on a missed connection. Coast's turns pause as for any handoff, and "Follow in Coast" brings
    /// them back. A recovery isn't the rider's pick of navigator, so it isn't remembered.
    func recoverMissed(opener: any MapsOpening) async {
        guard let guide, guide.state == .active, let rest = RouteRecovery.rest(guide) else { return }
        await open(rest, opener: opener, remembers: false, rest: true)
    }

    private func open(_ handoff: DirectionsHandoff, opener: any MapsOpening, remembers: Bool, rest: Bool = false) async {
        problem = nil
        guard await opener.open(handoff) else {
            problem = handoff.app == .google ? "Couldn’t open Google Maps. Stay in Coast." : TripMaps.openFailure + " Stay in Coast."
            return
        }
        guard live else { return }
        navigator = handoff.app
        if rest {
            restElsewhere = true
            // A check already out would bring the offer back once Apple has the trip.
            checking?.cancel()
            checking = nil
            appleFaster = nil
            refreshAt = nil
        }
        if remembers { remember(handoff.app) }
        legChanged(speak: false)
        publish()
    }

    /// Back from Maps. Picks up the same accepted route; no new route, no new ride.
    func followInCoast() {
        guard live, navigator != .coast else { return }
        navigator = .coast
        restElsewhere = false
        problem = nil
        remember(.coast)
        legChanged(speak: false)
        publish()
        fetchLive()
    }

    private func remember(_ navigator: Navigator) { defaults.set(navigator.rawValue, forKey: Self.navigatorKey) }

    // MARK: Off route

    /// Off the route: Apple's way from here when a request is allowed, else a pointer back (S22).
    private func recover() {
        guard live, let guide, follower?.phase == .offRoute, recovery.state != .loading, let here = guide.fix?.spot else { return }
        if mayReroute() {
            reroute(from: here)
        } else if recovery.state == .idle {
            recovery.back()
        }
    }

    /// Asks for this leg's rest from here, for a wrong turn or a resume. The request counts at once, saved, so a kill
    /// can't give it back.
    private func reroute(from here: Spot) {
        guard let guide, let route = followed, let end = route.path.last else { return }
        let now = clock()
        guard mayReroute() else { recovery.back(); return }
        gate.request(at: now)
        save(force: true)
        voice.say("Rerouting.")
        let leg = guide.leg.id, was = (rejoin?.meters ?? 0) + (follower?.remaining ?? route.meters)
        // How much of the leg was still ahead. Unknown when the follower never joined, as after a resume.
        let left = follower.flatMap { $0.phase == .acquiring ? nil : $0.remaining }
        let source = PausedRoutes(source: routeSource, maps: maps, asked: now)
        recovery.fetch(from: here, to: end, walking: route.walking, source: source) { [weak self] result in
            self?.rerouted(result, leg: leg, was: was, left: left)
        }
    }

    /// The trip's own spacing and cap, and Apple Maps' pause, shared with Plan.
    private func mayReroute() -> Bool {
        let now = clock()
        return gate.decide(now: now) == .reroute && maps.allows(at: now)
    }

    /// Swaps the frozen route in place. The recording, the other legs and the trip check carry on. `left` is how much
    /// of the old route was still ahead, nil when unknown.
    private func rerouted(_ result: Result<[FrozenRoute], PlanFailure>, leg: Int, was: Double, left: Double?) {
        guard live, let guide, guide.state == .active, guide.leg.id == leg, navigator == .coast, follower?.phase != .following else {
            recovery.cancel()
            return
        }
        let now = clock()
        let found = (try? result.get()) ?? []
        guard let best = pick(found, walking: followed?.walking ?? false) else {
            let failure: PlanFailure = if case .failure(let failure) = result { failure } else { .noRoute }
            gate.failed(failure, at: now, maps: maps)
            // Only a resume asks before the follower ever joined. Its reroute is owed again, after the backoff.
            if follower?.phase == .acquiring { pendingReroute = true }
            save(force: true)
            recovery.failed(failure == .offline ? RouteRecovery.offline : failure.message)
            return
        }
        gate.landed()
        // Apple's way steps straight back onto the route, as quick: the same route, and a pointer to it.
        if let old = followed, let follower, let join = ranking().rejoin(best, old: old, along: follower.along, start: now) {
            joining = (leg, RouteIndex(best.path), join.lead, join.merge)
            recovery.back()
            save(force: true)
            publish()
            return
        }
        recovery.cancel()
        joining = nil
        routes[leg] = best
        // Apple's time was compared with the old route.
        appleFaster = nil
        revision += 1
        let follower = RouteFollower(route: best)
        self.follower = follower
        let longer = Int(((best.meters - was) / pace(guide.leg, walking: best.walking) / 60).rounded())
        note = RouteNote(text: longer > 0 ? "New route · \(longer) min longer" : "New route", at: now)
        if let cue = follower.cues.first(where: { $0.turn != .arrive }) { voice.say("Next, " + cue.text.prefix(1).lowercased() + cue.text.dropFirst()) }
        // A skate leg is compared with its new way. Without its progress, it is only noted as rerouted.
        let skating = guide.leg.skates ? left.map { (leg: guide.legs[..<guide.index].filter(\.skates).count,
                                                     way: ranking().way(best, left: $0, mode: guide.option.battery?.mode, start: now)) } : nil
        promises?.rerouted(trip: guide.id, skating: skating)
        save(force: true)
        publish(tap: WatchNav.Tap(id: "\(revision).reroute", kind: .alert))
        armWake()
    }

    /// Plan's pick: the least time on Plan's clock (pace, hills and the car readings the plan already has) weighted by
    /// traffic and rough surface, from map data already loaded. No traffic requests, so no new traffic budget. A walk
    /// takes Apple's first.
    private func pick(_ found: [FrozenRoute], walking: Bool) -> FrozenRoute? {
        guard !walking else { return found.first }
        let ranking = ranking(), now = clock()
        return found.map { ($0, ranking.seconds($0, start: now)) }.min { $0.1 < $1.1 }?.0
    }

    /// Meters per second on this leg as planned.
    private func pace(_ leg: TripLeg, walking: Bool) -> Double {
        guard leg.miles > 0, leg.minutes > 0 else { return walking ? 1.3 : 4.5 }
        return leg.miles * 1609.344 / (leg.minutes * 60)
    }

    /// "Back to route": where it is, how far and which way. Where Apple's way joins the kept route while the rider is
    /// still on that way before the join, as far as along it; otherwise the nearest part of the route ahead.
    var rejoin: (spot: Spot, meters: Double, heading: String)? {
        guard let follower, let guide, let here = guide.fix?.spot else { return nil }
        let names = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"]
        if let joining, joining.leg == guide.leg.id,
           let onWay = joining.way.matches(here).first, onWay.offset <= RouteFollower.joinMeters, onWay.along < joining.lead {
            let spot = follower.index.spot(at: joining.merge)
            return (spot, joining.lead - onWay.along, names[Int((here.bearing(to: spot) + 22.5) / 45) % 8])
        }
        guard let match = follower.index.matches(here, from: follower.along).first else { return nil }
        let spot = follower.index.spot(at: match.along)
        return (spot, match.offset, names[Int((here.bearing(to: spot) + 22.5) / 45) % 8])
    }

    // MARK: Location

    func ingest(_ fixes: [TripFix]) {
        guard live, let guide, guide.state == .active else { return }
        var alert: AlertConfiguration?, tap: WatchNav.Tap?
        let current = leg
        for fix in fixes.sorted(by: { $0.time < $1.time }) where fresh.admit(fix, now: clock()) {
            // A fix from just before Start or Resume helps find the route, but only a later one can arrive: arrival
            // can't be undone, and the first fix handed over can be cached at the door.
            let afterStart = fix.time >= fresh.since
            if rebasing, afterStart, (0...TripMonitor.worstAccuracy).contains(fix.accuracy), let old = monitor {
                rebasing = false
                // Coast was away: progress counts from here, not from samples taken before it left. The deadlines
                // keep their start and plan.
                monitor = TripMonitor(from: fix.spot, to: old.destination, started: old.started, planned: old.planned)
            }
            if var follower {
                let events = follower.ingest(fix, now: clock())
                self.follower = follower
                guide.track(fix)
                handle(events, alert: &alert, tap: &tap)
                if pendingReroute { settleOwed(from: fix) }
            } else {
                if guide.leg.kind == .ride { countStops(fix) }
                guide.ingest(fix)
            }
            if afterStart, guide.state == .active, var monitor {
                // The one arrival rule (S22): 40–75 m, or near and slow for 20 s, followed street or not.
                if let reason = monitor.ingest(fix, guide.moment(at: guide.now)) {
                    self.monitor = monitor
                    return finish(reason)
                }
                self.monitor = monitor
            }
            refresh(publishing: false)
            // A new leg starts clean: the rest of this batch belongs to the old one.
            guard live, leg == current else { break }
        }
        // A fix short of the station is what lets a live miss be claimed.
        if live, !silent, let notice = guide.noteMissed(now: guide.now) { announce(notice, tap: &tap) }
        recover()
        save()
        armWake()
        publish(alert: alert, tap: tap)
    }

    /// What a resume owes, settled by a fix that can decide it: on the line once the follower joins, or a fix good
    /// enough to tell the street, too far to join, with a request the gate admits. A rough or old fix, or a wait the
    /// gate asks for, leaves it owed with a pointer meanwhile, so retries keep the saved backoff and cap.
    private func settleOwed(from fix: TripFix) {
        guard let follower else { return }
        if follower.phase == .following {
            pendingReroute = false
            return
        }
        guard (0...RouteFollower.worstAccuracy).contains(fix.accuracy), clock().timeIntervalSince(fix.time) <= RouteFollower.oldest,
              (follower.index.matches(fix.spot).first?.offset ?? .infinity) > max(RouteFollower.joinMeters, fix.accuracy) else { return }
        if mayReroute() {
            pendingReroute = false
            reroute(from: fix.spot)
        } else if recovery.state == .idle {
            recovery.back()
        }
    }

    /// Ends the trip on its own (S22). Every reason, arrival too, leaves a recording ride to the rider; any reason but
    /// arrival offers Resume.
    private func finish(_ reason: TripMonitor.Reason) {
        guard live, let guide, guide.state == .active else { return }
        if reason == .arrived {
            guide.reachedDestination()
        } else {
            ending = Ending(reason: reason, at: clock(), resumable: true)
            guide.end()
        }
        refresh()
    }

    /// The trip's one timer: when fixes stop, turns pause after a few seconds; the trip ends at its deadline with no
    /// fix to wake on; Resume lapses; the arrived screen closes. Re-armed after every change, never polled.
    private func armWake() {
        wake?.cancel()
        var times: [Date] = []
        if live, let follower, follower.phase == .following, let last = follower.fix?.time {
            times.append(last + RouteFollower.silence + 0.5)
        }
        if live, let deadline { times.append(deadline) }
        if let keepAliveAt { times.append(keepAliveAt) }
        if let closeAt { times.append(closeAt) }
        if let ending, ending.resumable { times.append(ending.until) }
        if let offerUntil { times.append(offerUntil) }
        if refreshes, fetching == nil, let refreshAt { times.append(refreshAt) }
        if let staleAt { times.append(staleAt) }
        wakeAt = times.min()
        guard let wakeAt else { return }
        let wait = max(0.5, wakeAt.timeIntervalSince(clock()))
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.wakeUp()
        }
    }

    /// The trip monitor's deadline now, on the session's clock. Also the Live Activity's stale date for anything but a
    /// turn. The monitor runs on the guide's clock, the plan's, which a Plan fixture can fix at a set time.
    var deadline: Date? {
        guard live, let guide, let monitor else { return nil }
        let now = guide.now
        return clock() + monitor.deadline(guide.moment(at: now)).timeIntervalSince(now)
    }

    /// What the timer runs. Tests call it after moving the clock.
    func wakeUp() {
        let now = clock()
        if let offerUntil, now >= offerUntil { expireOffer() }
        if let closeAt, now >= closeAt {
            close()
            return
        }
        if let ending, ending.resumable, now >= ending.until { settleEnded() }
        if live, let guide, let monitor, let reason = monitor.check(guide.moment(at: guide.now)) {
            finish(reason)
        } else {
            tick()
            if let keepAliveAt, now >= keepAliveAt { keepWatchListening() }
            if let refreshAt, now >= refreshAt { fetchLive() }
            if let staleAt, now >= staleAt {
                self.staleAt = nil
                publish()
            }
        }
        armWake()
    }

    // MARK: Live times (S23)

    /// Live times refresh from the trip's start until the rider gets off the last train or bus, on screen or not: a
    /// guided trip keeps Coast running for its location updates, so the timer still fires in a pocket.
    var refreshes: Bool { live && !silent && guide?.refreshes == true }
    /// Low Power Mode, read when the next fetch is timed.
    @ObservationIgnored var lowPower: () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled }
    /// On a ride with Coast off screen in Low Power Mode, live times come at most this often.
    static let lowPowerEvery: TimeInterval = 120
    /// When the last live fetch finished, so a change of cadence counts from it.
    @ObservationIgnored private var fetchedAt: Date?

    /// Seconds to the next live fetch: the guide's 30 s, doubling after failures. On a ride with Coast off screen in Low
    /// Power Mode, at least 2 min: Apple asks apps to reduce activity then, and with the phone in a pocket nothing on
    /// screen needs the times sooner. The Lock Screen and Watch still get each one.
    private func refreshDelay(_ guide: TripGuide) -> TimeInterval {
        let slow = !foreground && guide.leg.kind == .ride && lowPower()
        return slow ? max(guide.refreshDelay, Self.lowPowerEvery) : guide.refreshDelay
    }

    /// Low Power Mode or the screen changed: the next fetch is timed again, from the last one.
    private func retime() {
        guard let guide, refreshes, fetching == nil, refreshAt != nil else { return }
        refreshAt = (fetchedAt ?? clock()) + refreshDelay(guide)
        armWake()
    }
    /// Coast's own runs say nothing while another app guides the rest of the trip.
    private var silent: Bool { restElsewhere && navigator != .coast }
    private var restText: String { "Rest of trip in \(navigator == .google ? "Google Maps" : "Apple Maps")" }

    /// Fetches now, unless a fetch is already on its way.
    private func fetchLive() {
        guard refreshes, fetching == nil else { return }
        refreshAt = nil
        fetching = Task { [weak self] in
            await self?.refreshLive()
            // Cancelled by the trip's end: a later trip's fetch is not this one's to clear.
            guard !Task.isCancelled else { return }
            self?.fetching = nil
            self?.armWake()
        }
    }

    /// One refresh: new times, then the miss check, what changed enough to say, Apple's check and every surface.
    private func refreshLive() async {
        guard let guide, refreshes else { return }
        await guide.refresh()
        guard live, self.guide === guide, guide.state == .active else { return }
        fetchedAt = clock()
        refreshAt = guide.refreshes ? clock() + refreshDelay(guide) : nil
        var tap: WatchNav.Tap?
        let now = guide.now
        if !silent, let notice = guide.noteMissed(now: now) ?? guide.takeNotice(now: now) { announce(notice, tap: &tap) }
        checkApple()
        save()
        publish(tap: tap)
    }

    /// Said once: by voice when turn voice is on, one haptic, and on the Lock Screen and the Watch.
    private func announce(_ notice: TripGuide.LiveNotice, tap: inout WatchNav.Tap?) {
        let now = clock()
        voice.say(notice.text.replacingOccurrences(of: " · ", with: ", "))
        alerts.haptic(success: notice.good)
        note = RouteNote(text: notice.text, at: now)
        noticeAlert = AlertConfiguration(title: "\(notice.text)", body: "", sound: .default)
        tap = WatchNav.Tap(id: "live.\(Int(now.timeIntervalSince1970))", kind: .alert)
    }

    // MARK: Apple re-check (S21)

    /// Before boarding, at each re-time and at most once per 2 min: Apple Maps' transit arrival from here. Offered when
    /// at least 5 min sooner than Coast's own; never taken on its own. Only with Coast on screen, where the offer shows:
    /// in a pocket Apple isn't sent the rider's place for nothing. Back on screen, the fetch
    /// at once asks again.
    private func checkApple() {
        guard let apple, let guide, guide.state == .active, foreground, !silent, checking == nil, !guide.boardedAny,
              let end = guide.destinationSpot else {
            if guide?.boardedAny == true { appleFaster = nil }
            return
        }
        let now = clock()
        guard now.timeIntervalSince(appleAsked) >= Self.appleEvery else { return }
        appleAsked = now
        let leaving = guide.now
        checking = Task { [weak self] in
            let theirs = await apple.transitArrival(to: end, leaving: leaving)
            // Cancelled by the trip's end: a later trip's check is not this one's to clear.
            guard let self, !Task.isCancelled else { return }
            self.checking = nil
            guard self.guide === guide, guide.state == .active, !guide.boardedAny else { self.appleFaster = nil; return }
            let saves = theirs.map { guide.doorArrival(now: guide.now).timeIntervalSince($0) } ?? 0
            self.appleFaster = saves >= Self.appleBetter ? Int((saves / 60).rounded()) : nil
        }
    }

    func tick() {
        guard live, var follower else { return }
        var alert: AlertConfiguration?, tap: WatchNav.Tap?
        let events = follower.check(now: clock())
        self.follower = follower
        handle(events, alert: &alert, tap: &tap)
        publish(alert: alert, tap: tap)
    }

    private func handle(_ events: [FollowEvent], alert: inout AlertConfiguration?, tap: inout WatchNav.Tap?) {
        for event in events {
            switch event {
            case .cue(let cue, let stage):
                let meters = follower?.toNext ?? 0
                if stage == .approach {
                    voice.say(TurnWords.approach(cue.text, meters: meters, metric: metric()), short: cue.text)
                    alert = AlertConfiguration(title: "\(TurnWords.distance(meters, metric: metric()))", body: "\(cue.text)", sound: .default)
                } else {
                    voice.say(cue.text)
                }
                tap = WatchNav.Tap(id: "\(revision).\(cue.ordinal).\(stage.rawValue)", kind: .turn)
            case .offRoute:
                // A new route says "Rerouting" when it's asked for; a pointer says this.
                if !mayReroute() { voice.say("Off route.") }
                tap = WatchNav.Tap(id: "\(revision).off.\(sequence)", kind: .alert)
            case .backOnRoute:
                recovery.cancel()
                joining = nil
                voice.say("Back on route.")
            case .uncertain:
                voice.stop()
            case .arrived:
                // At a station the follower moves the trip on. The destination is the trip monitor's.
                if guide?.isLast == false { guide?.reached() }
            }
        }
    }

    /// Above ground, a good fix near one of the run's stops counts it. Underground nothing is counted, and nothing is
    /// guessed: the path is shape geometry, so a ride without the timetable's calls counts nothing (delta audit R1).
    private func countStops(_ fix: TripFix) {
        guard let ride = guide?.leg.ride, !ride.swapped, (0...100).contains(fix.accuracy) else { return }
        if let passed = ride.calls.indices.last(where: { $0 > stopsPassed && ride.calls[$0].spot.meters(to: fix.spot) <= 120 }) {
            stopsPassed = passed
        }
    }

    // MARK: Board session

    /// Tags a ride that landed for the trip, finishes one that began after the rider moved on and runs a held start,
    /// whenever the board session's ride, mileage wait or connection changes. Runs from the model, never a view, so it
    /// works with the phone locked (Release20-Lifecycle M3). Kept until the trip closes: a start can land after arrival.
    private func observeBoard() {
        guard let guide else { return }
        observing += 1
        let mine = observing
        withObservationTracking { _ = guide.sessionState } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.boardChanged(mine) }
        }
    }

    private func boardChanged(_ mine: Int) {
        guard mine == observing, let guide else { return }
        noteQuietStart(guide)
        guide.sync()
        if live { publish() }
        observeBoard()
    }

    // MARK: State

    private var precision: TripLocation.Precision { follower == nil ? .coarse : .street }

    private func refresh(publishing: Bool = true) {
        guard live, let guide else { return }
        if guide.state != .active {
            stop(arrived: guide.state == .arrived)
            return
        }
        if guide.index != leg {
            // The rest of the trip handed to Maps stays there through every leg until the rider comes back: reaching a
            // station Apple's way shares isn't a choice of Coast's train.
            if leg >= 0, !silent {
                // Another app had the last leg. Coast takes the next: Maps can't be opened from the background.
                navigator = .coast
                restElsewhere = false
                // A reroute a resume owed was for the last leg's route.
                pendingReroute = false
            }
            leg = guide.index
            legChanged(speak: true)
            if guide.boardedAny { appleFaster = nil }
            // Off the last train or bus: nothing left to refresh. A new ride ahead keeps the timer, re-timed for the new
            // leg, so a ride entered in a pocket in Low Power Mode waits its 2 min at once.
            if !refreshes {
                refreshAt = nil
            } else if fetching == nil {
                if refreshAt == nil { refreshAt = clock() + refreshDelay(guide) } else { retime() }
            }
        }
        if publishing {
            publish()
            // A new leg, option or time can move the deadline: the one timer follows it.
            armWake()
        }
    }

    private func legChanged(speak: Bool) {
        guard let guide else { return }
        revision += 1
        voice.stop()
        recovery.cancel()
        note = nil
        // A failed open belonged to the last leg.
        problem = nil
        stopsPassed = 0
        let route = navigator == .coast && guide.leg.kind != .ride ? routes[guide.leg.id] : nil
        follower = route.map(RouteFollower.init)
        location.start(precision)
        if speak, navigator == .coast { voice.say(guide.leg.title.replacingOccurrences(of: " · ", with: ", ")) }
        save(force: true)
    }

    /// The resume file, on a leg change or reroute, and every 30 s so the trip monitor survives Coast being killed.
    private func save(force: Bool = false) {
        guard live, let guide else { return }
        let now = clock()
        guard force || now.timeIntervalSince(savedAt) >= Self.saveEvery else { return }
        savedAt = now
        store.save(TripSnapshot(guide, routes: routes, navigator: navigator, at: now, monitor: monitor, gate: gate, workout: workout, tracks: consent?.tracks))
    }

    private func stop(arrived: Bool) {
        live = false
        let now = clock()
        location.onFixes = nil
        // Every end stops the trip's location, a ride still recording or not. The ride keeps its
        // own GPS if the rider turned that on, and the board session's Bluetooth reads keep it going in the background
        // once told the trip's updates stopped (Release20-Bluetooth L4).
        location.stop()
        recovery.cancel()
        note = nil
        // Nothing of live times outlives the trip: no fetch, Apple check or wake for them.
        fetching?.cancel()
        fetching = nil
        checking?.cancel()
        checking = nil
        refreshAt = nil
        staleAt = nil
        appleFaster = nil
        let final = arrived || ending != nil
        if arrived, navigator == .coast {
            voice.say("You’ve arrived.")
        } else if let ending {
            voice.say("Trip ended. \(ending.reason.text).")
        } else {
            voice.stop()
        }
        activity.end(final ? state : nil, at: now)
        sendWatch(ended: true)
        // An end on its own keeps what Resume needs for its 10 min, so a relaunch can still offer it.
        if let guide, let ending, ending.resumable {
            store.save(TripSnapshot(guide, routes: routes, navigator: navigator, at: now, monitor: monitor, gate: gate,
                                    ended: .init(reason: ending.reason, at: ending.at), workout: workout, tracks: consent?.tracks))
        } else {
            store.clear()
        }
        follower = nil
        // Off screen the haptic can't play; the notification's sound or vibration is what the rider feels.
        if final { alerts.haptic(success: arrived) }
        if let ending, !foreground {
            alerts.notify("Trip ended · \(ending.reason.text). Open Coast within 10 min to resume.")
        }
        if arrived { closeAt = now + Self.arrivedFor }
        // An automatic end keeps the promise open while Resume is offered.
        if let guide, ending == nil { promises?.closed(trip: guide.id, arrived: arrived) }
        armWake()
    }

    /// One state for every surface: the banner, the Lock Screen and the Watch.
    var state: TripAttributes.ContentState {
        let recording = guide?.recording ?? false
        guard let guide else { return .init(phase: .leg, symbol: "map", text: "", recording: false) }
        if guide.state == .arrived { return .init(phase: .arrived, symbol: "checkmark.circle.fill", text: "You’ve arrived", recording: recording) }
        if guide.state == .ended, let ending {
            return .init(phase: .ended, symbol: "flag.slash.fill", text: "Trip ended · \(ending.reason.text)", recording: recording)
        }
        let leg = guide.leg
        // The rest of the trip in Maps: Coast's own leg may not be Maps' way.
        if silent { return .init(phase: .maps, symbol: "map.fill", text: restText, recording: recording) }
        if navigator != .coast { return .init(phase: .maps, symbol: leg.symbol, text: leg.title, recording: recording) }
        guard let follower else { return .init(phase: .leg, symbol: leg.symbol, text: leg.title, recording: recording) }
        switch follower.phase {
        case .acquiring: return .init(phase: .leg, symbol: leg.symbol, text: leg.title, recording: recording)
        case .uncertain: return .init(phase: .paused, symbol: leg.symbol, text: leg.title, recording: recording)
        case .offRoute: return .init(phase: .offRoute, symbol: "exclamationmark.triangle.fill", text: "Off route", recording: recording)
        case .following, .arrived:
            guard let cue = follower.next, let meters = follower.toNext else {
                return .init(phase: .leg, symbol: leg.symbol, text: leg.title, recording: recording)
            }
            return .init(phase: .turn, symbol: cue.turn.symbol, distance: TurnWords.distance(meters, metric: metric()), text: cue.text,
                         recording: recording)
        }
    }

    /// One line under the banner. Nil when all is well.
    var status: String? {
        if let problem { return problem }
        guard let guide, guide.state == .active else { return nil }
        if navigator != .coast { return "Using \(navigator == .google ? "Google Maps" : "Maps") · Coast turns paused" }
        switch location.state {
        case .denied: return "Location off · Tap the button at each step."
        case .approximate where follower != nil: return "Precise Location needed for turns."
        default: break
        }
        if guide.leg.needsStreetRoute, routes[guide.leg.id] == nil { return "Street directions unavailable" }
        if let rerouteNote { return rerouteNote }
        switch follower?.phase {
        case .acquiring: return location.state == .on ? "Head to the route" : "Finding your location…"
        case .uncertain: return "GPS weak · Turns paused"
        default: return voice.paused && voice.on ? "Voice paused" : nil
        }
    }

    /// The banner, Lock Screen and Watch state, with the note while it shows, else the transit time it waits for.
    private var shown: TripAttributes.ContentState {
        var state = state
        state.note = rerouteNote ?? transitNote
        return state
    }

    /// The moment the live time shown, on board or aimed for, becomes too old to call live. Nil for scheduled times.
    private var shownStaleAt: Date? {
        guard let guide, guide.state == .active else { return nil }
        let run = guide.leg.kind == .ride ? guide.boardedRun : guide.aimedRun
        guard let run, run.source != .scheduled, let fetched = run.fetched else { return nil }
        let left = fetched.addingTimeInterval(LiveTransit.staleAfter).timeIntervalSince(guide.now)
        return left > 0 ? clock().addingTimeInterval(left) : nil
    }

    /// "L 1:45 AM · live" on the way to a station, "Arrive 2:15 AM · scheduled" on board: no countdown, so it changes
    /// only when the times do (Lifecycle L8).
    var transitNote: String? {
        guard live, let guide, guide.state == .active, navigator == .coast else { return nil }
        let now = guide.now
        // Live data too old to call live is never relabeled scheduled.
        if let run = guide.shownArrival(now: now) { return "Arrive " + TripTiming.note(run, arriving: true, now: now) }
        // A ride with no run left has no time, and never borrows a later ride's.
        guard guide.leg.kind != .ride, let next = guide.nextRide, let ride = guide.legs[next].ride, let run = guide.aimedRun, guide.aim?.leg == next else { return nil }
        return "\(ride.line) " + TripTiming.note(guide.shown(run, leg: next, now: now), arriving: false, now: now)
    }

    /// Remembers a guide start asked with trip workouts Off until it lands or fails. A start that
    /// failed lets go here; one that lands is taken by `stampRide` from the ride's first packet.
    private func noteQuietStart(_ guide: TripGuide) {
        guard let consent, consent.trip == guide.id, !consent.tracks else { return }
        if guide.starting {
            if quietStart == nil { quietStart = clock() }
        } else if quietStart != nil, guide.sessionState.ride == nil, !guide.sessionState.awaiting {
            quietStart = nil
        }
    }

    private func publish(alert: AlertConfiguration? = nil, tap: WatchNav.Tap? = nil) {
        guard live else { return }
        if let guide { noteQuietStart(guide) }
        let now = clock()
        staleAt = shownStaleAt
        // Voice off mutes the voice only. The alert is what reaches the Lock Screen and the Watch with the screen off,
        // so it always goes, and so does a big change's notice (S23).
        let notice = noticeAlert
        noticeAlert = nil
        activity.update(shown, alert: notice ?? alert, at: now, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                        deadline: deadline, liveUntil: staleAt)
        sendWatch(tap: tap)
    }

    // MARK: Watch

    /// The last tap of a trip: a warning when it ended on its own, a plain tap for an arrival or the rider's own end.
    private var endTap: WatchNav.Tap { WatchNav.Tap(id: "end", kind: ending != nil ? .alert : .turn) }

    /// What the Watch's last packet of a trip says: arrived, or why it ended.
    private var endText: String {
        if guide?.state == .arrived { return "You’ve arrived" }
        if let ending { return "Trip ended · \(ending.reason.text)" }
        return "Trip ended"
    }

    /// While the trip holds the Watch's workout, its last packet goes again every `WatchNav.keepAlive`, so a long
    /// stretch with nothing new, underground, never looks to the Watch like a phone gone quiet.
    private var keepAliveAt: Date? {
        guard live, workout, let lastNav else { return nil }
        return lastNav.sentAt + WatchNav.keepAlive
    }

    /// The last packet again, without its tap and no fresher than it was: an old distance still reads as old.
    private func keepWatchListening() {
        guard let watch, var nav = lastNav else { return }
        let now = clock()
        nav = WatchNav(trip: nav.trip, sequence: max(sequence + 1, tenths), sentAt: now, validUntil: nav.validUntil, leg: nav.leg,
                       title: nav.title, symbol: nav.symbol, distance: nav.distance, text: nav.text, status: nav.status,
                       progress: nav.progress, path: nav.path, position: nav.position, transit: nav.transit)
        nav.workout = lastNav?.workout
        nav.attempt = lastNav?.attempt
        sequence = nav.sequence
        lastNav = nav
        watch.send(nav: nav)
    }

    private func sendWatch(tap: WatchNav.Tap? = nil, ended: Bool = false) {
        guard let watch, let guide else { return }
        let now = clock()
        if ended {
            // Who, which message, that it ended and why: no leg, place or station.
            let end = WatchNav.end(trip: guide.id, sequence: max(sequence + 1, tenths), at: now, text: endText, tap: endTap,
                                   workout: workout ? true : nil, attempt: workout ? attempt : nil)
            sequence = end.sequence
            lastNav = end
            watch.send(nav: end)
            return
        }
        let state = state
        var nav = WatchNav(trip: guide.id, sequence: max(sequence + 1, tenths), sentAt: now, validUntil: now + TripActivity.freshFor, ended: ended,
                           leg: guide.leg.kind == .ride ? .transit : guide.leg.kind == .walk ? .walk : .skate,
                           title: WatchNav.clip(silent ? restText : guide.leg.title), symbol: state.symbol, distance: state.distance,
                           text: WatchNav.clip(state.text), status: status.map(WatchNav.clip),
                           progress: follower?.progress ?? 0, tap: tap)
        nav.workout = workout ? true : nil
        nav.attempt = workout ? attempt : nil
        if let follower, let here = follower.fix?.spot {
            let slice = follower.index.slice(from: max(0, follower.along - 100), to: follower.along + 400)
            nav.path = Self.thin(slice, to: WatchNav.maximumPoints).map { WatchNav.Point(lat: $0.lat, lon: $0.lon) }
            nav.position = WatchNav.Point(lat: here.lat, lon: here.lon)
        }
        // Maps has the rest of the trip: no Coast train card or action on the wrist.
        if let ride = guide.leg.ride, !silent {
            nav.transit = transit(ride, guide: guide, now: guide.now)
        }
        // Moving along changes the distance every second. Send when what the Watch shows changes, a tap is due,
        // or every five seconds so it stays fresh.
        if tap == nil, let last = lastNav, last.text == nav.text, last.distance == nav.distance, last.status == nav.status,
           last.transit == nav.transit, last.symbol == nav.symbol, last.workout == nav.workout, now.timeIntervalSince(last.sentAt) < 5 { return }
        sequence = nav.sequence
        lastNav = nav
        watch.send(nav: nav)
    }

    /// The train or bus leg for the Watch: what to do, where it goes, its time and where that time comes from, and the
    /// next stop (S21 §3.7.3 item 5). Older Watches read only the first five fields.
    private func transit(_ ride: TransitRide, guide: TripGuide, now: Date) -> WatchNav.Transit {
        // Never a guess: with no stop count from the timetable, no number.
        let stopsLeft = stopsPassed > 0 ? ride.stops.map { max(0, $0 - stopsPassed) } : nil
        let run = guide.shownArrival(now: now)
        let departs = run?.departs ?? ride.departs ?? ride.scheduledDeparts
        // Only evidence says where the train is: stops counted above ground, or a live arrival. A scheduled time alone,
        // as underground, never says Exit or names the next stop as fact: a late train must never lead to getting off
        // early.
        let liveArrival = run.flatMap { TripTiming.shownSource($0, now: now) == .live ? $0.arrives : nil }
        // A stop counted above ground means aboard, whatever the timetable says.
        let action = if stopsLeft.map({ $0 <= 1 }) ?? false || (liveArrival.map { now >= $0 - 60 } ?? false) {
            "Exit"
        } else if stopsPassed == 0, let departs, now < departs {
            "Board"
        } else {
            "Ride"
        }
        // The next call not yet passed: counted above ground, or placed by the train's own current calls. Otherwise an
        // estimate, never a fact, by the run's latest time at each of the leg's stops: a live time at the exit alone
        // places no stop between.
        let calls = ride.calls
        let placed = stopsPassed > 0 ? nil : guide.liveNextStop(now: now)
        let latest = Dictionary((run?.calls ?? []).map { ($0.stop, $0.arrives) }, uniquingKeysWith: { first, _ in first })
        let next = stopsPassed > 0 ? calls.dropFirst(stopsPassed + 1).first
            : placed ?? calls.dropFirst().first { (latest[$0.stop] ?? $0.arrives) > now }
        let known = stopsPassed > 0 || placed != nil
        let shown = run.flatMap { TripTiming.shownSource($0, now: now) }
        let source = shown.map { $0 == .scheduled ? "scheduled" : $0 == .live ? "live" : "live boarding" }
        return WatchNav.Transit(line: WatchNav.clip(ride.line), board: WatchNav.clip(ride.from.name), exit: WatchNav.clip(ride.to.name),
                                stops: ride.stops, stopsLeft: stopsLeft, action: action,
                                // A swapped line or an unknown sign: the stop to get off, as the phone says.
                                toward: ride.swapped || ride.toward.isEmpty ? nil : WatchNav.clip(ride.toward),
                                departs: departs, source: source, next: known ? next.map { WatchNav.clip($0.name) } : nil,
                                arrives: run?.arrives, nextAbout: known ? nil : next.map { WatchNav.clip($0.name) },
                                to: ride.swapped || ride.toward.isEmpty ? WatchNav.clip(ride.to.name) : nil,
                                // The Watch ages a live time on its own if this phone goes quiet.
                                fetched: shown == .scheduled ? nil : run?.fetched)
    }

    /// Tenths of a second since the trip began: far inside 32 bits for any trip, and it keeps growing across a resume
    /// because the resumed trip keeps its start. Messages are paced by fixes, about one a second, so the count never
    /// runs ahead of the clock for long.
    private var tenths: Int64 { Int64(max(0, clock().timeIntervalSince(guide?.started ?? clock())) * 10) }

    static func thin(_ path: [Spot], to limit: Int) -> [Spot] {
        guard path.count > limit, limit > 1 else { return path }
        return (0..<limit).map { path[$0 * (path.count - 1) / (limit - 1)] }
    }
}
