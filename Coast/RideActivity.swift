import ActivityKit
import OSLog
import UIKit

/// Send at most one update a second, only when something changed or the speed on screen is about to expire.
struct RideUpdateGate {
    private var last: RideAttributes.ContentState?
    private var expires: Date?
    private var sent = Date.distantPast

    mutating func send(_ state: RideAttributes.ContentState, expires next: Date?, at now: Date, lowPower: Bool) -> Bool {
        guard now.timeIntervalSince(sent) >= (lowPower ? 2 : 1) else { return false }
        let expiring = expires.map { $0.timeIntervalSince(now) <= 1.5 } ?? false
        guard state != last || (expiring && next != expires) else { return false }
        last = state
        expires = next
        sent = now
        return true
    }
}

/// The calls Coast makes to ActivityKit, so tests can cover refusal and dismissal.
@MainActor
protocol RideActivityHost {
    var allowed: Bool { get }
    func start(_ attributes: RideAttributes, _ content: ActivityContent<RideAttributes.ContentState>) throws
    func update(_ content: ActivityContent<RideAttributes.ContentState>)
    func end(_ content: ActivityContent<RideAttributes.ContentState>?, dismissAt: Date?)
}

/// Shows the recorded ride on the Lock Screen and in the Dynamic Island. Never touches the board.
@MainActor
final class RideActivity {
    static let shared = RideActivity()
    static let summaryTime: TimeInterval = 15 * 60

    private let host: any RideActivityHost
    private let logger = Logger(subsystem: "Coast", category: "Live Activity")
    private var ride: UUID?
    private var latest: RideAttributes.ContentState?
    private var showing = false
    private var swept = false
    private var gate = RideUpdateGate()
    /// A followed trip's activity is showing instead, with its own recording mark.
    private(set) var yielding = false

    init(host: any RideActivityHost = SystemRideActivityHost()) { self.host = host }

    /// Steps aside for the trip activity, so one presentation shows. Back on the next sync after the trip.
    func yield(_ on: Bool) {
        yielding = on
        guard on, ride != nil else { return }
        if showing { host.end(nil, dismissAt: nil) }
        ride = nil
        latest = nil
        showing = false
    }

    /// Safe to call on every reading. Starts, updates or ends to match the session.
    func sync(_ session: BoardSession, at now: Date = .now, foreground: Bool) {
        guard !session.demo, !yielding else { return }
        if let active = session.active {
            // ActivityKit refuses to start from the background. Try again when Coast is open.
            if ride != active.id, foreground { start(active, session, at: now) }
            if ride == active.id { update(session, at: now) }
        } else if let ride {
            let saved = session.prefs.rides.first { $0.id == ride }
            end(saved, prefs: session.prefs)
        } else if !swept {
            // Coast quit during a ride. Remove the activity it left behind.
            host.end(nil, dismissAt: nil)
        }
        swept = true
    }

    /// Hook: after `active = ride` in BoardSession.beginRide.
    func start(_ active: Ride, _ session: BoardSession, at now: Date = .now) {
        guard ride != active.id else { return }
        host.end(nil, dismissAt: nil)
        // One attempt per ride. A refusal or dismissal is the rider's choice.
        ride = active.id
        showing = false
        gate = RideUpdateGate()
        guard host.allowed else { return }
        let content = content(active, session, at: now)
        latest = content.state
        _ = gate.send(content.state, expires: content.staleDate, at: now, lowPower: false)
        do {
            try host.start(RideAttributes(start: active.start, unit: session.prefs.unit,
                                          speedUnit: session.prefs.speedUnit, startBattery: active.initial), content)
            showing = true
        } catch {
            logger.notice("Live Activity unavailable, code \((error as NSError).code).")
        }
    }

    /// Hook: BoardSession.publishReadings.
    func update(_ session: BoardSession, at now: Date = .now) {
        guard showing, let active = session.active, active.id == ride else { return }
        let content = content(active, session, at: now)
        guard gate.send(content.state, expires: content.staleDate, at: now,
                        lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) else { return }
        latest = content.state
        host.update(content)
    }

    /// Hook: after `active = nil` in BoardSession.endRide. Pass nil if the ride wasn't saved.
    func end(_ saved: Ride?, prefs: Preferences) {
        defer { ride = nil; latest = nil; showing = false }
        guard showing else { return }
        guard let saved, var state = latest else { host.end(nil, dismissAt: nil); return }
        state.phase = saved.interrupted ? .interrupted : .saved
        state.speed = nil
        state.distance = prefs.number(saved.miles, digits: 2)
        state.battery = saved.remaining
        state.belowReserve = saved.remaining <= prefs.reserve
        state.end = saved.end
        host.end(ActivityContent(state: state, staleDate: nil), dismissAt: .now.addingTimeInterval(Self.summaryTime))
    }

    private func content(_ active: Ride, _ session: BoardSession,
                         at now: Date) -> ActivityContent<RideAttributes.ContentState> {
        let prefs = session.prefs
        let speed = session.correctedSpeed(at: now).map { Int(($0 * prefs.conversion).rounded()) }
        // iOS marks the activity stale at this date, even if Coast is suspended. The speed becomes a dash.
        let read = speed == nil ? now.addingTimeInterval(32) : (session.board.dates[.speed] ?? now)
        return ActivityContent(
            state: .init(speed: speed, distance: prefs.number(active.miles, digits: 2), battery: active.remaining,
                         belowReserve: active.remaining <= prefs.reserve),
            staleDate: read.addingTimeInterval(3))
    }
}

/// One background task that ends exactly once, from its work or from its expiration handler.
@MainActor
final class OneShotBackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid
    private let finish: (UIBackgroundTaskIdentifier) -> Void

    init(name: String,
         begin: (String, @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { name, expired in
             UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
         },
         finish: @escaping (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }) {
        self.finish = finish
        var expired: (() -> Void)?
        id = begin(name) { expired?() }
        expired = { [weak self] in self?.end() }
    }

    var ended: Bool { id == .invalid }

    func end() {
        guard id != .invalid else { return }
        let current = id
        id = .invalid
        finish(current)
    }
}

/// Runs ActivityKit calls in order. An update sent before an end can't arrive after it.
@MainActor
final class SystemRideActivityHost: RideActivityHost {
    private var current: Activity<RideAttributes>?
    private var queue: Task<Void, Never>?

    var allowed: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(_ attributes: RideAttributes, _ content: ActivityContent<RideAttributes.ContentState>) throws {
        current = try Activity.request(attributes: attributes, content: content, pushType: nil)
    }

    func update(_ content: ActivityContent<RideAttributes.ContentState>) {
        guard let id = current?.id, current?.activityState != .dismissed else { return }
        run { await Self.find(id)?.update(content) }
    }

    func end(_ content: ActivityContent<RideAttributes.ContentState>?, dismissAt: Date?) {
        let ids = content == nil ? Activity<RideAttributes>.activities.map(\.id) : [current?.id].compactMap { $0 }
        current = nil
        guard !ids.isEmpty else { return }
        // A ride can end in the background, just before iOS suspends Coast. Apple: a task not
        // ended before time expires gets the app killed, so expiry ends it too.
        let task = OneShotBackgroundTask(name: "End ride activity")
        run {
            for id in ids {
                await Self.find(id)?.end(content, dismissalPolicy: dismissAt.map { .after($0) } ?? .immediate)
            }
            await task.end()
        }
    }

    private nonisolated static func find(_ id: String) -> Activity<RideAttributes>? {
        Activity<RideAttributes>.activities.first { $0.id == id }
    }

    private func run(_ work: @escaping @Sendable () async -> Void) {
        let previous = queue
        queue = Task {
            await previous?.value
            await work()
        }
    }
}
