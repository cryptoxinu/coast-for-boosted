import HealthKit
import OSLog
import WatchConnectivity

extension HKWorkoutConfiguration {
    /// Skateboarding is listed under skating sports. Coast rides are outdoors.
    static var coastRide: HKWorkoutConfiguration {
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
        store.startWatchApp(with: .coastRide) { started, error in
            guard !started else { return }
            Logger(subsystem: "Coast", category: "Watch")
                .notice("Watch workout launch failed, code \((error as NSError?)?.code ?? 0).")
        }
    }
}

/// A guided trip's Watch workout, through the same HealthKit launch as rides. The Watch asks for
/// Health permission in its own flow, as for rides; the phone only reads whether saving workouts was denied.
@MainActor
final class WatchTripWorkout: TripWorkoutStarting {
    private let store = HKHealthStore()

    var paired: Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired
    }

    var installed: Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
    }

    /// For the settings footer. Health is read only with trip workouts on, so Off asks nothing of HealthKit.
    static func status(tracks: Bool) -> TripWorkoutWatch {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-trip-watch"), arguments.indices.contains(index + 1) {
            switch arguments[index + 1] {
            case "ready": return .ready
            case "none": return .none
            case "missing": return .notInstalled
            case "denied": return .denied
            case let value: preconditionFailure("-trip-watch takes ready, none, missing or denied, not \(value)")
            }
        }
        #endif
        guard WCSession.isSupported() else { return .none }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired else { return .none }
        guard session.isWatchAppInstalled else { return .notInstalled }
        guard tracks, HKHealthStore.isHealthDataAvailable() else { return .ready }
        return HKHealthStore().authorizationStatus(for: HKObjectType.workoutType()) == .sharingDenied ? .denied : .ready
    }

    var ready: Bool {
        guard HKHealthStore.isHealthDataAvailable(), WCSession.isSupported() else { return false }
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
            && store.authorizationStatus(for: HKObjectType.workoutType()) != .sharingDenied
    }

    func start(skating: Bool) async -> Bool {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = skating ? .skatingSports : .walking
        configuration.locationType = .outdoor
        return await withCheckedContinuation { continuation in
            store.startWatchApp(with: configuration) { started, error in
                if !started {
                    Logger(subsystem: "Coast", category: "Watch")
                        .notice("Trip workout launch failed, code \((error as NSError?)?.code ?? 0).")
                }
                continuation.resume(returning: started)
            }
        }
    }
}
#endif
