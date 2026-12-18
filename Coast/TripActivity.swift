import ActivityKit
import OSLog
import UIKit
import UserNotifications

/// The calls Coast makes to ActivityKit for a trip, so tests can cover refusal and alerts.
@MainActor
protocol TripActivityHost: AnyObject {
    var allowed: Bool { get }
    /// Told when the rider or the system ends the activity Coast started.
    var onGone: (() -> Void)? { get set }
    func start(_ attributes: TripAttributes, _ content: ActivityContent<TripAttributes.ContentState>) throws
    func update(_ content: ActivityContent<TripAttributes.ContentState>, alert: AlertConfiguration?)
    func end(_ content: ActivityContent<TripAttributes.ContentState>?, dismissAt: Date?)
}

/// The next turn on the Lock Screen, in the Dynamic Island and, through iOS, on the Watch. While it shows,
/// the ride activity steps aside, so there is one presentation, with a recording mark. Never touches the board.
@MainActor
final class TripActivity {
    /// A turn without an update for this long shows as "Check Coast", so an old arrow is never taken as current.
    static let freshFor: TimeInterval = 30
    static let summaryTime: TimeInterval = 5 * 60
    /// "Trip ended" stays this long: a short dismissal (S22).
    static let endedTime: TimeInterval = 60

    /// A turn goes stale after `freshFor`; anything else at the trip's deadline, the earliest time it could end on its
    /// own (S22), when Coast will have updated it. A live transit time goes stale no later than its feed, `liveUntil`,
    /// in case Coast is suspended then, on a turn too, which carries the same note.
    static func staleDate(_ state: TripAttributes.ContentState, at now: Date, deadline: Date?, liveUntil: Date? = nil) -> Date {
        let turn = now + freshFor
        let live = liveUntil.map { max(now + 1, $0) }
        if state.phase == .turn { return [deadline, live].compactMap { $0 }.reduce(turn, min) }
        guard let deadline else { return live ?? turn }
        return min(max(now + 1, deadline), live ?? .distantFuture)
    }

    private let host: any TripActivityHost
    private let ride: RideActivity?
    private let logger = Logger(subsystem: "Coast", category: "Live Activity")
    private var showing = false
    private var last: TripAttributes.ContentState?
    private var sent = Date.distantPast
    /// When what's showing turns to "Check Coast".
    private var staleAt = Date.distantPast

    init(host: any TripActivityHost = SystemTripActivityHost(), ride: RideActivity? = .shared) {
        self.host = host
        self.ride = ride
        host.onGone = { [weak self] in self?.gone() }
    }

    /// From the foreground, when the trip starts or resumes. One attempt: a refusal is the rider's choice.
    func start(_ state: TripAttributes.ContentState, at now: Date, deadline: Date? = nil) {
        host.end(nil, dismissAt: nil)
        guard host.allowed else { return }
        ride?.yield(true)
        let stale = Self.staleDate(state, at: now, deadline: deadline)
        do {
            try host.start(TripAttributes(start: now), ActivityContent(state: state, staleDate: stale))
            showing = true
            last = state
            sent = now
            staleAt = stale
        } catch {
            ride?.yield(false)
            logger.notice("Trip Live Activity unavailable, code \((error as NSError).code).")
        }
    }

    /// At once for a new phase or an alert, otherwise at most once a second when something on it changed
    /// or it is about to go stale. `alert` lights the Lock Screen and the Watch for a turn ahead. Only a turn goes stale
    /// soon, so off route, paused, a leg or Maps with nothing new aren't refreshed until the deadline (Lifecycle L8).
    func update(_ state: TripAttributes.ContentState, alert: AlertConfiguration? = nil, at now: Date, lowPower: Bool = false,
                deadline: Date? = nil, liveUntil: Date? = nil) {
        guard showing else { return }
        let due = now.timeIntervalSince(sent) >= (lowPower ? 2 : 1)
        let aging = now >= staleAt - 10
        let stale = Self.staleDate(state, at: now, deadline: deadline, liveUntil: liveUntil)
        // A sooner stale date, as when a live time's feed expires before the deadline shown, is sent too.
        guard alert != nil || state.phase != last?.phase || (due && (state != last || aging || stale < staleAt)) else { return }
        last = state
        sent = now
        staleAt = stale
        host.update(ActivityContent(state: state, staleDate: stale), alert: alert)
    }

    /// Arrival leaves a short summary, an automatic end says "Trip ended" for a minute; End removes it at once.
    func end(_ final: TripAttributes.ContentState?, at now: Date = .now) {
        defer { gone() }
        guard showing else { return }
        let dismiss = final.map { now + ($0.phase == .ended ? Self.endedTime : Self.summaryTime) }
        host.end(final.map { ActivityContent(state: $0, staleDate: nil) }, dismissAt: dismiss)
    }

    /// At launch: Coast quit during a trip. Removes what it left behind.
    func sweep() { if !showing { host.end(nil, dismissAt: nil) } }

    /// Ended by Coast, or swiped away on the Lock Screen: the ride activity may show again. It starts the next time Coast
    /// is in front, because ActivityKit refuses a request from the background. A new trip activity waits for the next trip.
    private func gone() {
        showing = false
        last = nil
        ride?.yield(false)
    }
}

/// Runs ActivityKit calls in order, as `SystemRideActivityHost` does.
@MainActor
final class SystemTripActivityHost: TripActivityHost {
    var onGone: (() -> Void)?
    private var current: Activity<TripAttributes>?
    private var queue: Task<Void, Never>?
    private var watching: Task<Void, Never>?

    var allowed: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(_ attributes: TripAttributes, _ content: ActivityContent<TripAttributes.ContentState>) throws {
        let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
        current = activity
        // Swiped away or ended by the system. Coast's own end clears `current` first, so it isn't reported.
        watching?.cancel()
        watching = Task { [weak self] in
            for await state in activity.activityStateUpdates where state == .dismissed || state == .ended {
                guard let self, self.current?.id == activity.id else { return }
                self.current = nil
                self.onGone?()
                return
            }
        }
    }

    func update(_ content: ActivityContent<TripAttributes.ContentState>, alert: AlertConfiguration?) {
        guard let id = current?.id, current?.activityState != .dismissed else { return }
        run { await Self.find(id)?.update(content, alertConfiguration: alert) }
    }

    func end(_ content: ActivityContent<TripAttributes.ContentState>?, dismissAt: Date?) {
        let ids = content == nil ? Activity<TripAttributes>.activities.map(\.id) : [current?.id].compactMap { $0 }
        current = nil
        guard !ids.isEmpty else { return }
        let task = OneShotBackgroundTask(name: "End trip activity")
        run {
            for id in ids {
                await Self.find(id)?.end(content, dismissalPolicy: dismissAt.map { .after($0) } ?? .immediate)
            }
            await task.end()
        }
    }

    private nonisolated static func find(_ id: String) -> Activity<TripAttributes>? {
        Activity<TripAttributes>.activities.first { $0.id == id }
    }

    private func run(_ work: @escaping @Sendable () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }
}

/// The haptic and the notification for a trip that ends on its own (S22). The notification goes only to a rider who
/// allows them; Coast never asks for permission here. Tapping it opens Coast on the ended trip, with Resume.
@MainActor
final class SystemTripAlerts: TripAlerting {
    private let logger = Logger(subsystem: "Coast", category: "Trip")

    func haptic(success: Bool) {
        UINotificationFeedbackGenerator().notificationOccurred(success ? .success : .warning)
    }

    func notify(_ body: String) {
        let logger = logger
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.body = body
            if settings.soundSetting == .enabled { content.sound = .default }
            do {
                try await center.add(UNNotificationRequest(identifier: "coast.trip.ended", content: content, trigger: nil))
            } catch {
                logger.error("Trip ended notification failed, code \((error as NSError).code).")
            }
        }
    }
}
