import Foundation

/// The Watch's one workout, as the desk sees it.
enum WatchWorkoutPhase: Equatable, Sendable { case idle, starting, running, ending }

/// Who owns the Watch's workout. Saved across a relaunch, so a recovered workout still knows its trip, its last word
/// from the phone and an end that came while it started.
struct WatchWorkoutOwner: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// Started on the Watch: its own lifetime. No trip holds it and no trip ends it.
        case rider
        /// Opened by the phone, for a trip or a ride.
        case phone
    }

    var kind: Kind
    /// When it was asked for.
    var since: Date
    /// The trip holding it, and the phone's attempt for that trip, once a live packet of the trip claims it.
    var trip: UUID?
    var attempt: Int?
    /// When the phone was last heard for the trip, a keep-alive included.
    var heard: Date?
    /// A phone ride's link stands: the ride decides its end, and the trip's end leaves it running. Taken from the link at
    /// every word, never trusted from disk, as the link doesn't outlive Coast on the Watch.
    var ride = false
    /// Its trip ended while it was still starting: it ends as soon as it runs.
    var endPending = false
    /// The phone's workout activity (`HKWorkoutActivityType` raw value), so a start saved across a kill starts as asked.
    var activity: UInt?
    /// The trip and attempt last told that it runs.
    var told: String?

    init(kind: Kind, since: Date) {
        self.kind = kind
        self.since = since
    }

    /// Claimed by a trip or a ride. An unclaimed phone start is a late or stray one. A ride's last word counts.
    var claimed: Bool { trip != nil || ride || heard != nil }
}

/// The Watch's word to the phone about a trip workout the phone asked for: it runs, or it couldn't
/// start. Queued with `transferUserInfo`. Only who and which attempt: nothing of a place.
struct WatchWorkoutAck: Codable, Equatable, Sendable {
    static let key = "coast.workoutAck"
    enum State: String, Codable, Sendable { case running, refused }
    let state: State
    /// The trip and attempt that claimed the workout. Nil when no packet of the trip came before the answer.
    let trip: UUID?
    let attempt: Int?
    /// When the Watch knew.
    let at: Date
}

/// The Watch's side of a guided trip: the trip inbox, and who owns the Watch's one workout, with every decision the
/// Watch app's controller acts on. Shared with the phone target so tests drive the code the Watch runs.
///
/// A phone start can't say which trip it is for (`startWatchApp` carries only a configuration), so a trip claims the
/// workout with its first live packet. A start nobody claims within `claimWindow` was late or stray, and ends without
/// saving. A claimed trip workout ends with its trip, or after `quiet` without a word from the phone; the phone sends a
/// keep-alive every `WatchNav.keepAlive` while it holds one.
struct WatchTripDesk: Sendable {
    enum Command: Equatable, Sendable {
        case none
        case start
        /// `discard`: nothing claimed it, so nothing is saved to Health.
        case end(discard: Bool)
    }

    /// A phone start with no trip packet or ride by then was late or stray.
    static let claimWindow: TimeInterval = 120
    /// The phone went quiet this long, killed or out of reach: the trip's workout ends rather than run on.
    static let quiet = WatchNav.forgetAfter

    private(set) var inbox = WatchNavInbox()
    /// The running workout's owner.
    private(set) var owner: WatchWorkoutOwner?
    /// A phone start that came while the last workout was ending. It starts once that one has ended.
    private(set) var next: WatchWorkoutOwner?
    /// The owner is the one saved before this launch, not one a start since then made.
    private var restored: Bool
    /// Answers for the phone, in order, until the controller sends them.
    private var acks: [WatchWorkoutAck] = []
    /// A phone start that couldn't start before any trip claimed it. The refusal goes out with the first trip packet
    /// within the claim window: an answer naming no trip could be another trip's.
    private var refusal: Date?

    /// `next` is saved too: a kill in the seconds a start waits for an end doesn't lose it.
    init(owner: WatchWorkoutOwner? = nil, next: WatchWorkoutOwner? = nil) {
        self.owner = owner
        self.next = next
        restored = owner != nil || next != nil
    }

    /// The answers for the phone since the last call.
    mutating func takeAcks() -> [WatchWorkoutAck] {
        defer { acks = [] }
        return acks
    }

    // MARK: Workout

    /// The phone opened the workout. Apple Watch runs one at a time: a running or starting one is reused, and one
    /// still ending is waited for.
    mutating func phoneStart(now: Date, phase: WatchWorkoutPhase, activity: UInt? = nil) -> Command {
        refusal = nil
        // A session whose trip already ended ends as it runs: it is that trip's, and the new start waits through its
        // shutdown.
        let ending = phase == .ending || (phase == .starting && owner?.endPending == true)
        switch ending ? .ending : phase {
        case .idle:
            owner = WatchWorkoutOwner(kind: .phone, since: now)
            owner?.activity = activity
            restored = false
            next = nil
            claim(for: &owner, now: now)
            return .start
        case .starting, .running:
            if owner == nil {
                owner = WatchWorkoutOwner(kind: .phone, since: now)
                restored = false
            }
            if owner?.kind == .phone { claim(for: &owner, now: now) }
            return .none
        case .ending:
            next = WatchWorkoutOwner(kind: .phone, since: now)
            next?.activity = activity
            claim(for: &next, now: now)
            return .none
        }
    }

    /// The rider started it on the Watch.
    mutating func riderStart(now: Date) {
        owner = WatchWorkoutOwner(kind: .rider, since: now)
        restored = false
        next = nil
    }

    /// The Watch joins a phone ride on its own. Only with no workout at all: one starting or running for a trip is
    /// reused, and the ride's link then joins it. True when a workout should start.
    mutating func rideJoin(now: Date, phase: WatchWorkoutPhase) -> Bool {
        guard phase == .idle else { return false }
        riderStart(now: now)
        return true
    }

    /// The workout runs. An end that came while it started ends it now. A start nobody claimed yet gets its claim
    /// window from now, as Health's authorization can take longer than the window.
    mutating func running(now: Date) -> Command {
        if owner?.kind == .phone, owner?.claimed == false { owner?.since = now }
        // Nobody is told a session runs that ends at once.
        guard owner?.endPending == true else {
            tellRunning(now: now)
            return .none
        }
        owner?.endPending = false
        return .end(discard: false)
    }

    /// The workout ended. A waiting start goes now, while its trip could still hold it: one saved before a kill and
    /// found hours later, when the rider opens the app, starts nothing.
    mutating func ended(now: Date) -> Command {
        if let waiting = next, let due = Self.due(waiting), now >= due { next = nil }
        owner = next
        restored = false
        next = nil
        return owner == nil ? .none : .start
    }

    /// The workout couldn't start: the phone hears so, nobody owns it, and no timer wakes for it.
    mutating func startFailed(now: Date) -> Command {
        if let owner, owner.kind == .phone {
            if owner.trip != nil {
                acks.append(WatchWorkoutAck(state: .refused, trip: owner.trip, attempt: owner.attempt, at: now))
            } else if !owner.endPending {
                // Not yet claimed: the trip whose packet comes next hears it. A start whose trip already ended is
                // nobody's to hear.
                refusal = now
            }
        }
        return ended(now: now)
    }

    /// The launch's recovery found no workout. Only the owner saved before this launch goes: a start that came in
    /// meanwhile keeps its own.
    mutating func nothingRecovered(now: Date) -> Command {
        guard restored else { return .none }
        return ended(now: now)
    }

    /// The phone ride joined to the workout stopped recording. A trip still holding the workout keeps it; otherwise it
    /// ends with the ride.
    mutating func rideEnded() -> Command {
        guard owner?.kind == .phone, owner?.trip != nil else { return .end(discard: false) }
        owner?.ride = false
        return .none
    }

    /// A workout recovered after Coast was killed on the Watch. Without a saved owner it predates this record, or the
    /// rider started it: it keeps its own lifetime.
    mutating func recovered(now: Date, rideLinked: Bool) -> Command {
        restored = false
        if owner == nil { owner = WatchWorkoutOwner(kind: .rider, since: now) }
        if owner?.endPending == true {
            owner?.endPending = false
            return .end(discard: false)
        }
        return check(now: now, phase: .running, rideLinked: rideLinked)
    }

    // MARK: Phone

    /// A trip packet from the phone, live, queued or from the application context. `tap`: the wrist feels it now.
    mutating func receive(_ data: Data, now: Date, phase: WatchWorkoutPhase,
                          rideLinked: Bool) -> (tap: WatchNav.Tap.Kind?, command: Command) {
        let before = inbox.latest
        let tap = inbox.receive(data, now: now)
        guard let nav = inbox.latest, nav != before else { return (tap, .none) }
        return (tap, observe(nav, now: now, phase: phase, rideLinked: rideLinked))
    }

    /// The application context says there's no trip.
    mutating func forgetTrip() { inbox.forget() }

    func showing(at now: Date) -> WatchNav? { inbox.showing(at: now) }

    private mutating func observe(_ nav: WatchNav, now: Date, phase: WatchWorkoutPhase, rideLinked: Bool) -> Command {
        if let refused = refusal, nav.workout == true, !nav.ended {
            refusal = nil
            if now.timeIntervalSince(refused) < Self.claimWindow {
                acks.append(WatchWorkoutAck(state: .refused, trip: nav.trip, attempt: nav.attempt, at: now))
            }
        }
        if next != nil {
            // A start waits for the last workout to end: this packet is the next workout's business.
            if nav.ended {
                if mine(nav, next) { next = nil }
            } else {
                claim(nav, for: &next)
            }
            return .none
        }
        guard owner?.kind == .phone else { return .none }
        follow(rideLinked: rideLinked, now: now)
        guard nav.ended else {
            claim(nav, for: &owner)
            if phase == .running { tellRunning(now: now) }
            return .none
        }
        // Only the end of the trip holding it, never another trip's late end.
        guard mine(nav, owner) else { return .none }
        owner?.trip = nil
        owner?.attempt = nil
        // A ride holding it keeps the phone's last word, so its silence still ends it if the link goes unseen.
        let riding = owner?.ride == true
        owner?.heard = riding ? now : nil
        if riding { return .none }
        if phase == .starting || phase == .idle {
            owner?.endPending = true
            return .none
        }
        return phase == .running ? .end(discard: false) : .none
    }

    /// A live packet of a trip with a workout claims an unclaimed phone workout, or keeps its claim fresh. A new trip
    /// reusing the running workout takes it over.
    private func claim(_ nav: WatchNav, for owner: inout WatchWorkoutOwner?) {
        // A session whose trip ended while it started stays that trip's until it has ended.
        guard nav.workout == true, !nav.ended, owner?.kind == .phone, owner?.endPending != true else { return }
        owner?.trip = nav.trip
        owner?.attempt = nav.attempt
        owner?.heard = nav.sentAt
    }

    /// At a start: the trip whose live packet came just before it claims it.
    private func claim(for owner: inout WatchWorkoutOwner?, now: Date) {
        guard let latest = inbox.latest, !latest.ended, now.timeIntervalSince(latest.sentAt) < Self.claimWindow else { return }
        claim(latest, for: &owner)
    }

    /// The phone hears that its workout runs, once for each trip and attempt that holds it.
    private mutating func tellRunning(now: Date) {
        // Only with its trip and attempt: an answer naming no trip could be another trip's.
        guard let owner, owner.kind == .phone, owner.trip != nil else { return }
        let key = owner.trip.map { "\($0)/\(owner.attempt.map(String.init) ?? "-")" } ?? "-"
        guard owner.told != key else { return }
        self.owner?.told = key
        acks.append(WatchWorkoutAck(state: .running, trip: owner.trip, attempt: owner.attempt, at: now))
    }

    /// The ride flag follows the link. A standing link is the phone's word too.
    private mutating func follow(rideLinked: Bool, now: Date) {
        owner?.ride = rideLinked
        let heard = owner?.heard ?? now
        if rideLinked { owner?.heard = max(heard, now) }
    }

    private func mine(_ end: WatchNav, _ owner: WatchWorkoutOwner?) -> Bool {
        guard let owner, let trip = owner.trip else { return false }
        return trip == end.trip && (owner.attempt == nil || end.attempt == nil || owner.attempt == end.attempt)
    }

    // MARK: Timer

    /// When `check` could next end the workout, if nothing comes before.
    var nextCheck: Date? {
        guard let owner, owner.kind == .phone, !owner.ride else { return nil }
        return Self.due(owner)
    }

    /// When a phone workout's trip went quiet, or its claim window closed unclaimed.
    private static func due(_ owner: WatchWorkoutOwner) -> Date? {
        if let heard = owner.heard { return heard + quiet }
        return owner.claimed ? nil : owner.since + claimWindow
    }

    /// Ends a phone workout nobody claimed in time, or one whose trip or ride went quiet. A standing ride keeps its own.
    /// Due with no workout at all, as after a start that failed unseen, the owner goes.
    mutating func check(now: Date, phase: WatchWorkoutPhase, rideLinked: Bool) -> Command {
        guard let current = owner, current.kind == .phone else { return .none }
        if phase == .idle, let due = nextCheck, now >= due { return ended(now: now) }
        guard phase == .running else { return .none }
        follow(rideLinked: rideLinked, now: now)
        if rideLinked { return .none }
        guard let due = nextCheck, now >= due else { return .none }
        let claimed = current.claimed
        owner?.trip = nil
        owner?.heard = nil
        return .end(discard: !claimed)
    }
}
