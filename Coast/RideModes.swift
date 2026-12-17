import SwiftUI

struct RideModes: View {
    let session: BoardSession
    @State private var choice: Choice?
    @State private var unlock: UUID?
    private var board: Snapshot { session.board }

    private struct Choice {
        let link: UUID
        let original: Int
        let count: Int
        let target: Int
        let title: String
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            let lock = session.controlLock(for: .mode, at: max(clock.date, Date.now))
            ScrollView {
                VStack(spacing: 10) {
                    if board.modeValues.isEmpty {
                        if session.connected || session.unlocking { ProgressView("Waiting for the board…").padding(40) }
                        else {
                            ContentUnavailableView("Modes unavailable", systemImage: "speedometer",
                                                   description: Text("Connect your board to see its modes."))
                        }
                    } else {
                        let model = session.rangeModel
                        ForEach(Array(board.modeValues.enumerated()), id: \.element) { place, mode in
                            row(place + 1, mode: mode, lock: lock, range: session.rangeEstimate(for: mode, model: model))
                        }
                    }
                    footer(lock)
                }.padding(20)
            }
        }
        .background(Color.road.ignoresSafeArea())
        .navigationTitle("Ride mode").navigationBarTitleDisplayMode(.inline)
        .alert("Switch to \(choice?.title ?? "")?", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }
        ), presenting: choice) { item in
            Button("Switch") { session.selectMode(item.target, on: item.link, from: item.original, count: item.count, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("Step off the board first. \(item.title) changes acceleration and braking.")
        }
        .clearsWithLink($choice, session: session)
        .confirmsUnlock($unlock, session: session)
        .interactiveDismissDisabled(session.pending != nil)
        .onAppear { session.controlScreen = true }
        .onDisappear { session.controlScreen = false }
    }

    @ViewBuilder private func footer(_ lock: ControlLock?) -> some View {
        if session.pending == .mode {
            HStack(spacing: 8) { ProgressView(); Text("Switching…") }.frame(minHeight: 44)
        } else if session.unlocking {
            HStack(spacing: 8) { ProgressView(); Text("Connecting…") }.frame(minHeight: 44)
        } else if lock == .unlock {
            Button { unlock = session.linkID } label: { Text("Unlock").primaryAction() }.buttonStyle(.plain)
        } else if let notice = session.notice {
            Text(notice).foregroundStyle(Color.quiet)
        } else if let lock, lock != .offline {
            Label(lock.text, systemImage: "lock").foregroundStyle(Color.quiet).frame(minHeight: 44)
        }
    }

    private func row(_ place: Int, mode: Int, lock: ControlLock?, range: RangeEstimate?) -> some View {
        let selected = board.selection == mode
        let name = Snapshot.modes[mode]
        return Button {
            guard let original = board.selection else { return }
            choice = Choice(link: session.linkID, original: original, count: board.modeNames.count, target: mode, title: name)
        } label: {
            HStack(spacing: 14) {
                Text(String(place)).font(.headline.monospacedDigit()).foregroundStyle(selected ? Color.black : .white)
                    .frame(width: 34, height: 34).background(selected ? Color.ember : .white.opacity(0.08), in: Circle())
                Text(name).font(.headline)
                Spacer()
                if let range {
                    Text("\(session.prefs.number(range.miles)) \(session.prefs.unit)").foregroundStyle(Color.quiet)
                }
                if selected { Image(systemName: "checkmark").font(.headline).foregroundStyle(Color.ember) }
            }
            .padding(.horizontal, 16).frame(minHeight: 60)
            .background(selected ? Color.ember.opacity(0.12) : Color.surface, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(selected ? Color.ember : .clear))
        }
        .buttonStyle(ModeRowStyle()).disabled(lock != nil || selected || session.pending != nil)
        .accessibilityLabel("\(name), mode \(place)")
        .accessibilityValue(range.map { "\(session.prefs.number($0.miles)) \(session.prefs.unit) range" } ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// Selected rows stay legible when disabled. The footer says why the rest are locked.
private struct ModeRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(.white).opacity(configuration.isPressed ? 0.72 : 1)
    }
}
