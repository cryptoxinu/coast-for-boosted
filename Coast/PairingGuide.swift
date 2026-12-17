import SwiftUI

struct PairingGuide: View {
    /// The board dropped this iPhone, so iOS may still hold the old pairing.
    var again = false
    /// Pairing again didn't help, so the old pairing has to go first.
    var forgetFirst = false
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss

    private struct Step {
        let title: String
        let hint: String?
    }

    private var steps: [Step] {
        let forget = Step(title: "Forget this device", hint: "In iPhone Settings > Bluetooth, tap the info button next to your board.")
        let pair = [Step(title: "Turn on the board", hint: "Leave the remote off."),
                    Step(title: "Press its power button 5 times", hint: "Quickly. The light flashes blue."),
                    Step(title: "Tap Connect", hint: "Accept the pairing request.")]
        guard again else { return pair }
        return forgetFirst ? [forget] + pair : pair + [Step(title: "Still not pairing? Forget this device", hint: forget.hint)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 14) {
                            Text(String(index + 1)).font(.headline).foregroundStyle(Color.ember)
                                .frame(width: 34, height: 34).background(Color.ember.opacity(0.15), in: Circle())
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(step.title).font(.title3.bold())
                                if let hint = step.hint { Text(hint).foregroundStyle(Color.quiet) }
                            }.fixedSize(horizontal: false, vertical: true)
                        }.accessibilityElement(children: .combine)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            .background(Color.road.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                Button(action: start) { Text("Connect").primaryAction() }
                    .buttonStyle(.plain).padding(.horizontal, 20).padding(.vertical, 10).background(.ultraThinMaterial)
                    .accessibilityIdentifier("guideConnect")
            }
            .navigationTitle(again ? "Pair again" : "How to pair").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }.preferredColorScheme(.dark)
    }
}
