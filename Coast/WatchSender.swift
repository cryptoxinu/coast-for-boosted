import Foundation
import OSLog
import os
import WatchConnectivity

extension WatchPacket {
    /// A change the Watch must get through the application context, not just live messages.
    func stateChanged(since previous: WatchPacket?) -> Bool {
        previous?.connected != connected || previous?.recording != recording ||
            previous?.dashboard != dashboard || previous?.setup != setup || previous?.rideStart != rideStart ||
            previous?.rideNotice != rideNotice
    }
}

/// Coalesce samples until a fixed deadline. A refresh within that interval
/// must still get a response even if the readings haven't changed.
struct WatchLiveDelivery {
    enum Action: Equatable {
        case idle, send, schedule(ContinuousClock.Instant)
    }

    private var last: WatchPacket?
    private var lastAttempt: ContinuousClock.Instant?
    private var refreshPending = false

    mutating func next(_ packet: WatchPacket, at now: ContinuousClock.Instant, reachable: Bool,
                       requested: Bool, lowPower: Bool) -> Action {
        guard reachable else {
            self = Self()
            return .idle
        }
        refreshPending = refreshPending || requested
        guard refreshPending || packet != last else { return .idle }
        if let lastAttempt, !packet.stateChanged(since: last) {
            let interval: Duration = lowPower ? .seconds(2) : .milliseconds(900)
            let deadline = lastAttempt + interval
            if now < deadline { return .schedule(deadline) }
        }
        refreshPending = false
        lastAttempt = now
        last = packet
        return .send
    }
}

/// WatchConnectivity reply handlers are not marked Sendable. Each is called exactly once.
private struct ReplyOnce: @unchecked Sendable {
    let send: (Data) -> Void
}

/// The watch can request the last published snapshot and ask to start or finish a ride.
/// It has no path to the board, and no command changes a board setting.
@MainActor
final class WatchSender: NSObject, WCSessionDelegate {
    /// Handles a validated watch request on the main actor and returns the reply to send.
    var onCommand: ((WatchCommand) -> WatchCommandReply)?
    /// Heart rate from a finished Watch workout. Arrives once per workout, queued by watchOS.
    var onHeartRate: ((WatchHeartRate) -> Void)?
    /// The Watch's word on a trip workout: it runs, or it couldn't start.
    var onWorkoutAck: ((WatchWorkoutAck) -> Void)?
    private var complicationTransfer = ComplicationTransferPolicy()
    /// The newest packet with board readings, kept after the board disconnects so the watch
    /// and complications can show a last known snapshot with its time. Saved across launches.
    private var readings: WatchPacket?
    private var readingsStore = WatchPacketStore(defaults: .standard)
    private var wasConnected = false

    override init() {
        super.init()
        readings = readingsStore.load().readings
    }

    // WatchConnectivity delivers reply callbacks on its own serial queue.
    private nonisolated let snapshot = OSAllocatedUnfairLock<WatchPacket?>(initialState: nil)
    private var contextAttempt: WatchPacket?
    private var retryContext = false
    private var activating = false
    private var delivery = WatchLiveDelivery()
    private var deadline: ContinuousClock.Instant?
    private var pending: Task<Void, Never>?
    private var contextTime: ContinuousClock.Instant?
    /// Trip packets: live, queued and the application context's entry for a Watch app opened later.
    private var outbox = WatchNavOutbox()
    private var navContext: Data? { outbox.context.flatMap { try? $0.encoded() } }
    private var navDirty = false
    private let logger = Logger(subsystem: "Coast", category: "Watch")

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        if session.activationState == .notActivated {
            guard !activating else { return }
            activating = true
            session.activate()
        } else { sendLatest() }
    }

    func publish(_ packet: WatchPacket) {
        snapshot.withLock { $0 = packet }
        if packet.noBoard == true, readings != nil {
            // Forget board: the context goes out without the old board's readings.
            readings = nil
            readingsStore.clearReadings()
            contextAttempt = nil
        }
        if packet.connected && !packet.readings.isEmpty {
            readings = packet
            readingsStore.save(packet, readings: packet, at: .now)
        }
        // The disconnect packet carries the final snapshot in the application context.
        let disconnected = wasConnected && !packet.connected
        wasConnected = packet.connected
        if disconnected, let readings { readingsStore.saveReadings(readings) }
        sendLatest(forceContext: disconnected)
        sendComplication(for: packet, force: disconnected)
    }

    /// Best effort only: the budget is small, and the application context carries the same data.
    private func sendComplication(for packet: WatchPacket, force: Bool) {
        guard WCSession.isSupported(), var summary = WatchComplication(readings: readings, settings: packet.dashboard) else { return }
        summary.riding = packet.rideStart != nil
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              complicationTransfer.shouldSend(summary, at: .now, enabled: session.isComplicationEnabled,
                                              remaining: session.remainingComplicationUserInfoTransfers, force: force),
              let data = try? JSONEncoder().encode(summary) else { return }
        session.transferCurrentComplicationUserInfo([WatchComplication.key: data])
    }

    private func schedule(_ next: ContinuousClock.Instant?) {
        guard next != deadline else { return }
        pending?.cancel()
        deadline = next
        pending = nil
        guard let next else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(until: next, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled, let self, self.deadline == next else { return }
            self.deadline = nil
            self.pending = nil
            // Recheck the active watch and use the newest packet, preserving its timestamps.
            self.sendLatest()
        }
    }

    private func sendLatest(requested: Bool = false, forceContext: Bool = false) {
        guard let packet = snapshot.withLock({ $0 }), WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            resetDelivery()
            return
        }

        let now = ContinuousClock.now
        let cacheDue = contextTime.map { now - $0 >= .seconds(retryContext ? 10 : 60) } ?? true
        let cache = navDirty || (forceContext && contextAttempt != packet) || packet.stateChanged(since: contextAttempt) ||
            (cacheDue && (retryContext || (packet.connected && contextAttempt != packet)))
        let live = delivery.next(packet, at: now, reachable: session.isReachable,
                                 requested: requested, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        if case .schedule(let next) = live { schedule(next) } else { schedule(nil) }
        guard live == .send || cache else { return }

        let data: Data
        do { data = try JSONEncoder().encode(packet) }
        catch {
            logger.error("Could not encode watch readings.")
            return
        }
        if cache {
            contextAttempt = packet
            contextTime = now
            var context: [String: Any] = ["coast.snapshot": data]
            if let readings, let saved = try? JSONEncoder().encode(readings) { context["coast.readings"] = saved }
            if let navContext { context[WatchNav.key] = navContext }
            do {
                try session.updateApplicationContext(context)
                retryContext = false
                navDirty = false
            } catch {
                retryContext = true
                logger.error("Watch context update failed, code \((error as NSError).code).")
            }
        }
        if live == .send {
            session.sendMessageData(data, replyHandler: nil) { @Sendable error in
                Logger(subsystem: "Coast", category: "Watch").debug("Watch delivery missed, code \((error as NSError).code).")
            }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor [weak self] in self?.activating = false }
        guard state == .activated else {
            Logger(subsystem: "Coast", category: "Watch").notice("Watch session unavailable.")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.deliver(self.outbox.activated())
            self.sendLatest(requested: true)
            NotificationCenter.default.post(name: .coastWatchStateChanged, object: nil)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        // No transfers are started while the session switches watches.
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.resetDelivery()
            self?.activating = false
            self?.start()
        }
    }

    /// Paired, unpaired, Coast installed or removed: the trip setting's footer reads it again.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.resetDelivery()
            self?.sendLatest()
            NotificationCenter.default.post(name: .coastWatchStateChanged, object: nil)
        }
    }

    private func resetDelivery() {
        contextAttempt = nil
        retryContext = false
        contextTime = nil
        schedule(nil)
        delivery = WatchLiveDelivery()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        // When live messages stop, leave the newest state in the application context.
        let reachable = session.isReachable
        Task { @MainActor [weak self] in self?.sendLatest(requested: reachable, forceContext: !reachable) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data,
                             replyHandler: @escaping (Data) -> Void) {
        if let command = WatchCommand.decode(data, now: .now) {
            let reply = ReplyOnce(send: replyHandler)
            Task { @MainActor [weak self] in
                let answer = self?.onCommand?(command) ?? .refused("Open Coast on iPhone")
                reply.send((try? JSONEncoder().encode(answer)) ?? Data())
            }
            return
        }
        // Reply on the incoming channel. A second outbound send may be unavailable.
        let packet = snapshot.withLock { $0 }
        do {
            replyHandler(try WatchPacket.reply(to: data, latest: packet))
        } catch {
            Logger(subsystem: "Coast", category: "Watch").error("Could not encode watch reply.")
            replyHandler(Data())
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let field = userInfo[WatchWorkoutAck.key] {
            guard let data = field as? Data, data.count <= 1_024,
                  let ack = try? JSONDecoder().decode(WatchWorkoutAck.self, from: data) else {
                Logger(subsystem: "Coast", category: "Watch").notice("Discarded invalid workout answer.")
                return
            }
            Task { @MainActor [weak self] in self?.onWorkoutAck?(ack) }
            return
        }
        guard let data = userInfo[WatchHeartRate.key] as? Data else { return }
        guard let payload = WatchHeartRate.decode(data) else {
            Logger(subsystem: "Coast", category: "Watch").notice("Discarded invalid heart rate.")
            return
        }
        Task { @MainActor [weak self] in self?.onHeartRate?(payload) }
    }

    // Earlier versions request a one-way refresh.
    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data) {
        guard data == WatchPacket.refresh else { return }
        Task { @MainActor [weak self] in self?.sendLatest(requested: true) }
    }
}

extension WatchSender: NavSending {
    /// Through `WatchNavOutbox`: live while the Watch is reachable, an end also queued, and the trip's last state,
    /// without a tap or place, in the application context. A message can still arrive late, so the Watch drops a tap
    /// older than a few seconds: taps are best effort.
    func send(nav: WatchNav) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        let active = session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        deliver(outbox.send(nav, active: active, reachable: active && session.isReachable))
    }

    /// Forget board: the trip leaves the application context, and nothing with a place stays queued.
    func forgetTrip() {
        guard WCSession.isSupported() else { return }
        if WCSession.default.activationState == .activated { dropQueuedPlaces() }
        navDirty = true
        deliver(outbox.forget())
    }

    private func deliver(_ outs: [WatchNavOutbox.Out]) {
        guard !outs.isEmpty, WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let session = WCSession.default
        for out in outs {
            switch out {
            case .message(let nav):
                guard let data = try? nav.encoded() else { continue }
                session.sendMessage([WatchNav.key: data], replyHandler: nil) { @Sendable error in
                    Logger(subsystem: "Coast", category: "Watch").debug("Watch navigation missed, code \((error as NSError).code).")
                }
            case .queue(let nav):
                guard let data = try? nav.encoded() else { continue }
                dropQueuedPlaces()
                // Delivered in order once the Watch app runs; the Watch takes a repeat's state once.
                session.transferUserInfo([WatchNav.key: data])
            case .context:
                navDirty = true
            }
        }
        guard navDirty else { return }
        if snapshot.withLock({ $0 }) == nil {
            try? session.updateApplicationContext(navContext.map { [WatchNav.key: $0] } ?? [:])
            navDirty = false
        } else { sendLatest() }
    }

    /// Trip packets with a place that earlier versions queued for a Watch out of reach. Cancelled at a trip's end and
    /// at Forget board, so they never reach the Watch late.
    private func dropQueuedPlaces() {
        for transfer in WCSession.default.outstandingUserInfoTransfers {
            guard let data = transfer.userInfo[WatchNav.key] as? Data,
                  let nav = try? JSONDecoder().decode(WatchNav.self, from: data), nav.holdsPlace else { continue }
            transfer.cancel()
        }
    }
}

extension BoardSession {
    var watchRideContext: WatchRideContext {
        WatchRideContext(demo: demo, live: state == .live, recording: active != nil,
                         busy: awaitingMileage || pending != nil,
                         rideStart: active?.start)
    }

    /// The Watch's one way in. An End withdraws a start that hasn't begun. A start without a live link on screen goes
    /// through the ride connection, read-only to the saved board, as the Dashboard's does. Anything else uses the
    /// same ride boundary as the Dashboard buttons: a fresh odometer read, then start or finish. Nothing here writes,
    /// or changes modes or lights.
    func handleWatch(_ command: WatchCommand) -> WatchCommandReply {
        if command.kind == .endRide, cancelRideFromWatch() { return .cancelled }
        if command.kind == .startRide, let reply = startRideFromWatch() { return reply }
        switch WatchCommandPolicy.decide(command.kind, context: watchRideContext, ride: command.ride) {
        case .reply(let reply):
            return reply
        case .requestStart:
            requestBoundary(.start)
            watchRequestedBoundary()
            if active != nil { return .recording }
            return awaitingMileage ? .starting : .refused("Couldn’t start. Check iPhone.")
        case .requestFinish:
            requestBoundary(.finish)
            return active == nil ? .saved : .finishing
        }
    }
}

extension Notification.Name {
    /// The paired Watch, or Coast on it, changed, or the session activated. Posted on the main actor.
    static let coastWatchStateChanged = Notification.Name("coast.watchStateChanged")
}
