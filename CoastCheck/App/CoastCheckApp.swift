import SwiftUI

@main
struct CoastCheckApp: App {
    var body: some Scene {
        WindowGroup { CheckView().preferredColorScheme(.dark).tint(.orange) }
    }
}

struct CheckView: View {
    @State private var radio = ControllerCheck()
    @State private var underside = false
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selection: ControllerCheck.Candidate?
    @Environment(\.scenePhase) private var scene
    private let accent = Color(red: 1, green: 0.42, blue: 0.12)

    /// The picture for a reported model name. Before a check, and for the Dual, which looks like the Dual+.
    static func artwork(_ model: String?) -> String {
        switch model {
        case "Mini S": "mini-s"
        case "Mini X": "mini-x"
        case "Plus": "plus"
        case "Stealth": "stealth"
        case "Dual", "Dual+": "dual-plus"
        default: "mini-x"
        }
    }

    private var row: AnyLayout {
        textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                row {
                    Image(systemName: "circle.dotted.circle.fill").foregroundStyle(accent)
                    Text("COAST CHECK").font(.headline.bold().italic()).tracking(1.3)
                    Spacer()
                    Text(radio.phase == .offline ? "Offline" : radio.phase == .scanning ? "Scanning" : "Checking")
                        .font(.caption.bold()).padding(.vertical, 8).padding(.horizontal, 12)
                        .background(.white.opacity(0.09), in: Capsule())
                }
                row {
                    Text("\(radio.sample?.model ?? "Board") modes").font(.largeTitle.bold()).minimumScaleFactor(0.8)
                    Spacer()
                    Button { underside.toggle() } label: {
                        Image("Board-\(Self.artwork(radio.sample?.model))-\(underside ? "under" : "top")").resizable().scaledToFit()
                            .frame(width: 120).contentShape(Rectangle())
                    }.accessibilityLabel(underside ? "Show top" : "Show underside")
                }
                if let sample = radio.sample {
                    result(sample)
                    VStack(spacing: 14) {
                        ForEach(sample.modeNames.indices, id: \.self) { index in
                            let name = sample.modeNames[index]
                            row {
                                Text("\(index + 1)").foregroundStyle(accent)
                                Text(name).bold()
                                Spacer()
                                if name == sample.selectedName {
                                    Label("Selected", systemImage: "checkmark.circle.fill").foregroundStyle(accent)
                                }
                            }
                            if index + 1 < sample.modeNames.count { Divider() }
                        }
                    }.padding(18).background(Color(white: 0.105), in: RoundedRectangle(cornerRadius: 20))
                    Text("Snapshot from your last check. The names follow Boosted’s factory order. Only the count and selected slot come from the controller.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("Automatic detection", systemImage: "waveform.path.ecg").font(.title3.bold())
                        Text("Choose your parked board. Coast Check reads the controller model, available modes and selected slot, then disconnects.")
                            .foregroundStyle(.secondary)
                        Divider()
                        Label("No mode changes or subscriptions", systemImage: "lock.shield")
                            .font(.subheadline).foregroundStyle(accent)
                        Text("Use Coast to switch between detected modes. Modified firmware can behave differently.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(20).background(Color(white: 0.105), in: RoundedRectangle(cornerRadius: 22))
                }
                if let notice = radio.notice { Text(notice).foregroundStyle(accent) }
                if radio.phase == .offline {
                    if radio.permissionDenied, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") { openURL(settings) }
                    }
                    Text("Scanning uses Bluetooth. Coast Check connects only after you choose a board and confirm.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button { radio.scan() } label: {
                        Label(radio.sample == nil ? "Scan for boards" : "Scan again", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 54)
                            .background(accent, in: RoundedRectangle(cornerRadius: 16)).foregroundStyle(.black)
                    }
                } else {
                    if radio.phase == .scanning {
                        Text("With the board parked and on, quickly press its power button five times. Look for a flashing blue light, then choose your board below.")
                        ForEach(radio.candidates) { item in
                            Button { selection = item } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(item.name) · \(item.id.uuidString.suffix(4))")
                                    Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                }.frame(minHeight: 44)
                            }
                        }
                    } else {
                        ProgressView(radio.phase == .connecting ? "Connecting to your board…" : "Reading controller details…")
                        Text("If iOS asks to pair, confirm only for your own board.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button("Cancel check", role: .cancel) { radio.stop() }.controlSize(.large).buttonStyle(.bordered)
                }
            }.padding(22)
        }
        .background(Color(white: 0.045).ignoresSafeArea())
        .alert("Read this controller once?", isPresented: Binding(
            get: { selection != nil }, set: { if !$0 { selection = nil } }
        ), presenting: selection) { item in
            Button("Connect and read") { radio.check(item.id) }
            Button("Cancel", role: .cancel) { radio.stop() }
        } message: { item in
            Text("\(item.name) · \(item.id.uuidString.suffix(4))\nOnly while parked. Reads model, mode count and selected mode. iOS may request pairing. Cancel unexpected prompts. Modified firmware can behave unpredictably.")
        }
        .onChange(of: scene) { _, phase in
            switch phase {
            case .active: radio.sceneChanged(.active)
            case .inactive: radio.sceneChanged(.inactive)
            case .background:
                selection = nil
                radio.sceneChanged(.background)
            @unknown default: radio.sceneChanged(.background)
            }
        }
        .onChange(of: radio.phase) { _, phase in if phase != .scanning { selection = nil } }
    }

    private func result(_ sample: Sample) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Controller report").font(.headline)
            LabeledContent("Reported model", value: sample.model ?? "Unknown")
            LabeledContent("Mode count", value: sample.count.map(String.init) ?? "Unknown")
            LabeledContent("Selected mode", value: sample.selectedName ?? "Unknown")
            if sample.needsReview(previous: radio.previousCount) {
                Label("Fewer modes than expected. Stop testing and contact the installer.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(accent)
            } else {
                Text("These values cannot verify firmware changes, braking or battery health.").foregroundStyle(.secondary)
            }
        }.padding(18).background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 20))
    }
}
