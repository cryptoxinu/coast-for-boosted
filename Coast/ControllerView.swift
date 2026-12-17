import SwiftUI

struct ControllerView: View {
    @Bindable var session: BoardSession

    var body: some View {
        List {
            Section {
                if let remote = session.remote, !session.demo {
                    Label("Remote signal seen", systemImage: "antenna.radiowaves.left.and.right").foregroundStyle(.mint)
                    LabeledContent("Last sighting", value: remote.time.formatted(date: .abbreviated, time: .standard))
                    if let dbm = remote.signal { LabeledContent("Signal at scan", value: "\(dbm) dBm") }
                    LabeledContent("Service IDs", value: remote.services.sorted().map { String($0.prefix(8)) }.joined(separator: " · "))
                } else {
                    Label("No remote signal seen", systemImage: "antenna.radiowaves.left.and.right.slash")
                }
                if !session.connected {
                    if session.state == .scanning {
                        Button("Stop") { session.cancelConnection() }
                    } else {
                        Button("Look for remote") { session.scan() }.disabled(session.active != nil)
                    }
                }
            } footer: { Text("Coast can’t read the remote’s battery.") }
            Section {
                ForEach(RemoteCheck.Light.allCases, id: \.self) { light in
                    Button {
                        session.prefs.remoteCheck = RemoteCheck(light: light, date: .now)
                    } label: {
                        HStack(spacing: 14) {
                            Circle().fill(color(light)).frame(width: 10, height: 10)
                            Text(light.rawValue).foregroundStyle(.primary)
                            Spacer()
                            Text(description(light)).font(.subheadline).foregroundStyle(.secondary)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if let check = session.prefs.remoteCheck {
                    LabeledContent("Last logged", value: check.light.rawValue)
                    Text(check.date.formatted(date: .abbreviated, time: .shortened)).font(.footnote).foregroundStyle(.secondary)
                    Button("Clear") { session.prefs.remoteCheck = nil }
                }
            } header: { Text("Remote battery light") } footer: {
                Text("Don’t ride when the light flashes red.")
            }
        }.navigationTitle("Remote").navigationBarTitleDisplayMode(.inline)
    }

    private func color(_ light: RemoteCheck.Light) -> Color {
        switch light {
        case .green: .green
        case .amber: .orange
        case .red: .red
        }
    }

    private func description(_ light: RemoteCheck.Light) -> String {
        switch light {
        case .green: "Full"
        case .amber: "30–60 min"
        case .red: "Under 30 min"
        }
    }
}
