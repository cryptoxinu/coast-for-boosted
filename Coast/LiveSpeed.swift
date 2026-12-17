import CoreLocation
import SwiftUI

/// Compare two independent measurements. The selected page never changes the ride or controller.
struct LiveSpeed: View {
    @Bindable var session: BoardSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var gpsPage = false
    @ScaledMetric(relativeTo: .largeTitle) private var height: CGFloat = 210

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Picker("Speed source", selection: $gpsPage) {
                        Text("Board").tag(false)
                        Text("iPhone GPS").tag(true)
                    }
                    .pickerStyle(.segmented)
                    TabView(selection: $gpsPage) {
                        ForEach([false, true], id: \.self) { gps in
                            TimelineView(.periodic(from: .now, by: 1)) { tick in
                                dial(gps: gps, at: max(tick.date, Date.now))
                            }.tag(gps)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(height: typeSize.isAccessibilitySize ? max(height, 450) : height)
                    .background {
                        RoundedRectangle(cornerRadius: 30, style: .continuous)
                            .fill(LinearGradient(colors: [(gpsPage ? Color.mint : .ember).opacity(0.19), .white.opacity(0.035)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                    if session.demo {
                        Label("Demo · GPS off", systemImage: "play.circle")
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.subheadline.bold())
                    }
                    if let active = session.active {
                        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                        layout {
                            Metric(title: "This ride", amount: session.prefs.number(active.miles, digits: 2), unit: session.prefs.unit)
                            Metric(title: "Battery", amount: session.board.byte(.battery).map(String.init) ?? "—", unit: "%")
                        }
                    }
                    instructions
                }.padding(20)
            }
            .background(Color.road)
            .navigationTitle("Live speed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func dial(gps: Bool, at now: Date) -> some View {
        let p = session.prefs
        let sample = session.gps.liveSpeed(at: now)
        let speed = gps ? (session.demo ? 12.1 : sample?.mph) : session.correctedSpeed(at: now)
        let title = gps ? "iPhone GPS" : "Board speed"
        let detail = gps ? (session.demo ? "Demo" : sample.map(p.uncertainty) ?? session.gpsHint)
                         : (speed == nil ? "Waiting for board" : session.ridingSetup.watchLabel)
        let accent: Color = gps ? .mint : .ember
        return VStack(spacing: 9) {
            Label(title, systemImage: gps ? "location.fill" : "speedometer")
                .font(.headline).foregroundStyle(accent)
            let placement = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
            placement {
                Text(p.number(speed))
                    .font(.system(size: 82, weight: .heavy, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.45).monospacedDigit()
                    .accessibilityIdentifier(gps ? "gpsReadout" : "boardReadout")
                    .accessibilityLabel(gps ? "iPhone GPS speed" : "Board speed")
                    .accessibilityValue(speed == nil ? "Unavailable" : p.number(speed) + " " + p.speedUnit)
                    .accessibilityAddTraits(.updatesFrequently)
                Text(p.speedUnit).font(.headline).foregroundStyle(.secondary).fixedSize().accessibilityHidden(true)
            }
            Text(detail).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .privacySensitive()
    }

    @ViewBuilder private var instructions: some View {
        let editable = session.active == nil && !session.demo
        let gpsOff = !session.demo && !session.gps.tracking
        if !gpsPage || editable || gpsOff || session.gps.needsSettings {
            VStack(alignment: .leading, spacing: 12) {
                if !gpsPage {
                    Label(session.ridingSetup.title, systemImage: "gearshape.2").font(.headline).foregroundStyle(.primary)
                } else if editable {
                    Toggle("GPS speed", isOn: $session.prefs.useGPS)
                        .disabled(session.awaitingMileage)
                    Text("Uses location only during a ride.")
                } else if gpsOff {
                    Text("GPS is off for this ride.")
                } else {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }.foregroundStyle(.mint).frame(minHeight: 44)
                }
            }
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel()
        }
    }
}

extension RideGPS {
    /// Location is denied or approximate, so only Settings can fix it. Compared with the reasons
    /// RideGPS itself reports, so a copy change there can't silently hide the button.
    var needsSettings: Bool {
        [Self.blockedReason(.denied, .fullAccuracy), Self.blockedReason(.authorizedWhenInUse, .reducedAccuracy)]
            .contains(status)
    }
}
