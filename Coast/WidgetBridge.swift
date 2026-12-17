import Foundation
import OSLog
import UIKit
import WidgetKit

/// WidgetKit allows roughly 40 to 70 background reloads a day, so only state changes reload at once.
struct WidgetReloadPolicy {
    enum Action: Equatable { case skip, write, reload }

    static let foregroundInterval: TimeInterval = 5 * 60
    static let backgroundInterval: TimeInterval = 15 * 60
    static let writeInterval: TimeInterval = 60
    /// In the background a flapping link must not spend the daily budget on edges.
    static let urgentSpacing: TimeInterval = 60

    private(set) var lastWrite = Date.distantPast
    private(set) var lastReload = Date.distantPast
    /// Saved but not shown yet. Survives until the next reload.
    private var behind = false
    /// An urgent change saved but held back by `urgentSpacing`.
    private var urgentBehind = false

    mutating func next(_ new: WidgetSnapshot, since old: WidgetSnapshot?, at now: Date, foreground: Bool) -> Action {
        let urgent = old.map { Self.urgent(new, since: $0) } ?? true
        let changed = old.map { Self.readings(new) != Self.readings($0) } ?? true
        let fresher = new.asOf != old?.asOf
        guard urgent || changed || fresher || behind else { return .skip }
        let interval = foreground ? Self.foregroundInterval : Self.backgroundInterval
        // Foreground reloads don't count against the budget. In the background, only a ride
        // starting or ending skips the spacing.
        let rideEdge = old.map { $0.recording != new.recording } ?? true
        let spaced = now.timeIntervalSince(lastReload) >= Self.urgentSpacing
        let urgentNow = (urgent || urgentBehind) && (foreground || rideEdge || spaced)
        if urgentNow || now.timeIntervalSince(lastReload) >= interval {
            lastWrite = now
            lastReload = now
            behind = false
            urgentBehind = false
            return .reload
        }
        if urgent {
            lastWrite = now
            behind = true
            urgentBehind = true
            return .write
        }
        guard changed || now.timeIntervalSince(lastWrite) >= Self.writeInterval else { return .skip }
        lastWrite = now
        behind = true
        return .write
    }

    private static func urgent(_ new: WidgetSnapshot, since old: WidgetSnapshot) -> Bool {
        new.connected != old.connected || new.recording != old.recording ||
            new.charging?.value != old.charging?.value || new.rides != old.rides ||
            new.mode?.value != old.mode?.value || new.lights?.value != old.lights?.value ||
            (new.battery == nil) != (old.battery == nil) || new.belowReserve != old.belowReserve ||
            new.name != old.name || new.setup != old.setup || new.metric != old.metric || new.reserve != old.reserve
    }

    private static func readings(_ snapshot: WidgetSnapshot) -> [String] {
        [snapshot.battery.map { String($0.value) } ?? "—",
         snapshot.distance(snapshot.range?.value), snapshot.distance(snapshot.odometer?.value)]
    }
}

extension WidgetSnapshot {
    /// Merge the session's fresh readings into the last known ones. Each keeps its own date.
    @MainActor
    init(_ session: BoardSession, packet: WatchPacket, previous: WidgetSnapshot?) {
        let prefs = session.prefs
        let board = session.board
        let now = packet.sentAt
        self = previous ?? WidgetSnapshot()
        let sameEstimate = setup == prefs.setup.watchLabel && reserve == prefs.reserve
        name = prefs.boardName
        setup = prefs.setup.watchLabel
        art = prefs.setup.model.artwork
        metric = prefs.metric
        reserve = prefs.reserve
        connected = packet.connected
        recording = packet.recording
        rides = prefs.rides.sorted { $0.start > $1.start }.prefix(Self.rideLimit).map {
            RideSummary(start: $0.start, end: $0.end, miles: $0.miles, spent: $0.spent, interrupted: $0.interrupted)
        }
        // A range for other wheels or another reserve no longer applies.
        if !sameEstimate { range = nil }
        guard packet.connected else { return }
        func sample<Value>(_ value: Value?, _ field: Field) -> Sample<Value>? {
            guard let value, let date = board.dates[field] else { return nil }
            return Sample(value: value, date: date)
        }
        // The packet already applies Coast's freshness limits to these fields.
        if packet.readings[.battery] != nil {
            battery = sample(board.byte(.battery), .battery) ?? battery
            if packet.readings[.mode] != nil {
                mode = sample(board.modeName, .mode) ?? mode
                range = sample(session.rangeEstimate?.miles, .battery) ?? range
            }
        }
        if packet.readings[.odometer] != nil {
            odometer = sample(session.currentMileage?.total, .odometer) ?? odometer
        }
        if board.fresh(.charging, at: now, seconds: 25) {
            charging = sample(board.isCharging, .charging) ?? charging
        }
        if board.fresh(.lights, at: now, seconds: 12) {
            // Only Off and On are known widget states. Automatic (2) or anything else shows a dash.
            let byte = board.byte(.lights)
            lights = byte == 0 || byte == 1 ? sample(byte.map { $0 == 1 }, .lights) : nil
        }
    }
}

/// Copies readings to the widget and keeps the ride's Live Activity in step. Read-only.
@MainActor
final class WidgetBridge {
    static let shared = WidgetBridge()

    private struct Glance: Equatable {
        let packet: [String?]
        let connected, recording: Bool
        let setup: Setup
        let metric: Bool
        let reserve, rides: Int
        let name: String
    }

    private let store: WidgetStore
    private let defaults: UserDefaults
    private let reload: () -> Void
    private let ride: RideActivity?
    private let logger = Logger(subsystem: "Coast", category: "Widget")
    private var policy = WidgetReloadPolicy()
    private var last: WidgetSnapshot?
    private var glance: Glance?
    private var checked = Date.distantPast

    init(store: WidgetStore = .shared, defaults: UserDefaults = .standard, ride: RideActivity? = .shared,
         reload: @escaping () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: WidgetStore.kind) }) {
        self.store = store
        self.defaults = defaults
        self.ride = ride
        self.reload = reload
        last = store.read()
    }

    func update(_ session: BoardSession, _ packet: WatchPacket,
                foreground: Bool = UIApplication.shared.applicationState == .active) {
        guard !session.demo else { return }
        ride?.sync(session, at: packet.sentAt, foreground: foreground)
        guard store.url != nil else { return }

        let board = session.board
        let next = Glance(packet: [board.byte(.battery), board.byte(.charging), board.byte(.lights), board.selection]
                              .map { $0.map(String.init) },
                          connected: packet.connected, recording: packet.recording, setup: session.prefs.setup,
                          metric: session.prefs.metric, reserve: session.prefs.reserve,
                          rides: session.prefs.rides.count, name: session.prefs.boardName)
        // Speed arrives every second or two. Nothing on a widget needs that.
        guard next != glance || packet.sentAt.timeIntervalSince(checked) >= 5 else { return }
        glance = next
        checked = packet.sentAt

        // Never show one board's charge under another. The identifier stays in the app.
        let id = session.savedID?.uuidString
        let sameBoard = id != nil && id == defaults.string(forKey: "widgetBoard")
        if !sameBoard { defaults.set(id, forKey: "widgetBoard") }
        let snapshot = WidgetSnapshot(session, packet: packet, previous: sameBoard ? last : nil)
        let action = policy.next(snapshot, since: last, at: packet.sentAt, foreground: foreground)
        guard action != .skip else { return }
        do {
            try store.write(snapshot)
            last = snapshot
            if action == .reload { reload() }
        } catch {
            logger.error("Could not save widget readings, code \((error as NSError).code).")
        }
    }
}
