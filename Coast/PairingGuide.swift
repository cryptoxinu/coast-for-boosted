import SwiftUI

struct PairingGuide: View {
    let guide: PairingSteps
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(Array(guide.steps.enumerated()), id: \.offset) { index, step in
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
            .navigationTitle(guide.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }.preferredColorScheme(.dark)
    }
}
