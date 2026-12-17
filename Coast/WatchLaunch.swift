import HealthKit
import OSLog
import WatchConnectivity

extension HKWorkoutConfiguration {
    /// Skateboarding is listed under skating sports. Coast rides are outdoors.
    static var skateRide: HKWorkoutConfiguration {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .skatingSports
        configuration.locationType = .outdoor
        return configuration
    }
}

#if os(iOS)
/// Opens the watch app's ride workout when a ride starts on iPhone and the rider turned on
/// "Start with iPhone rides". HealthKit delivers the configuration to the watch app's delegate.
@MainActor
enum WatchWorkoutLauncher {
    private static let store = HKHealthStore()

    static func launch() {
        guard HKHealthStore.isHealthDataAvailable(), WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        store.startWatchApp(with: .skateRide) { started, error in
            guard !started else { return }
            Logger(subsystem: "Coast", category: "Watch")
                .notice("Watch workout launch failed, code \((error as NSError?)?.code ?? 0).")
        }
    }
}
#endif
