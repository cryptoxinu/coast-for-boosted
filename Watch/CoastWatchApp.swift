import SwiftUI
import WatchKit

@main
struct CoastWatchApp: App {
    @WKApplicationDelegateAdaptor private var delegate: WatchAppDelegate
    @State private var bridge: WatchReceiver
    @State private var ride: WatchRideController
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed

    init() {
        let bridge = WatchReceiver()
        let ride = WatchRideController(receiver: bridge)
        WatchAppDelegate.controller = ride
        bridge.start()
        #if DEBUG && targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-watch-sample"), arguments.indices.contains(index + 1) {
            bridge.startSample(arguments[index + 1])
            if arguments.contains("-watch-riding") { RideWorkout.shared.simulateRide() }
        }
        #endif
        _bridge = State(initialValue: bridge)
        _ride = State(initialValue: ride)
    }

    private var visible: Bool { phase == .active && !dimmed }

    var body: some Scene {
        WindowGroup {
            Instruments(packet: bridge.packet ?? .placeholder, bridge: bridge, ride: ride)
                .modifier(SampleDimming())
                .onAppear {
                    bridge.start()
                    ride.workout.recover()
                }
                .onChange(of: phase, initial: true) { _, phase in
                    bridge.foreground = phase == .active
                    if phase == .active { bridge.refreshNav() }
                }
                .onChange(of: visible, initial: true) { _, active in
                    if active { bridge.requestUpdate() } else { bridge.pauseRequests() }
                }
                // Normal pushes cancel this task. If they pause, ask once for the latest
                // reading. A missing or duplicate reply cannot start a retry loop.
                .task(id: bridge.packet?.refreshKey(visible: visible)) {
                    guard visible, let packet = bridge.packet, packet.isFresh(at: .now) else { return }
                    let delay: Duration = ProcessInfo.processInfo.isLowPowerModeEnabled ? .seconds(3) : .seconds(2)
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, visible, bridge.packet?.sentAt == packet.sentAt else { return }
                    bridge.requestUpdate()
                }
        }
        .backgroundTask(.watchConnectivity) { [bridge] in
            await bridge.receiveBackgroundUpdate()
        }
    }
}

extension WatchPacket {
    /// Shown before the first packet so the Ride page is still reachable.
    static let placeholder = WatchPacket(sentAt: .distantPast, connected: false, recording: false,
                                         dashboard: WatchDashboard(), setup: "", readings: [:])
}

/// Screenshot fixture for Always On: `-watch-dimmed`. Simulator debug builds only.
private struct SampleDimming: ViewModifier {
    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-watch-dimmed") {
            content.environment(\.isLuminanceReduced, true)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
