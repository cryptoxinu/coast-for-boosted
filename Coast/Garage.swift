import SwiftUI
import os

struct Garage: View {
    /// Every time Coast uses location, in the Info.plist purpose string's terms.
    static let locationNote = "Location runs during rides, while you follow a trip and when you plan one. Routes stay on this iPhone. While you follow a trip, your Apple Watch gets your position and the route ahead, live, and doesn’t store them."

    @discardableResult
    static func deleteLocationHistory(routes: RouteStore = .shared, comparisons: TransitComparisons = .shared) async -> Bool {
        routes.deleteAllRoutes()
        RideAnalysisCache.removeAll()
        // Plan's Apple Maps comparisons hold start and end cells.
        do {
            try comparisons.removeAll()
            return true
        } catch {
            Logger(subsystem: "Coast", category: "Garage").error("Apple Maps comparisons not deleted, code \((error as NSError).code).")
            return false
        }
    }

    static let notDeleted = "Some trip history couldn’t be deleted. Try again."

    @Bindable var session: BoardSession
    @State private var forget = false
    @State private var deleteRoutes = false
    @State private var deleteFailed = false

    var body: some View {
        List {
            Section {
                BoardModelPicker(prefs: $session.prefs).disabled(session.active != nil || session.awaitingMileage)
            } header: { Text("Board") } footer: {
                Text("Pick a model only if your board reports the wrong one. It changes stock wheels and range, never the board.")
            }
            Section {
                NavigationLink { WheelSettings(session: session) } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Wheels")
                            Text(session.prefs.setupTitle).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { HubDetail(setup: session.prefs.setup).frame(width: 30, height: 30) }
                }
                NavigationLink { BatteryView(session: session) } label: { Label("Battery & range", systemImage: "battery.75percent") }
                NavigationLink { MileageView(session: session) } label: {
                    Label("Odometer & trip", systemImage: "gauge.with.dots.needle.67percent")
                }
                NavigationLink {
                    DashboardSettings(options: $session.prefs.appearance, setup: session.prefs.setup)
                } label: { Label("Name & dashboard", systemImage: "pencil") }
            }
            Section("Devices") {
                NavigationLink {
                    WatchSettings(dashboard: $session.prefs.watchLayout, setup: session.ridingSetup.watchLabel, preferences: session.prefs)
                } label: { Label("Apple Watch", systemImage: "applewatch") }.disabled(session.demo)
            }
            Section {
                Picker("Units", selection: $session.prefs.metric) {
                    Text("Miles").tag(false)
                    Text("Kilometers").tag(true)
                }
                .disabled(session.active != nil || session.awaitingMileage)
                Toggle("GPS speed", isOn: $session.prefs.useGPS)
                    .disabled(session.active != nil || session.awaitingMileage || session.demo)
                Toggle("Save ride routes", isOn: $session.prefs.keepRoutes)
                    .disabled(session.active != nil || session.demo || !session.prefs.useGPS)
                LowBatteryAlertToggle(session: session)
                Button("Delete all routes", role: .destructive) { deleteRoutes = true }
                    .disabled(session.active != nil || session.demo)
            } header: { Text("Riding") } footer: { Text(Self.locationNote) }
            if session.savedID != nil && !session.demo {
                Section("Connection") {
                    if session.status.title != nil { LabeledContent(session.boardName, value: session.status.title ?? "") }
                    Toggle("Connect automatically", isOn: $session.autoConnect)
                    if session.connected { Button("Disconnect") { session.disconnect() }.disabled(session.active != nil) }
                    Button("Forget board", role: .destructive) { forget = true }.disabled(session.active != nil)
                }
            }
            Section("Advanced") {
                NavigationLink("Readings") { Diagnostics(session: session) }
                NavigationLink("Remote") { ControllerView(session: session) }
                NavigationLink("Battery log") { BatteryLog(session: session) }
            }
        }.navigationTitle("Garage")
        .confirmationDialog("Forget this board?", isPresented: $forget, titleVisibility: .visible) {
            Button("Forget board", role: .destructive) { session.disconnect(forget: true) }
        } message: { Text("Your rides stay on this iPhone.") }
        .confirmationDialog("Delete all saved routes?", isPresented: $deleteRoutes, titleVisibility: .visible) {
            Button("Delete all routes", role: .destructive) {
                guard session.active == nil else { return }
                Task { deleteFailed = !(await Self.deleteLocationHistory()) }
            }
        } message: { Text("Apple Maps comparisons are deleted too. Ride stats and heart rate stay.") }
        .alert(Self.notDeleted, isPresented: $deleteFailed) { Button("OK", role: .cancel) {} }
        .toolbar {
            if session.demo {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Leave demo") { session.disconnect() }.disabled(session.active != nil)
                }
            }
        }
    }
}

/// The model Coast shows: detected by default, or the rider's pick when the controller reports another
/// model. The pick changes the stock parts and range Coast assumes. Nothing is sent to the board.
struct BoardModelPicker: View {
    @Binding var prefs: Preferences

    var body: some View {
        Picker(selection: $prefs.boardOverride) {
            Text("Automatic").tag(BoardModel?.none)
            ForEach(BoardModel.allCases) { model in Text(model.name).tag(BoardModel?.some(model)) }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(prefs.shownModel?.name ?? "Not detected yet")
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: "skateboard") }
        }
        .accessibilityIdentifier("boardModel")
    }

    private var note: String {
        let stock = "Stock " + (prefs.shownModel ?? .miniX).stockParts
        if prefs.boardOverride != nil {
            return prefs.board.map { "Your pick · board reports \($0.shortName)" } ?? "Your pick · " + stock
        }
        return prefs.board == nil ? "Stock Mini X until it connects" : "Detected · " + stock
    }
}

/// What changed since Coast last trusted this board, and the one way to accept it.
struct BoardReview: View {
    let session: BoardSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                if session.boardDifferences.isEmpty {
                    Text(session.boardChanged ? "Waiting for the board…" : "Nothing changed.")
                } else {
                    ForEach(session.boardDifferences, id: \.self) { Text($0.prefix(1).uppercased() + $0.dropFirst()) }
                }
            } header: { Text("Changed") } footer: { Text("Use the new details only if you changed this board yourself.") }
            Section {
                if session.state == .offline {
                    Button("Connect") { session.connect() }
                } else {
                    Button("Use new details") {
                        session.useNewDetails(on: session.linkID)
                        dismiss()
                    }.disabled(!session.canUseNewDetails)
                }
            }
        }.navigationTitle("Board changed").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}

struct Diagnostics: View {
    @State private var remove = false
    let session: BoardSession
    private var board: Snapshot { session.board }
    var body: some View {
        List {
            Section {
                LabeledContent("Model", value: board.display(.model))
                LabeledContent("Firmware", value: board.display(.firmware))
                LabeledContent("Modes", value: board.display(.modeCount))
                if let count = board.byte(.modeCount), count < 3 {
                    Label(ControlLock.modes(count).text, systemImage: "exclamationmark.triangle").foregroundStyle(.yellow)
                }
                LabeledContent("Stock odometer", value: session.prefs.number(board.stockMiles) + " " + session.prefs.unit)
                if let id = session.savedID, !session.demo { LabeledContent("Board ID", value: String(id.uuidString.suffix(4))) }
                if let detail = session.failureDetail { LabeledContent("Last problem", value: detail) }
            } header: { Text("Board details") }
            beamsAccess
            if session.baseline != nil {
                Section {
                    if session.boardChanged {
                        NavigationLink("Review changes") { BoardReview(session: session) }
                    }
                    Button("Remove board details", role: .destructive) { remove = true }
                        .disabled(session.active != nil || session.pending != nil)
                } footer: { Text("Saved on this iPhone only.") }
            }
            if !session.connected { Text("Connect to load readings.").foregroundStyle(.secondary) }
            ForEach(["Board", "Battery", "Beams", "Device"], id: \.self) { title in
                let available = Field.allCases.filter {
                    session.discovered.contains($0) && group($0) == title
                }
                if !available.isEmpty {
                    Section(title) {
                        ForEach(available) { field in
                            DisclosureGroup {
                                if let flags = session.access[field] {
                                    Text(flags.channels).font(.caption)
                                    Text(flags.status(field, on: board)).font(.subheadline.bold())
                                }
                                Text(field.uuid).font(.caption.monospaced()).textSelection(.enabled)
                                if let data = board.values[field] {
                                    Text(data.map { String(format: "%02X", $0) }.joined(separator: " "))
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                }
                                if let time = board.dates[field] { Text(time, style: .time).font(.caption) }
                            } label: { LabeledContent(field.label, value: board.display(field)) }
                        }
                    }
                }
            }
            if session.connected {
                Section("Readings") {
                    LabeledContent("Found", value: "\(session.discovered.count)")
                    LabeledContent("Received", value: "\(board.values.count)")
                    if !session.demo {
                        DisclosureGroup("Missing") {
                            ForEach(Field.allCases.filter { board.values[$0] == nil }) { field in
                                LabeledContent(field.label, value: session.access[field]?.status(field, on: board) ?? "Not discovered")
                            }
                        }
                    }
                    ShareLink(item: report) { Label("Share report", systemImage: "square.and.arrow.up") }
                }
            }
        }.navigationTitle("Readings").navigationBarTitleDisplayMode(.inline)
        .onAppear { session.inspecting = true }
        .onDisappear { session.inspecting = false }
        .confirmationDialog("Remove board details?", isPresented: $remove, titleVisibility: .visible) {
            Button("Remove and disconnect", role: .destructive) { session.removeBaseline() }
        }
    }

    /// What each Beams characteristic offers, on one screen with Last problem above it.
    @ViewBuilder private var beamsAccess: some View {
        let fields = Field.allCases.filter { $0.beams && session.access[$0] != nil }
        if !fields.isEmpty {
            Section {
                ForEach(fields) { field in
                    LabeledContent(field.label, value: session.access[field]?.properties ?? "—")
                        .accessibilityIdentifier("beamsAccess-" + field.rawValue)
                }
            } header: { Text("Beams access") } footer: {
                Text("What this board offers for each setting. Coast sends a change only where the board offers a write. The change is confirmed once Coast reads back the new value. Until then it was only sent.")
            }
        }
    }

    private func group(_ f: Field) -> String {
        if f.beams { return "Beams" }
        if f.service == Field.vehicle { return "Board" }
        return f.service == "180A" ? "Device" : "Battery"
    }

    private var report: String {
        let context = session.demo ? "demo" : "board"
        return "Coast • \(context) • \(session.prefs.shownModel?.name ?? "No model") • \(session.prefs.setup.detail)\n" +
            board.report(access: session.access, simulated: session.demo) +
            (session.failureDetail.map { "\nLast problem · " + $0 } ?? "")
    }
}
