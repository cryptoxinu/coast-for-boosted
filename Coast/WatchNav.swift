import Foundation

/// Trip navigation for the Watch: the current leg, next turn and a short piece of the accepted line.
/// Sent as a live message while the Watch is reachable, and without its tap in the application context,
/// so the Watch app shows the leg when opened. Never saved to HealthKit or complications.
struct WatchNav: Codable, Equatable, Sendable {
    static let key = "coast.nav"
    static let version = 1
    static let maximumBytes = 8_192
    static let maximumPoints = 40
    /// About five lines on the smallest Watch. Apple's instructions and stop names are rarely longer.
    static let maximumText = 80
    /// A tap older than this would arrive after the turn, so it isn't played.
    static let tapWindow: TimeInterval = 4
    /// The trip ends on the phone. A Watch that heard nothing for this long stops showing it.
    static let forgetAfter: TimeInterval = 30 * 60
    /// While a trip holds the Watch's workout, the phone repeats its last packet this often, so a long ride without a
    /// fix, underground, never looks like a phone gone quiet.
    static let keepAlive: TimeInterval = 10 * 60

    enum Leg: String, Codable, Sendable { case skate, walk, transit }

    struct Point: Codable, Equatable, Sendable {
        let lat: Double
        let lon: Double
    }

    struct Transit: Codable, Equatable, Sendable {
        let line: String
        let board: String
        let exit: String
        let stops: Int?
        /// Only from stops actually passed. Nil when unknown, as underground.
        let stopsLeft: Int?
        // S21, optional so a Watch with the older decoder still reads the packet, and the version stays 1.
        /// "Board", "Ride" or "Exit".
        var action: String? = nil
        var toward: String? = nil
        /// The run's departure from the boarding stop.
        var departs: Date? = nil
        /// "live", "live boarding" or "scheduled": where `departs` comes from.
        var source: String? = nil
        /// The next stop's name, known from stops counted or a live arrival. Otherwise see `nextAbout`.
        var next: String? = nil
        /// The run's arrival at the exit, shown instead of `departs` once aboard. Live only when `source` is "live".
        var arrives: Date? = nil
        /// The next stop by the timetable's times alone: an estimate, shown as one.
        var nextAbout: String? = nil
        /// A line the live feed swapped in goes to the stop to get off, not toward its terminal.
        var to: String? = nil
        /// When the live times were fetched. Nil for scheduled ones.
        var fetched: Date? = nil
        /// Set on the Watch once the times have expired: whole minutes since they were last seen, shown with an estimate
        /// and no action. The phone never sends it.
        var lastSeen: Int? = nil

        /// Live times last this long after their fetch, as on the phone (`LiveTransit.staleAfter`). A phone that says
        /// nothing for as long leaves its times aged too, live or not.
        static let feedLife: TimeInterval = 300

        /// The transit card on the Watch: the action, what goes beside the line's badge, the rows under it, and the
        /// whole as VoiceOver reads it.
        struct Card: Equatable, Sendable {
            var action: String?
            var beside: String
            var details: [String]
            var spoken: String
        }

        func card(stopsLeft: Int?) -> Card {
            let rows = rows(stopsLeft: stopsLeft)
            // After the action and the line's row: the time, "Get off at", stops. The badge names the line itself.
            var details = Array(rows.dropFirst(action == nil ? 1 : 2))
            let heading = toward.map { "toward \($0)" } ?? to.map { "to \($0)" }
            // A phone from before S21 names neither: the stop to get off goes beside the badge.
            let beside = heading ?? (details.isEmpty ? "" : details.removeFirst())
            let spoken = rows.joined(separator: ", ").replacingOccurrences(of: " · ", with: ", ")
            return Card(action: action, beside: beside, details: details, spoken: spoken)
        }

        /// The times as an estimate last seen at `asOf`: no action, since Board, Ride or Exit may no longer hold, no source
        /// word and no next stop. Aboard, the arrival; before, the departure.
        func aged(asOf: Date, now: Date) -> Transit {
            var aged = self
            let aboard = action == "Ride" || action == "Exit"
            // Aboard, a departure already past is no use, even with no arrival to show.
            if aboard { aged.departs = nil } else { aged.arrives = nil }
            aged.action = nil
            aged.source = nil
            aged.next = nil
            aged.nextAbout = nil
            aged.lastSeen = Int(now.timeIntervalSince(asOf) / 60)
            return aged
        }

        /// What the Watch shows, top to bottom: the action first, then the line and where it goes, then the time with
        /// its source word (the departure, or the arrival once aboard), the stop to get off at, stops left and the next stop, known or about. The time is formatted on the Watch, in its own locale.
        func rows(stopsLeft shownLeft: Int?) -> [String] {
            var rows: [String] = []
            if let action { rows.append(action) }
            rows.append(toward.map { "\(line) toward \($0)" } ?? to.map { "\(line) to \($0)" } ?? line)
            // Aboard, the useful time is the arrival. The words match the phone's.
            // Aged, in the phone's words: "about 1:45 AM · last seen 6 min ago".
            if let lastSeen, let time = arrives ?? departs {
                let about = "about \(time.formatted(date: .omitted, time: .shortened)) · last seen \(lastSeen) min ago"
                rows.append(arrives == nil ? about : "Arrive \(about)")
            } else if action == "Ride" || action == "Exit", let arrives {
                rows.append("Arrive \(arrives.formatted(date: .omitted, time: .shortened))"
                            + (source.map { $0 == "live" ? " · live" : " · scheduled" } ?? ""))
            } else if let departs {
                rows.append("\(departs.formatted(date: .omitted, time: .shortened))"
                            + (source.map { $0 == "live boarding" ? " · live · arrival scheduled" : " · \($0)" } ?? ""))
            }
            rows.append("Get off at \(exit)")
            // Never a guess: with no stop count from the timetable, no number shows.
            if let count = shownLeft.map({ "\($0) stop\($0 == 1 ? "" : "s") left" })
                ?? stops.map({ "\($0) stop\($0 == 1 ? "" : "s") total" }) { rows.append(count) }
            if let next {
                rows.append("Next: \(next)")
            } else if let nextAbout {
                rows.append("Next stop about \(nextAbout)")
            }
            return rows
        }
    }

    /// `id` tells a repeat from a new cue; `kind` tells a turn ahead from leaving the route.
    struct Tap: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case turn, alert }
        let id: String
        let kind: Kind
    }

    var version = Self.version
    let trip: UUID
    /// Grows with every message of a trip, so an older one arriving late is dropped. Int64, because `Int` is 32 bits on
    /// Watches that run the arm64_32 slice; the phone also keeps it small (tenths of a second since the trip began).
    let sequence: Int64
    let sentAt: Date
    /// The distance is shown until then. After it the Watch says to check the phone.
    let validUntil: Date
    var ended = false
    var leg: Leg
    var title: String
    var symbol: String
    var distance: String?
    var text: String
    var status: String?
    var progress: Double
    var path: [Point] = []
    var position: Point?
    var transit: Transit?
    /// Set on the message that should tap the wrist, once per cue.
    var tap: Tap?
    /// The trip is a Watch workout the phone started: the Watch keeps it through a ride on the way
    /// and ends it with the trip. Nil for a trip without one, and from older phones.
    var workout: Bool?
    /// The phone's attempt at the trip's workout: a Resume opens a new one under the same trip, and a late end of an
    /// earlier attempt can't end it. Nil without a workout, and from older phones.
    var attempt: Int?

    /// A trip's last packet: who, which message, that it ended and why, and what the Watch's workout needs. No leg,
    /// line, position, distance or station.
    static func end(trip: UUID, sequence: Int64, at now: Date, text: String, tap: Tap?, workout: Bool?, attempt: Int?) -> WatchNav {
        var nav = WatchNav(trip: trip, sequence: sequence, sentAt: now, validUntil: now, ended: true, leg: .skate, title: "",
                           symbol: "flag.checkered", text: clip(text), progress: 0, tap: tap)
        nav.workout = workout
        nav.attempt = attempt
        return nav
    }

    func isFresh(at now: Date) -> Bool { now <= validUntil }

    /// When the train or bus times stop holding: the live feed's expiry, or the phone's silence.
    var transitExpires: Date? { transit.map { ($0.fetched ?? sentAt) + Transit.feedLife } }

    /// When the page redraws: the distance ages, the train's times expire, then each minute "last seen" counts on, for
    /// an hour.
    var redraws: [Date] {
        guard let transit, let expires = transitExpires else { return [validUntil] }
        let seen = transit.fetched ?? sentAt
        let minutes = (Int(Transit.feedLife / 60) + 1)...(Int(Transit.feedLife / 60) + 60)
        return ([validUntil, expires] + minutes.map { seen + Double($0) * 60 }).sorted()
    }

    /// The train or bus as the Watch shows it now: as sent, or once expired an aged estimate.
    func shownTransit(at now: Date) -> Transit? {
        guard let transit, let expires = transitExpires, now >= expires else { return transit }
        return transit.aged(asOf: transit.fetched ?? sentAt, now: now)
    }

    /// What the Watch shows at a moment. Only a distance ages: once it is old, the arrow and instruction give way
    /// to "Check iPhone", as the Live Activity's "Check Coast" does, so an old turn is never taken as current. A leg,
    /// a train or a Maps step keep their words, so a train underground isn't flagged (Screens M7, RidesWatch M1).
    /// A stop count, counted from stops passed, is hidden once old.
    struct Shown: Equatable, Sendable {
        var symbol: String
        /// True for an arrow that is still current, drawn in the accent color.
        var current: Bool
        var distance: String?
        var text: String
        var status: String?
        var stopsLeft: Int?
    }

    func shown(at now: Date) -> Shown {
        guard !isFresh(at: now) else {
            return Shown(symbol: symbol, current: true, distance: distance, text: text, status: status, stopsLeft: transit?.stopsLeft)
        }
        guard distance != nil else { return Shown(symbol: symbol, current: true, text: text) }
        return Shown(symbol: "location.slash", current: false, text: "Check iPhone")
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// The trip's entry in the application context after this message, without its tap. An end stays there, so a
    /// Watch that was out of reach when the trip ended clears it the next time it reads the context (RidesWatch M2).
    /// The context lasts, so it holds no coordinate, station or street: those go only in live messages. Words name places too, so only the leg stays, and the Watch says to check iPhone until a live message comes.
    var contextEntry: WatchNav {
        var quiet = self
        quiet.tap = nil
        quiet.path = []
        quiet.position = nil
        quiet.transit = nil
        quiet.distance = nil
        quiet.status = nil
        guard !ended else {
            // An end's words are Coast's own: why it ended.
            quiet.title = ""
            return quiet
        }
        quiet.title = switch leg {
        case .skate: "Skating"
        case .walk: "Walking"
        case .transit: "On transit"
        }
        quiet.symbol = "iphone"
        quiet.text = "Check iPhone"
        return quiet
    }

    /// Says anything of where the rider is or goes. Only an end, built by `end(...)`, says nothing of a place.
    var holdsPlace: Bool {
        !ended || !title.isEmpty || distance != nil || status != nil || !path.isEmpty || position != nil || transit != nil
    }

    /// Cut at a word, with an ellipsis, when longer than `maximumText`.
    static func clip(_ text: String) -> String {
        guard text.count > maximumText else { return text }
        let cut = text.prefix(maximumText - 1)
        let words = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return words.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "…"
    }
}

/// Watch side: accepts only newer messages of a trip, and plays each tap at most once, on time.
struct WatchNavInbox: Sendable {
    private(set) var current: WatchNav?
    /// The last packet taken, an end included, for the workout link.
    private(set) var latest: WatchNav?
    private var played: [String] = []
    /// Trips the phone has ended, with the end's sequence. A packet of one still in transit, older than the end, can't
    /// bring it back; a newer one is the trip resumed under the same ID.
    private var ended: [UUID: Int64] = [:]

    /// Returns the tap the wrist should feel now, if any. State and tap are taken separately: the same message
    /// can come as the application context, without its tap, as a live message and as a queued repeat, in any order,
    /// and its state counts once while its tap still plays once, if on time.
    mutating func receive(_ data: Data, now: Date) -> WatchNav.Tap.Kind? {
        guard data.count <= WatchNav.maximumBytes, let nav = try? JSONDecoder().decode(WatchNav.self, from: data),
              nav.version <= WatchNav.version, nav.path.count <= WatchNav.maximumPoints,
              nav.sentAt <= now.addingTimeInterval(5), (0...1).contains(nav.progress) else { return nil }
        if let end = ended[nav.trip], nav.sequence <= end { return nav.sequence == end ? play(nav, now: now) : nil }
        if let current {
            if current.trip == nav.trip, nav.sequence < current.sequence { return nil }
            if current.trip == nav.trip, nav.sequence == current.sequence { return play(nav, now: now) }
            if current.trip != nav.trip, nav.sentAt <= current.sentAt { return nil }
        }
        // An end too old to matter: the Watch forgot the trip by then.
        guard now.timeIntervalSince(nav.sentAt) < WatchNav.forgetAfter else { return nil }
        guard !nav.ended else {
            if let current, current.trip != nav.trip {
                // Another trip's late end: noted, so it can't come back, but the trip on screen stays.
                remember(end: nav)
                return nil
            }
            latest = nav
            current = nil
            played.removeAll { $0.hasPrefix("\(nav.trip):") }
            remember(end: nav)
            // The end's own tap, the last the wrist feels of the trip.
            return play(nav, now: now)
        }
        // Only a packet taken reaches the workout: a late backlog can't hold one.
        latest = nav
        ended[nav.trip] = nil
        current = nav
        return play(nav, now: now)
    }

    private mutating func remember(end nav: WatchNav) {
        if ended.count >= 5, ended[nav.trip] == nil, let oldest = ended.min(by: { $0.value < $1.value })?.key {
            ended[oldest] = nil
        }
        ended[nav.trip] = nav.sequence
    }

    /// Each cue's tap once, on time. An end's tap is its own each time, since a resumed trip ends again.
    private mutating func play(_ nav: WatchNav, now: Date) -> WatchNav.Tap.Kind? {
        guard let tap = nav.tap, now.timeIntervalSince(nav.sentAt) <= WatchNav.tapWindow else { return nil }
        let key = nav.ended ? "\(nav.trip):end:\(nav.sequence)" : "\(nav.trip):\(tap.id)"
        guard !played.contains(key) else { return nil }
        played = Array((played + [key]).suffix(20))
        return tap.kind
    }

    /// The context says there's no trip. The ended trips are kept, so a late packet of one can't bring it back.
    mutating func forget() {
        current = nil
        played = []
    }

    /// Shown while the trip is recent. A Watch out of reach keeps the last leg, marked as old.
    func showing(at now: Date) -> WatchNav? {
        guard let current, now.timeIntervalSince(current.sentAt) < WatchNav.forgetAfter else { return nil }
        return current
    }
}

/// The phone's side of trip packets. Live packets, with their coordinates, go only as live
/// messages while the Watch is reachable; a lost one is replaced by the next. An end goes live and also queued with
/// `transferUserInfo`, which delivers in order once the Watch app runs, so it arrives even when the live message is
/// lost; the Watch takes the repeat's state once. The application context keeps the trip's last state, without a tap,
/// coordinate or station. Nothing goes before the session activates: an end waits for it.
struct WatchNavOutbox: Sendable {
    enum Out: Equatable, Sendable {
        case message(WatchNav)
        case queue(WatchNav)
        /// The application context's trip entry. Nil takes it out.
        case context(WatchNav?)
    }

    /// The trip entry the application context holds.
    private(set) var context: WatchNav?
    /// An end the session wasn't active for.
    private var waitingEnd: WatchNav?

    mutating func send(_ nav: WatchNav, active: Bool, reachable: Bool) -> [Out] {
        // With the leg, not with each street, so the context's updates don't trace the rider's moves.
        let changed = nav.ended || context?.trip != nav.trip || context?.leg != nav.leg || context?.ended != nav.ended
        if changed { context = nav.contextEntry }
        guard active else {
            if nav.ended { waitingEnd = nav }
            return []
        }
        var out: [Out] = []
        if reachable { out.append(.message(nav)) }
        if nav.ended { out.append(.queue(nav)) }
        if changed { out.append(.context(context)) }
        return out
    }

    /// The session activated: an end that waited goes now, and the context catches up.
    mutating func activated() -> [Out] {
        defer { waitingEnd = nil }
        return (waitingEnd.map { [.queue($0)] } ?? []) + (context.map { [.context($0)] } ?? [])
    }

    /// Forget board: the trip's entry leaves the context. An end still waiting goes as planned; it holds no place.
    mutating func forget() -> [Out] {
        context = nil
        return [.context(nil)]
    }
}
