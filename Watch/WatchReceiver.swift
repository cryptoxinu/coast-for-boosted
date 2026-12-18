import Foundation
import Observation
import OSLog
import WatchConnectivity
import WatchKit
import WidgetKit

@MainActor @Observable
final class WatchReceiver: NSObject, WCSessionDelegate {
    /// The newest packet from iPhone, live or cached.
    private(set) var packet: WatchPacket?
    /// The newest packet that carried board readings. Used for last known values and complications.
    private(set) var readings: WatchPacket?
    /// Result of the last ride request, for a short status line.
    private(set) var commandStatus: WatchCommandReply?
    private(set) var commandStatusAt: Date?
    private(set) var reachable = false
    /// The followed trip's leg and next turn, while the phone navigates. Set by the controller, whose desk takes
    /// trip packets.
    private(set) var nav: WatchNav?
    @ObservationIgnored var onPacket: ((WatchPacket) -> Void)?
    /// Every trip packet, live, queued or from the application context, for the controller's desk (S18).
    @ObservationIgnored var onNavData: ((Data) -> Void)?
    /// The application context says there's no trip.
    @ObservationIgnored var onNavForget: (() -> Void)?
    /// Coast came forward: what the trip shows now.
    @ObservationIgnored var onNavRefresh: (() -> Void)?
    /// The session activated, with or without anything from the phone.
    @ObservationIgnored var onActivated: (() -> Void)?
    @ObservationIgnored var foreground = false
    @ObservationIgnored private var activating = false
    @ObservationIgnored private var waiting = false
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var lastRequest: ContinuousClock.Instant?
    @ObservationIgnored private var pendingCommand: WatchCommand?
    /// Turns "Waiting for iPhone…" into "iPhone not reachable" when a queued request gets too old to send.
    @ObservationIgnored private var expiry: Task<Void, Never>?
    /// Heart rate waiting for the session to activate.
    @ObservationIgnored private var pendingHeartRate: Data?
    /// Answers about the phone's trip workout, waiting for the session to activate.
    @ObservationIgnored private var pendingAcks: [Data] = []
    /// A start the iPhone may still be acting on, so ending the workout must withdraw it.
    @ObservationIgnored private var startSentAt: Date?
    @ObservationIgnored private var store = WatchPacketStore(defaults: .standard)
    @ObservationIgnored private var reloads = ComplicationReloadPolicy()
    @ObservationIgnored private var savedSummary: WatchComplication?
    @ObservationIgnored private let shared = UserDefaults(suiteName: WatchComplication.appGroup)
    private let logger = Logger(subsystem: "Coast", category: "Watch")

    override init() {
        super.init()
        let saved = store.load()
        packet = saved.latest
        readings = saved.readings
    }

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate !== self { session.delegate = self }
        if session.activationState == .notActivated && !activating {
            activating = true
            session.activate()
        } else {
            reachable = session.isReachable
            loadContext()
        }
        refreshNav()
    }

    /// A trip the phone went quiet on is forgotten after `WatchNav.forgetAfter`, checked whenever Coast comes forward.
    func refreshNav() { onNavRefresh?() }

    func show(_ nav: WatchNav?) {
        if self.nav != nav { self.nav = nav }
    }

    /// One firm tap for a turn, Apple's failure pattern for leaving the route. watchOS plays them only while Coast
    /// is in front or a workout runs; otherwise the trip Live Activity's alert is what reaches the wrist. Taps are
    /// best effort. Apple's turn haptics need a Watch location session, which Coast doesn't run.
    func play(_ kind: WatchNav.Tap.Kind) {
        WKInterfaceDevice.current().play(kind == .turn ? .notification : .failure)
    }

    /// Returning completes SwiftUI's watchConnectivity task. Never wake the phone for cached data.
    func receiveBackgroundUpdate() async {
        guard WCSession.isSupported(), !Task.isCancelled else { return }
        start()
        let session = WCSession.default
        let deadline = ContinuousClock.now + .seconds(2)
        while activating || (session.activationState == .activated && session.hasContentPending) {
            guard ContinuousClock.now < deadline else { break }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
        if !Task.isCancelled { loadContext() }
    }

    func pauseRequests() {
        visible = false
        waiting = false
    }

    func requestUpdate() {
        guard WCSession.isSupported() else { return }
        visible = true
        waiting = true
        let session = WCSession.default
        if session.activationState == .notActivated { start() }
        sendIfReady()
    }

    /// Ride requests go only as live messages, which wake Coast on iPhone. A request that cannot
    /// be sent now is retried when iPhone becomes reachable, until it is 30 seconds old.
    func send(_ kind: WatchCommandKind, ride: Date? = nil) {
        pendingCommand = WatchCommand(kind: kind, issuedAt: .now, ride: ride)
        commandStatus = nil
        sendPendingCommand()
    }

    /// Queues one ride's heart rate for iPhone. `transferUserInfo` delivers it in order, in the
    /// background, even when Coast on iPhone isn't running or reachable now.
    func send(heartRate payload: WatchHeartRate) {
        guard WCSession.isSupported() else { return }
        guard let data = try? payload.encoded(), data.count <= WatchHeartRate.maximumBytes else {
            logger.error("Heart rate not sent.")
            return
        }
        pendingHeartRate = data
        if WCSession.default.activationState == .activated { sendPendingHeartRate() } else { start() }
    }

    /// Tells iPhone whether the trip workout it asked for runs. Queued with `transferUserInfo`, in order, so it arrives
    /// even with Coast on iPhone in the background.
    func send(workoutAck ack: WatchWorkoutAck) {
        guard WCSession.isSupported(), let data = try? JSONEncoder().encode(ack) else { return }
        pendingAcks.append(data)
        if WCSession.default.activationState == .activated { sendPendingAcks() } else { start() }
    }

    private func sendPendingAcks() {
        guard WCSession.default.activationState == .activated else { return }
        for data in pendingAcks { WCSession.default.transferUserInfo([WatchWorkoutAck.key: data]) }
        pendingAcks = []
    }

    private func sendPendingHeartRate() {
        guard let data = pendingHeartRate, WCSession.default.activationState == .activated else { return }
        pendingHeartRate = nil
        WCSession.default.transferUserInfo([WatchHeartRate.key: data])
    }

    func clearCommandStatus() {
        commandStatus = nil
    }

    /// The rider ended a watch ride before the iPhone ride began: don't start one later.
    func cancelPendingStart() {
        if pendingCommand?.kind == .startRide { pendingCommand = nil }
        if [.starting, .refused, .waiting].contains(commandStatus?.outcome) { commandStatus = nil }
        if let sent = startSentAt, Date.now.timeIntervalSince(sent) < WatchCommand.startWindow { send(.endRide) }
        startSentAt = nil
    }

    private func setStatus(_ reply: WatchCommandReply) {
        commandStatus = reply
        commandStatusAt = .now
    }

    private func sendPendingCommand() {
        guard let command = pendingCommand else { return }
        let unsent = command.unsent(at: .now)
        guard unsent == .waiting else {
            pendingCommand = nil
            setStatus(unsent)
            return
        }
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable, let data = try? command.encoded() else {
            // Retried when iPhone becomes reachable. Says so, and says it gave up once the request is too old.
            setStatus(unsent)
            expiry?.cancel()
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, command.issuedAt.addingTimeInterval(WatchCommand.maxAge).timeIntervalSinceNow)))
                guard !Task.isCancelled, let self, self.pendingCommand == command else { return }
                self.sendPendingCommand()
            }
            return
        }
        expiry?.cancel()
        pendingCommand = nil
        startSentAt = command.kind == .startRide ? command.issuedAt : nil
        WCSession.default.sendMessageData(data, replyHandler: { @Sendable [weak self] data in
            let reply = WatchCommandReply.decode(data) ?? .refused("Update Coast on iPhone")
            Task { @MainActor [weak self] in self?.setStatus(reply) }
        }) { @Sendable [weak self] error in
            let code = (error as NSError).code
            Task { @MainActor [weak self] in
                self?.logger.notice("Ride request missed, code \(code).")
                self?.setStatus(.refused("iPhone not reachable"))
            }
        }
    }

    private func sendIfReady() {
        guard waiting, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        let now = ContinuousClock.now
        if let lastRequest, now - lastRequest < .seconds(1) { return }
        waiting = false
        lastRequest = now
        session.sendMessageData(WatchPacket.refresh, replyHandler: { @Sendable [weak self] data in
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.receive(data) }
        }) { @Sendable error in
            Logger(subsystem: "Coast", category: "Watch").debug("Phone refresh missed, code \((error as NSError).code).")
        }
    }

    private func loadContext() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        receive(context: WCSession.default.receivedApplicationContext)
    }

    /// The context holds the latest state and, separately, the last snapshot with board readings,
    /// which the phone keeps after it disconnects from the board.
    private func receive(context: [String: Any]) {
        if let data = context["coast.readings"] as? Data, let snapshot = decode(data),
           snapshot.connected, !snapshot.readings.isEmpty, snapshot.sentAt > readings?.sentAt ?? .distantPast {
            readings = snapshot
            store.saveReadings(snapshot)
            updateComplication()
        }
        if let data = context["coast.snapshot"] as? Data { receive(data) }
        if let data = context[WatchNav.key] as? Data {
            receive(nav: data)
        } else if let nav, let data = context["coast.snapshot"] as? Data, let sent = decode(data)?.sentAt, sent > nav.sentAt {
            // A newer context without a trip, as from a phone that relaunched: nothing is being followed.
            onNavForget?()
        }
    }

    private func receive(nav data: Data) { onNavData?(data) }

    private func decode(_ data: Data) -> WatchPacket? {
        guard data.count <= 32_768, let incoming = try? JSONDecoder().decode(WatchPacket.self, from: data),
              incoming.sentAt.timeIntervalSinceNow <= 5 else {
            logger.notice("Discarded invalid watch readings.")
            return nil
        }
        return incoming
    }

    private func receive(_ data: Data) {
        guard let incoming = decode(data) else { return }
        // Background context can arrive after a live message. Preserve the phone timestamp.
        if let packet, packet.sentAt >= incoming.sentAt { return }
        packet = incoming
        if incoming.noBoard == true, readings != nil { forgetBoard() }
        if incoming.rideStart != nil { startSentAt = nil }
        if let notice = incoming.rideNotice, commandStatus?.outcome == .starting,
           let at = commandStatusAt, incoming.sentAt > at {
            startSentAt = nil
            setStatus(.refused(notice))
        }
        if incoming.connected && !incoming.readings.isEmpty { readings = incoming }
        store.save(incoming, readings: readings, at: .now)
        updateComplication()
        onPacket?(incoming)
    }

    /// The iPhone forgot its board. Its last readings go from the Watch and the complications too.
    private func forgetBoard() {
        readings = nil
        store.clearReadings()
        shared?.removeObject(forKey: WatchComplication.key)
        savedSummary = nil
        reloads = ComplicationReloadPolicy()
        WidgetCenter.shared.reloadTimelines(ofKind: WatchComplication.kind)
    }

    /// Writes the summary for the widget extension and reloads it only for a visible change.
    private func updateComplication(_ summary: WatchComplication? = nil) {
        guard let settings = packet?.dashboard ?? readings?.dashboard,
              var next = summary ?? WatchComplication(readings: readings, settings: settings) else { return }
        next.accent = settings.accent
        next.focus = settings.complication
        next.riding = packet.map { $0.rideStart != nil && $0.isRecent(at: .now) } ?? false
        let saved = savedSummary ?? WatchComplication.load(from: shared)
        if let saved, saved.asOf > next.asOf { return }
        // Live packets arrive about once a second. Rewrite the shared file only when a value
        // changes or the "as of" time moves by a minute.
        var aged = next
        aged.asOf = saved?.asOf ?? next.asOf
        guard saved != aged || next.asOf.timeIntervalSince(saved?.asOf ?? .distantPast) >= 60 else { return }
        next.save(to: shared)
        savedSummary = next
        if reloads.shouldReload(next, at: .now, foreground: foreground) {
            WidgetCenter.shared.reloadTimelines(ofKind: WatchComplication.kind)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        let active = state == .activated
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.activating = false
            self.reachable = active && reachable
            guard active else {
                self.logger.notice("Phone session unavailable.")
                return
            }
            self.loadContext()
            self.onActivated?()
            self.sendIfReady()
            self.sendPendingCommand()
            self.sendPendingHeartRate()
            self.sendPendingAcks()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reachable = reachable
            if reachable && self.pendingCommand != nil { self.sendPendingCommand() }
            guard self.visible else { return }
            if !reachable { self.lastRequest = nil }
            self.waiting = true
            self.sendIfReady()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let snapshot = context["coast.snapshot"] as? Data
        let readings = context["coast.readings"] as? Data
        let nav = context[WatchNav.key] as? Data
        Task { @MainActor [weak self] in
            var context: [String: Any] = [:]
            context["coast.snapshot"] = snapshot
            context["coast.readings"] = readings
            context[WatchNav.key] = nav
            self?.receive(context: context)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let data = message[WatchNav.key] as? Data else { return }
        Task { @MainActor [weak self] in self?.receive(nav: data) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data) {
        Task { @MainActor [weak self] in self?.receive(data) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        // A trip end, queued so it arrives even when its live message didn't (S18).
        if let data = userInfo[WatchNav.key] as? Data {
            Task { @MainActor [weak self] in self?.receive(nav: data) }
            return
        }
        guard let data = userInfo[WatchComplication.key] as? Data, data.count <= 4096,
              let summary = try? JSONDecoder().decode(WatchComplication.self, from: data) else { return }
        Task { @MainActor [weak self] in self?.updateComplication(summary) }
    }
}

#if DEBUG && targetEnvironment(simulator)
extension WatchReceiver {
    /// Screenshot fixture: `-watch-sample board|gps|dashboard|ride|offline|nav|nav-transit`. Simulator debug builds only.
    func startSample(_ page: String) {
        let trip = UUID()
        var sequence: Int64 = 0
        Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = Date.now
                if page.hasPrefix("nav") {
                    sequence += 1
                    self.nav = Self.sampleNav(trip: trip, sequence: sequence, transit: page == "nav-transit", at: now)
                }
                var settings = WatchDashboard()
                settings.openingPage = page == "offline" ? .dashboard : (page == "offline-board" ? .board : (WatchPage(rawValue: page) ?? .board))
                let until = now.addingTimeInterval(3)
                let readings: [WatchMetric: WatchReading] = [
                    .speed: WatchReading(value: "18.4", unit: "mph", validUntil: until),
                    .battery: WatchReading(value: "76", unit: "%", validUntil: until),
                    .odometer: WatchReading(value: "327.4", unit: "mi", validUntil: until),
                    .range: WatchReading(value: "6.8", unit: "mi", validUntil: until),
                ]
                let live = WatchPacket(sentAt: now, connected: true, recording: true, dashboard: settings,
                                       setup: "80 mm · 56T", readings: readings,
                                       gpsSpeed: WatchReading(value: "17.9", unit: "mph", validUntil: until),
                                       gpsAccuracy: "±0.4 mph", rideStart: now.addingTimeInterval(-754))
                if page.hasPrefix("offline") {
                    let old = WatchPacket(sentAt: now.addingTimeInterval(-720), connected: true, recording: false,
                                      dashboard: settings, setup: live.setup, readings: readings)
                    self.readings = old
                    self.packet = WatchPacket(sentAt: now, connected: false, recording: false, dashboard: settings,
                                         setup: live.setup, readings: [:])
                    return
                }
                self.packet = live
                self.readings = live
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private static func sampleNav(trip: UUID, sequence: Int64, transit: Bool, at now: Date) -> WatchNav {
        let path = [(40.71935, -73.95716), (40.72203, -73.96197), (40.71662, -73.96610)].map { WatchNav.Point(lat: $0.0, lon: $0.1) }
        var nav = WatchNav(trip: trip, sequence: sequence, sentAt: now, validUntil: now.addingTimeInterval(10), leg: .skate,
                           title: "Skate to Grand St", symbol: "arrow.turn.up.left", distance: "350 ft",
                           text: "Turn left onto Kent Ave", progress: 0.42, path: path, position: WatchNav.Point(lat: 40.72085, lon: -73.95985))
        if transit {
            nav.leg = .transit
            nav.title = "Board the L toward 8 Av at Bedford Av"
            nav.symbol = "tram.fill"
            nav.distance = nil
            nav.text = "Board the L toward 8 Av at Bedford Av"
            nav.path = []
            nav.position = nil
            nav.transit = .init(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: nil, action: "Board",
                                toward: "8 Av", departs: now.addingTimeInterval(360), source: "scheduled", next: "Lorimer St")
        }
        return nav
    }
}
#endif
