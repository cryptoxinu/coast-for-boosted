import HealthKit
import Observation
import WatchKit

/// Joins the watch workout to the iPhone ride. Ending on either device ends both, except when
/// watchOS ends the workout on its own: the iPhone ride keeps recording.
@MainActor @Observable
final class WatchRideController {
    let receiver: WatchReceiver
    let workout: RideWorkout
    @ObservationIgnored private var link = WatchRideLink()
    /// The iPhone ride this workout joined, so iPhone can file its heart rate under that ride.
    @ObservationIgnored private var phoneRide: Date?

    init(receiver: WatchReceiver, workout: RideWorkout = .shared) {
        self.receiver = receiver
        self.workout = workout
        receiver.onPacket = { [weak self] packet in self?.observe(packet) }
        workout.onEnd = { [weak self] ending in self?.workoutEnded(ending) }
        workout.onHeartRate = { [weak self] trace in self?.sendHeartRate(trace) }
        if let settings = receiver.packet?.dashboard { workout.savesToHealth = settings.savesToHealth }
    }

    /// A phone ride the watch can join with one tap.
    var phoneRideWaiting: Bool {
        guard let packet = receiver.packet, packet.rideStart != nil, !workout.running else { return false }
        return packet.isRecent(at: .now)
    }

    func startRide() {
        let phoneRecording = receiver.packet.map { $0.rideStart != nil && $0.isRecent(at: .now) } ?? false
        if !phoneRecording { receiver.send(.startRide) } else { receiver.clearCommandStatus() }
        phoneRide = nil
        Task { await workout.start() }
    }

    func endRide() {
        let phoneRide = receiver.packet?.rideStart
        if let phoneRide { self.phoneRide = phoneRide }
        link.workoutEnded(phoneRide: phoneRide)
        if phoneRide != nil { receiver.send(.endRide, ride: phoneRide) } else { receiver.cancelPendingStart() }
        workout.end()
    }

    /// Called when iPhone launches the watch app for a ride through HealthKit.
    func startFromPhone(_ configuration: HKWorkoutConfiguration) {
        receiver.clearCommandStatus()
        phoneRide = nil
        Task { await workout.start(configuration) }
    }

    private func observe(_ packet: WatchPacket) {
        workout.savesToHealth = packet.dashboard.savesToHealth
        if workout.running, let start = packet.rideStart { phoneRide = start }
        switch link.observe(packet, at: .now, workoutRunning: workout.running, foreground: receiver.foreground) {
        case .none: break
        case .startWorkout:
            let ride = packet.rideStart
            Task {
                await workout.start()
                // The phone ride may have ended while Health authorized and collection began.
                if let ride, !WatchRideLink.stillWanted(ride: ride, latest: receiver.packet, at: .now) {
                    link.workoutEnded(phoneRide: nil)
                    workout.end()
                }
            }
        case .endWorkout: workout.end()
        }
    }

    /// Sent once at the end of the ride, never during it. Hiding heart rate on the Watch also
    /// keeps it off the iPhone ride.
    private func sendHeartRate(_ trace: HeartRateTrace) {
        defer { phoneRide = nil }
        guard receiver.packet?.dashboard.showsHeartRate ?? true else { return }
        receiver.send(heartRate: WatchHeartRate(rideStart: phoneRide, trace: trace))
    }

    private func workoutEnded(_ ending: RideWorkout.Ending) {
        if ending == .system { link.workoutEnded(phoneRide: receiver.packet?.rideStart) }
    }
}

/// HealthKit delivers phone-started workouts and crash recovery to the app delegate.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    @MainActor static var controller: WatchRideController?

    func applicationDidFinishLaunching() {
        Task { @MainActor in RideWorkout.shared.recover() }
    }

    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        Task { @MainActor in
            if let controller = Self.controller { controller.startFromPhone(workoutConfiguration) }
            else { await RideWorkout.shared.start(workoutConfiguration) }
        }
    }

    func handleActiveWorkoutRecovery() {
        Task { @MainActor in RideWorkout.shared.recover() }
    }
}
