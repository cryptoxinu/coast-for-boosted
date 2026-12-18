import HealthKit
import Observation
import WatchKit

/// Joins the watch workout to the iPhone ride. Ending on either device ends both, except when
/// watchOS ends the workout on its own: the iPhone ride keeps recording. A guided trip's workout is decided by
/// `WatchTripDesk`, which this controller feeds and obeys.
@MainActor @Observable
final class WatchRideController {
    let receiver: WatchReceiver
    let workout: RideWorkout
    @ObservationIgnored private var link = WatchRideLink()
    /// The trip inbox and who owns the workout. Its owner is saved across a relaunch.
    @ObservationIgnored private var desk: WatchTripDesk
    @ObservationIgnored private var savedOwner: WatchWorkoutOwner?
    @ObservationIgnored private var savedNext: WatchWorkoutOwner?
    private static let ownerKey = "coast.watch.workoutOwner"
    /// A phone start waiting for the last workout to end, saved so a kill in those seconds doesn't lose it.
    private static let nextKey = "coast.watch.workoutNext"
    /// Wakes for the desk's next check: a start nobody claimed, or a trip gone quiet. Re-armed only when the check comes
    /// sooner; a wake before it is due finds nothing and arms again.
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var armedFor: Date?
    /// The iPhone ride this workout joined, and when it stopped recording, so its heart rate goes to that ride only.
    @ObservationIgnored private var phoneRide: Date?
    @ObservationIgnored private var phoneRideEnd: Date?

    init(receiver: WatchReceiver, workout: RideWorkout = .shared) {
        self.receiver = receiver
        self.workout = workout
        let saved = Self.load(Self.ownerKey), next = Self.load(Self.nextKey)
        desk = WatchTripDesk(owner: saved, next: next)
        savedOwner = saved
        savedNext = next
        receiver.onPacket = { [weak self] packet in self?.observe(packet) }
        receiver.onNavData = { [weak self] data in self?.receive(nav: data) }
        receiver.onNavForget = { [weak self] in
            self?.desk.forgetTrip()
            self?.showNav()
        }
        receiver.onNavRefresh = { [weak self] in self?.showNav() }
        receiver.onActivated = { [weak self] in self?.reconcile() }
        workout.onEnd = { [weak self] ending in self?.workoutEnded(ending) }
        workout.onHeartRate = { [weak self] trace in self?.sendHeartRate(trace) }
        workout.onRunning = { [weak self] in self?.perform(self?.desk.running(now: .now) ?? .none) }
        workout.onRecovered = { [weak self] running in self?.recovered(running) }
        workout.onStartFailed = { [weak self] in self?.perform(self?.desk.startFailed(now: .now) ?? .none) }
        if let settings = receiver.packet?.dashboard { workout.savesToHealth = settings.savesToHealth }
        // A start HealthKit delivered before this controller existed.
        if let configuration = WatchAppDelegate.pendingStart {
            WatchAppDelegate.pendingStart = nil
            startFromPhone(configuration)
        }
        // The silence and claim timeouts run from launch, whether or not the phone says anything.
        arm()
    }

    /// A phone ride the watch can join with one tap.
    var phoneRideWaiting: Bool {
        guard let packet = receiver.packet, packet.rideStart != nil, !workout.running else { return false }
        return packet.isRecent(at: .now)
    }

    private var phase: WatchWorkoutPhase {
        switch workout.phase {
        case .idle: .idle
        case .starting: .starting
        case .running: .running
        case .ending: .ending
        }
    }

    private var rideLinked: Bool { link.linkedRide != nil }

    func startRide() {
        let phoneRecording = receiver.packet.map { $0.rideStart != nil && $0.isRecent(at: .now) } ?? false
        if !phoneRecording { receiver.send(.startRide) } else { receiver.clearCommandStatus() }
        phoneRide = nil
        phoneRideEnd = nil
        // The rider's own workout: no trip holds it.
        desk.riderStart(now: .now)
        save()
        arm()
        Task { await workout.start() }
    }

    func endRide() {
        let phoneRide = receiver.packet?.rideStart
        if let phoneRide {
            self.phoneRide = phoneRide
            phoneRideEnd = .now
        }
        link.workoutEnded(phoneRide: phoneRide)
        if phoneRide != nil { receiver.send(.endRide, ride: phoneRide) } else { receiver.cancelPendingStart() }
        workout.end()
    }

    /// Called when iPhone launches the watch app for a ride or trip through HealthKit. A running workout is reused, one
    /// still ending is waited for.
    func startFromPhone(_ configuration: HKWorkoutConfiguration) {
        receiver.clearCommandStatus()
        let command = desk.phoneStart(now: .now, phase: phase, activity: configuration.activityType.rawValue)
        if command == .start {
            phoneRide = nil
            phoneRideEnd = nil
            Task { await workout.start(configuration) }
        }
        sendAcks()
        save()
        arm()
    }

    private func receive(nav data: Data) {
        let (tap, command) = desk.receive(data, now: .now, phase: phase, rideLinked: rideLinked)
        showNav()
        if let tap { receiver.play(tap) }
        perform(command)
    }

    private func showNav() { receiver.show(desk.showing(at: .now)) }

    private func observe(_ packet: WatchPacket) {
        workout.savesToHealth = packet.dashboard.savesToHealth
        // A workout still starting counts: the ride joins it rather than starting a second.
        let action = link.observe(packet, at: .now, workoutRunning: phase != .idle, foreground: receiver.foreground)
        // The ride this workout joined, from the link alone, never from an old context's packet.
        if let ride = link.linkedRide {
            phoneRide = ride
            phoneRideEnd = nil
        } else if phoneRide != nil, phoneRideEnd == nil {
            phoneRideEnd = packet.sentAt
        }
        switch action {
        case .none: break
        case .startWorkout:
            // Joined on the Watch for the phone ride: the ride's link decides its end. Never over a trip's workout.
            guard desk.rideJoin(now: .now, phase: phase) else { break }
            save()
            let ride = packet.rideStart
            Task {
                await workout.start()
                // The phone ride may have ended while Health authorized and collection began.
                if let ride, !WatchRideLink.stillWanted(ride: ride, latest: receiver.packet, at: .now) {
                    link.workoutEnded(phoneRide: nil)
                    workout.end()
                }
            }
        // A ride on the way ended: a trip still holding the workout keeps it.
        case .endWorkout: perform(desk.rideEnded())
        }
        reconcile()
    }

    /// Heart rate goes once, after a saved workout, and only for the iPhone ride it joined, trimmed to that ride.
    /// Hiding heart rate on the Watch, or a Watch that hasn't heard the setting, keeps it off the iPhone.
    private func sendHeartRate(_ trace: HeartRateTrace) {
        let ride = phoneRide.map { $0...max($0, phoneRideEnd ?? .now) }
        guard let payload = WatchHeartRate.forRide(trace, ride: ride, settings: receiver.packet?.dashboard) else { return }
        receiver.send(heartRate: payload)
    }

    private func workoutEnded(_ ending: RideWorkout.Ending) {
        if ending == .system { link.workoutEnded(phoneRide: receiver.packet?.rideStart) }
        phoneRide = nil
        phoneRideEnd = nil
        perform(desk.ended(now: .now))
    }

    /// The launch check for a workout to recover finished: a recovered one is reconciled with its saved owner, and
    /// with none running the saved owner is let go.
    private func recovered(_ running: Bool) {
        perform(running ? desk.recovered(now: .now, rideLinked: rideLinked) : desk.nothingRecovered(now: .now))
    }

    /// Ends a start nobody claimed, or a trip workout the phone went quiet on.
    private func reconcile() {
        perform(desk.check(now: .now, phase: phase, rideLinked: rideLinked))
    }

    private func perform(_ command: WatchTripDesk.Command) {
        switch command {
        case .none: break
        case .start:
            let configuration = Self.configuration(desk.owner?.activity)
            Task { await workout.start(configuration) }
        case .end(let discard):
            workout.end(discard: discard)
        }
        sendAcks()
        save()
        arm()
    }

    /// The phone hears whether its trip workout runs or couldn't start.
    private func sendAcks() {
        for ack in desk.takeAcks() { receiver.send(workoutAck: ack) }
    }

    /// The phone's activity for a start saved across a kill; a ride's without one. Outdoor either way.
    private static func configuration(_ activity: UInt?) -> HKWorkoutConfiguration {
        guard let activity, let type = HKWorkoutActivityType(rawValue: activity) else { return .coastRide }
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = type
        configuration.locationType = .outdoor
        return configuration
    }

    private static func load(_ key: String) -> WatchWorkoutOwner? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(WatchWorkoutOwner.self, from: $0) }
    }

    private func arm() {
        guard let due = desk.nextCheck else {
            timer?.cancel()
            timer = nil
            armedFor = nil
            return
        }
        if timer != nil, let armedFor, armedFor <= due { return }
        timer?.cancel()
        armedFor = due
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, due.timeIntervalSinceNow + 1)))
            guard !Task.isCancelled, let self else { return }
            self.timer = nil
            self.armedFor = nil
            self.reconcile()
        }
    }

    /// The owner goes to disk when it changes, and its last word from the phone at most once a minute. A waiting start
    /// goes whenever it changes.
    private func save() {
        if desk.next != savedNext {
            savedNext = desk.next
            if let next = desk.next, let data = try? JSONEncoder().encode(next) {
                UserDefaults.standard.set(data, forKey: Self.nextKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.nextKey)
            }
        }
        let owner = desk.owner
        var now = owner, then = savedOwner
        now?.heard = nil
        then?.heard = nil
        let heardMoved = abs((owner?.heard ?? .distantPast).timeIntervalSince(savedOwner?.heard ?? .distantPast)) >= 60
        guard now != then || heardMoved else { return }
        savedOwner = owner
        if let owner, let data = try? JSONEncoder().encode(owner) {
            UserDefaults.standard.set(data, forKey: Self.ownerKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.ownerKey)
        }
    }
}

/// HealthKit delivers phone-started workouts and crash recovery to the app delegate.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    @MainActor static var controller: WatchRideController?
    /// A phone start that came before the controller existed. The controller takes it when it starts.
    @MainActor static var pendingStart: HKWorkoutConfiguration?

    func applicationDidFinishLaunching() {
        Task { @MainActor in RideWorkout.shared.recover() }
    }

    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        Task { @MainActor in
            if let controller = Self.controller { controller.startFromPhone(workoutConfiguration) }
            else { Self.pendingStart = workoutConfiguration }
        }
    }

    func handleActiveWorkoutRecovery() {
        Task { @MainActor in RideWorkout.shared.recover() }
    }
}
