import Charts
import SwiftUI

extension View {
    func confirmsLights(_ change: Binding<LightChange?>, session: BoardSession) -> some View {
        alert(change.wrappedValue?.title ?? "", isPresented: Binding(
            get: { change.wrappedValue != nil }, set: { if !$0 { change.wrappedValue = nil } }
        ), presenting: change.wrappedValue) { item in
            Button(item.action) { session.change(item.field, to: item.value, on: item.link, confirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Coast hasn’t changed lights on this board before. Check them before riding.")
        }
        .clearsWithLink(change, session: session)
    }

    func confirmsUnlock(_ link: Binding<UUID?>, session: BoardSession) -> some View {
        alert("Unlock controls?", isPresented: Binding(
            get: { link.wrappedValue != nil }, set: { if !$0 { link.wrappedValue = nil } }
        ), presenting: link.wrappedValue) { id in
            Button("Unlock") { session.unlockControls(on: id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Coast reconnects once to check your board.")
        }
        .clearsWithLink(link, session: session)
    }

    /// A choice made on one link, or before leaving the app, never carries over.
    func clearsWithLink<Value>(_ value: Binding<Value?>, session: BoardSession) -> some View {
        modifier(ClearsWithLink(value: value, session: session))
    }
}

private struct ClearsWithLink<Value>: ViewModifier {
    @Binding var value: Value?
    let session: BoardSession
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        content.onChange(of: session.linkID) { value = nil }
            .onChange(of: scene) { _, phase in if phase != .active { value = nil } }
    }
}

struct BeamsView: View {
    let session: BoardSession
    @State private var level: Double?
    @State private var change: LightChange?
    @State private var unlock: UUID?
    private var board: Snapshot { session.board }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            let lock = session.controlLock(for: .lights, at: max(clock.date, Date.now))
            Form {
                if !session.connected && !session.unlocking {
                    ContentUnavailableView("Beams unavailable", systemImage: "headlight.low.beam",
                                           description: Text("Connect your board to use Beams."))
                } else if session.connected && !session.discovered.contains(.lights) {
                    ContentUnavailableView("No Beams found", systemImage: "headlight.low.beam")
                } else {
                    if lock == .unlock || session.unlocking {
                        Button(session.unlocking ? "Connecting…" : "Unlock") { unlock = session.linkID }.disabled(session.unlocking)
                    }
                    controls(lock, at: max(clock.date, Date.now))
                }
            }
        }
        .clearsWithLink($level, session: session)
        .confirmsLights($change, session: session)
        .confirmsUnlock($unlock, session: session)
        .onAppear { session.controlScreen = true; session.lightingScreen = true }
        .onDisappear { session.controlScreen = false; session.lightingScreen = false }
        .interactiveDismissDisabled(session.pending != nil)
        .navigationTitle("Beams").navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func controls(_ lock: ControlLock?, at now: Date) -> some View {
        Section {
            toggle(.lights, at: now)
            if session.discovered.contains(.brightness) { brightness(at: now) }
            toggle(.startup, at: now)
            toggle(.pattern, at: now)
        } footer: {
            if session.pending != nil { Text("Updating…") }
            else if let notice = session.notice { Text(notice) }
            else if let lock, lock != .unlock { Text(lock.text) }
            else { Text("Check your lights before riding.") }
        }
        .disabled(lock != nil || session.pending != nil)
    }

    private func send(_ field: Field, _ value: Int) { change = session.lightTap(field, to: value) }

    /// A setting this board offers but Coast can't change, said on its own row.
    private func fixed(_ field: Field, at now: Date) -> Bool { session.controlLock(for: field, at: now) == .unavailable }

    @ViewBuilder private func brightness(at now: Date) -> some View {
        let reading = board.byte(.brightness)
        // Above 100 isn't a percentage. Show the raw value instead of pretending it's full brightness.
        let known = reading.map { $0 <= 100 } ?? false
        let shown = level.map { "\(Int($0))%" } ?? board.display(.brightness)
        let value = level ?? Double(min(100, max(10, reading ?? 10)))
        LabeledContent("Brightness", value: shown)
            .accessibilityValue(reading == nil ? "Unknown" : shown)
        if known {
            // The switch turns the lights off. The slider can't leave the headlight dark.
            Slider(value: Binding(get: { value }, set: { level = $0 }), in: 10...100, step: 5) { editing in
                if !editing, let level { send(.brightness, Int(level)); self.level = nil }
            }
            .accessibilityLabel("Brightness").accessibilityValue("\(Int(value))%")
            // VoiceOver's adjust gesture may never end an edit, so each swipe sends one step.
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 10 : (direction == .decrement ? -10 : 0)
                guard step != 0 else { return }
                level = nil
                send(.brightness, min(100, max(10, Int(value) + step)))
            }
            .disabled(fixed(.brightness, at: now))
        }
        HStack {
            ForEach([25, 50, 75, 100], id: \.self) { percent in
                Button("\(percent)%") { level = nil; send(.brightness, percent) }
                    .buttonStyle(.bordered).frame(maxWidth: .infinity)
                    .accessibilityLabel("Set brightness to \(percent) percent")
            }
        }
        .disabled(reading == nil || fixed(.brightness, at: now))
        note(.brightness, at: now)
    }

    @ViewBuilder private func toggle(_ field: Field, at now: Date) -> some View {
        if session.discovered.contains(field) {
            if board.byte(field) == nil {
                // Unknown is not off. Coast reads it when this sheet opens.
                LabeledContent(field.label, value: "—")
                    .accessibilityValue("Unknown")
            } else if let byte = board.byte(field), !field.toggleShows(byte) {
                // A value the toggle can't show, such as blink pattern 2, appears as the board reports it.
                LabeledContent(field.label, value: board.display(field))
                    .accessibilityValue(board.display(field))
            } else {
                let toggle = Toggle(isOn: Binding(get: { board.byte(field) == 1 }, set: { send(field, $0 ? 1 : 0) })) {
                    HStack {
                        Text(field.label)
                        if board.byte(field) == 2 { Text("Automatic").foregroundStyle(.secondary) }
                    }
                }
                .accessibilityLabel(field.label)
                .disabled(fixed(field, at: now))
                // A light set to automatic reads as off; say what it really is.
                if board.byte(field) == 2 { toggle.accessibilityValue("Automatic") } else { toggle }
            }
            note(field, at: now)
        }
    }

    @ViewBuilder private func note(_ field: Field, at now: Date) -> some View {
        if fixed(field, at: now) {
            Text("Can’t be changed on this board").font(.caption).foregroundStyle(.secondary)
        } else if session.access[field]?.readable == false {
            Text("Can’t be read on this board").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct BatteryView: View {
    @Bindable var session: BoardSession
    private var p: Preferences { session.prefs }

    /// The board doesn't report range. Rated is the original Boosted app's formula; Coast's figure learns from rides.
    static func footer(reserve: Int) -> String {
        "Learns from your rides. Rated is Boosted’s original figure for stock wheels. Both stop at your \(reserve)% reserve."
    }

    static let learnedTitle = "Learned from"

    /// "4 rides, 11 trips · Precise", or "Not yet" before any ride or trip counts.
    static func calibration(_ estimate: RangeEstimate) -> String {
        let counts = [(estimate.rides, "ride"), (estimate.trips, "trip")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return counts.isEmpty ? "Not yet" : counts.joined(separator: ", ") + " · " + estimate.confidence.rawValue
    }

    /// The full-charge range Coast starts from: "≈12.5 mi in Expert (automatic)", or the owner's own "11 mi in Pro".
    static func startingRange(_ miles: String, unit: String, mode: String, automatic: Bool) -> String {
        automatic ? "≈\(miles) \(unit) in \(mode) (automatic)" : "\(miles) \(unit) in \(mode)"
    }

    /// The same word as "below reserve" on the Plan.
    static func reserveTitle(_ reserve: Int) -> String { "Reserve, \(reserve)%" }

    /// A full-charge range the owner sets by hand, kept with the mode it describes. Automatic shows what the model uses.
    @ViewBuilder private var startingRange: some View {
        if let chosen = p.chosenRange {
            Stepper(value: Binding(get: { chosen.miles }, set: { session.prefs.choose(ChosenRange(miles: $0, mode: chosen.mode)) }),
                    in: Preferences.chosenMiles, step: 0.5) {
                LabeledContent("Starting range", value: Self.startingRange(p.number(chosen.miles), unit: p.unit,
                                                                           mode: Snapshot.modes[chosen.mode], automatic: false))
            }
            Button("Reset to automatic") { session.prefs.choose(nil) }
        } else {
            // Mild weather and inside the stepper's own range, so a first tap never bakes in the season or saves a
            // value the garage check rejects.
            let automatic = session.automaticRange
            Stepper(value: Binding(get: { (automatic.miles * 2).rounded() / 2 },
                                   set: { session.prefs.choose(ChosenRange(miles: $0, mode: automatic.mode)) }),
                    in: Preferences.chosenMiles, step: 0.5) {
                LabeledContent("Starting range", value: Self.startingRange(p.number(automatic.miles), unit: p.unit,
                                                                           mode: Snapshot.modes[automatic.mode], automatic: true))
            }
        }
    }

    /// The range Coast's own fit has kept, not a pack health reading: Coast can't read the cells.
    static let keptTitle = "Range kept"

    /// "97% of first month". Nil until the model has a month of history to compare with.
    static func health(_ model: RangeModel) -> String? {
        model.health.map { "\(Int(($0 * 100).rounded()))% of first month" }
    }
    var body: some View {
        let estimate = session.shownRange?.estimate
        let trend = session.rangeTrend
        Form {
            Section {
                LabeledContent("Battery", value: session.board.display(.battery))
                LabeledContent("Charging", value: session.board.display(.charging))
                if let estimate {
                    LabeledContent("Coast estimate", value: "\(p.number(estimate.miles)) \(p.unit)")
                    if let rated = estimate.ratedLeft {
                        LabeledContent("Rated", value: "\(p.number(rated)) \(p.unit)")
                    }
                    LabeledContent("Full charge", value: "\(p.number(estimate.full)) \(p.unit)")
                    LabeledContent(Self.learnedTitle, value: Self.calibration(estimate))
                    if let learned = estimate.learned {
                        LabeledContent("Last learned", value: learned.formatted(.relative(presentation: .named)))
                    }
                    if let health = Self.health(session.rangeModel) { LabeledContent(Self.keptTitle, value: health) }
                }
            } footer: {
                if let estimate {
                    Text(Self.footer(reserve: p.reserve))
                }
            }
            Section {
                startingRange
            } footer: { Text("Used until Coast learns from your rides.") }
            if let first = session.chargeHistory.points.first, let last = session.chargeHistory.points.last {
                Section {
                    LabeledContent("Observed charge", value: "\(first.percent)% → \(last.percent)%")
                    if first.date != last.date {
                        Chart(session.chargeHistory.points) { point in
                            LineMark(x: .value("Time", point.date), y: .value("Charge", point.percent))
                                .interpolationMethod(.stepEnd).foregroundStyle(Color.ember)
                        }.frame(height: 105).chartYScale(domain: 0...100)
                    }
                } header: { Text("This connection") }
            }
            if let latest = trend.last {
                Section {
                    LabeledContent("Latest ride", value: "\(p.number(latest.milesPerTenPercent, digits: 2)) \(p.unit) per 10%")
                    Chart(trend) { ride in
                        BarMark(x: .value("Ride", ride.id.uuidString), y: .value("Distance", ride.milesPerTenPercent * p.conversion),
                                width: .ratio(0.6))
                            .foregroundStyle(Color.ember.gradient)
                            .cornerRadius(4)
                            .accessibilityLabel(ride.start.formatted(date: .abbreviated, time: .shortened))
                            .accessibilityValue("\(p.number(ride.milesPerTenPercent, digits: 2)) \(p.unit) per 10 percent")
                    }
                    .chartXAxis(.hidden)
                    .frame(height: 108)
                    if let first = trend.first, trend.count > 1 {
                        HStack {
                            Text(first.start, format: .dateTime.month().day().hour().minute())
                            Spacer()
                            Text(latest.start, format: .dateTime.month().day().hour().minute())
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("\(p.metric ? "Kilometers" : "Miles") per 10%") }
            }
            Section {
                Stepper(Self.reserveTitle(p.reserve), value: $session.prefs.reserve, in: 0...50, step: 5)
            }
        }.navigationTitle("Battery & range").navigationBarTitleDisplayMode(.inline)
    }
}

struct LowBatteryAlertToggle: View {
    @Bindable var session: BoardSession
    @State private var requesting = false
    @State private var denied = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Toggle("Low-battery alert", isOn: Binding(get: { session.prefs.reserveAlerts == true }, set: { enabled in
            denied = false
            if !enabled { session.prefs.reserveAlerts = false; return }
            requesting = true
            Task {
                defer { requesting = false }
                let granted = (try? await RideReserveAlert.allow()) ?? false
                guard !session.demo else { return }
                session.prefs.reserveAlerts = granted
                denied = !granted
            }
        })).disabled(session.demo || requesting || session.active != nil)
        if denied {
            Button("Notifications are off. Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        }
    }
}

/// Advanced: what the pack reports, and readings the rider took elsewhere.
struct BatteryLog: View {
    static let footer = "Coast can’t read cell voltages. Enter them from another tool."
    @Bindable var session: BoardSession
    @State private var balance = ""
    private var reading: Int? { Int(balance).flatMap { (0...5000).contains($0) ? $0 : nil } }

    var body: some View {
        Form {
            Section {
                LabeledContent("Pack model", value: session.board.display(.packModel))
                if let serial = session.board.packSerial {
                    LabeledContent("Pack serial", value: String(format: "%08X", serial))
                }
                LabeledContent("Pack firmware", value: session.board.display(.packFirmware))
                if let count = session.board.capacityCount { LabeledContent("Capacity (raw)", value: String(count)) }
            }
            Section {
                HStack {
                    TextField("Cell spread (mV)", text: $balance).keyboardType(.numberPad)
                    Button("Log") {
                        guard let reading else { return }
                        session.prefs.balanceNotes.insert(BalanceNote(date: .now, millivolts: reading, source: session.source), at: 0)
                        balance = ""
                    }.disabled(reading == nil || !session.connected)
                }
                ForEach(session.prefs.balanceNotes.filter { $0.source == session.source }) { item in
                    LabeledContent(item.date.formatted(date: .abbreviated, time: .shortened), value: "\(item.millivolts) mV")
                        .swipeActions { Button("Delete", role: .destructive) { session.prefs.balanceNotes.removeAll { $0.id == item.id } } }
                }
            } footer: { Text(Self.footer) }
        }.navigationTitle("Battery log").navigationBarTitleDisplayMode(.inline)
    }
}

extension Field {
    /// The states a Beams toggle can show: off and on, plus automatic (2) for lights and startup.
    func toggleShows(_ byte: Int) -> Bool { (0...(self == .pattern ? 1 : 2)).contains(byte) }
}
