import SwiftUI

struct Dashboard: View {
    @Bindable var session: BoardSession
    /// A widget link waiting to be opened. Used once, so a later link can't reopen it.
    @Binding var link: CoastRoute?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var sheet: DashboardSheet?
    @State private var review = false
    @State private var lightChange: LightChange?
    @State private var unlock: UUID?
    /// "Rain likely within the hour." after Start ride. Never blocks the ride.
    @State private var weatherNote: RideWeatherNote?
    /// The ride Board's own Start ride began, whose weather note Board shows once.
    @State private var noteRide: UUID?
    /// The day the schedule warning was last tapped away. It comes back the next day.
    @AppStorage("scheduleWarningHidden") private var scheduleWarningHidden = ""
    private static var today: String { Date.now.formatted(.iso8601.year().month().day()) }
    @State private var weatherGate = StartWeatherGate()
    /// Counts touch-and-holds on the Beams tile, for its haptic.
    @State private var beamsHolds = 0

    private var p: Preferences { session.prefs }
    private var board: Snapshot { session.board }
    /// Unlocking and service refreshes replace the link in place, so the dashboard stays put.
    private var parked: Bool { session.connected || session.unlocking || session.refreshingServices }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                header
                if session.active == nil, let finished = session.finished,
                   let ride = p.rides.first(where: { $0.id == finished.id }) {
                    FinishedRideCard(session: session, finished: finished, ride: ride)
                }
                if let ride = session.active {
                    RecordingPanel(session: session, ride: ride) { sheet = .speed }
                } else if parked {
                    parkedPanel
                } else {
                    ConnectPanel(session: session, perform: perform, showGuide: { sheet = .guide })
                }
            }
            .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 24)
        }
        .background(LinearGradient(colors: [Color(white: 0.12), .road, .road], startPoint: .topTrailing, endPoint: .bottomLeading).ignoresSafeArea())
        .buttonStyle(.plain)
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                // Above Start ride, so it is never scrolled out of sight. Sheets show their own.
                if let notice = session.notice, !sheetShowsNotice {
                    Text(notice).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity)
                        .background(.ultraThinMaterial)
                        .accessibilityIdentifier("notice")
                }
                if let warning = ScheduleStatus.shared.warning, scheduleWarningHidden != Self.today {
                    Button { scheduleWarningHidden = Self.today } label: {
                        Label(warning.text, systemImage: "tram.fill").font(.footnote.weight(.medium))
                            .padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity)
                            .background(.ultraThinMaterial)
                    }
                    .accessibilityHint("Hides this until tomorrow.")
                    .accessibilityIdentifier("scheduleWarning")
                }
                if let weatherNote {
                    Label(weatherNote.text, systemImage: weatherNote.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.black)
                        .padding(.horizontal, 16).padding(.vertical, 10).frame(maxWidth: .infinity)
                        .background(Color.yellow)
                        .accessibilityIdentifier("weatherNote")
                }
                rideButton
            }
        }
        .navigationDestination(isPresented: $review) { BoardReview(session: session) }
        .sheet(item: $sheet) { item in
            switch item {
            case .speed: LiveSpeed(session: session)
            case .guide: PairingGuide(guide: session.pairingSteps) {
                sheet = nil
                session.scan()
            }
            case .beams: ControlSheet { BeamsView(session: session) }
            case .modes: ControlSheet { RideModes(session: session) }
            }
        }
        .confirmsLights($lightChange, session: session)
        .confirmsUnlock($unlock, session: session)
        .sensoryFeedback(.success, trigger: session.confirmations)
        .onChange(of: link, initial: true) { _, route in
            guard let route else { return }
            link = nil
            review = false
            sheet = route == .beams && session.connected ? .beams : nil
        }
        .onChange(of: session.status) { _, status in
            if let title = status.title { AccessibilityNotification.Announcement(title).post() }
        }
        .onChange(of: session.active?.id) { startLanded() }
        .onChange(of: session.awaitingMileage) { startLanded() }
        .onChange(of: session.startNote) { showStartNote() }
        .task(id: weatherNote) {
            guard weatherNote != nil else { return }
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            weatherNote = nil
        }
        // A sheet that shows the notice keeps it until the sheet closes.
        .task(id: NoticeTimer(notice: session.notice, held: sheetShowsNotice)) {
            guard session.notice != nil, !sheetShowsNotice else { return }
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            session.notice = nil
        }
    }

    private var sheetShowsNotice: Bool { sheet == .beams || sheet == .modes }

    /// Remembers the ride Board's Start ride began. The session looks up every ride's weather itself.
    private func startLanded() {
        if let ride = weatherGate.update(ride: session.active?.id, awaiting: session.awaitingMileage) {
            noteRide = ride
            showStartNote()
        }
    }

    /// The session's note for the ride Board started, once, while that ride is still the one recording.
    private func showStartNote() {
        guard let start = session.startNote, start.ride == noteRide, session.active?.id == start.ride else { return }
        noteRide = nil
        weatherNote = start.note
        Task {
            // After the ride's own announcement, so VoiceOver doesn't cut one off.
            try? await Task.sleep(for: .seconds(1.5))
            guard session.active?.id == start.ride, weatherNote == start.note else { return }
            AccessibilityNotification.Announcement(start.note.text).post()
        }
    }

    private func perform(_ action: BoardStatus.Action) {
        switch action {
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .findBoard: session.scan()
        case .cancel: session.cancelConnection()
        case .connect: session.connect()
        case .pairAgain: sheet = .guide
        case .review: review = true
        case .refresh: session.refreshReadings()
        }
    }

    private var header: some View {
        HStack {
            Brand()
            Spacer()
            if session.connected && session.active == nil {
                Menu {
                    Button(session.demo ? "Leave demo" : "Disconnect") { session.disconnect() }
                } label: {
                    HStack(spacing: 7) {
                        Circle().fill(session.demo || session.limited ? Color.yellow : Color.mint).frame(width: 7, height: 7)
                        Text(session.demo ? "Demo" : (session.limited ? "No battery reading" : "Connected")).font(.caption.bold())
                            .lineLimit(1).minimumScaleFactor(0.5)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(.white.opacity(0.08), in: Capsule())
                }
            }
        }
    }

    @ViewBuilder private var rideButton: some View {
        if session.active != nil || parked {
            let recording = session.active != nil
            Button {
                session.requestBoundary(recording ? .finish : .start)
                if !recording { weatherGate.requested(); startLanded() }
            } label: {
                Label(session.awaitingMileage ? (recording ? "Finishing…" : "Starting…") : (recording ? "Finish ride" : "Start ride"),
                      systemImage: recording ? "stop.fill" : "play.fill").primaryAction()
            }
            .disabled(session.awaitingMileage || (!recording && (!session.connected || session.limited)))
            .opacity(!recording && (!session.connected || session.limited) ? 0.45 : 1)
            .padding(.horizontal, 20).padding(.vertical, 10).background(.ultraThinMaterial)
            .buttonStyle(.plain)
            .sensoryFeedback(.start, trigger: recording) { old, new in !old && new }
            .sensoryFeedback(.stop, trigger: recording) { old, new in old && !new }
        }
    }

    // MARK: Parked

    @ViewBuilder private var parkedPanel: some View {
        if session.status.action != nil, session.connected {
            StatusCard(status: session.status, perform: perform)
        }
        VStack(spacing: 4) {
            Text(session.boardName).font(.system(.title, design: .rounded, weight: .bold)).lineLimit(2).minimumScaleFactor(0.75)
            NavigationLink { WheelSettings(session: session) } label: {
                HStack(spacing: 5) {
                    Text(p.setupTitle)
                    Image(systemName: "chevron.right").font(.caption2.bold())
                }.font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet).frame(minHeight: 44)
            }
        }.multilineTextAlignment(.center)
        NavigationLink { BatteryView(session: session) } label: {
            BatteryRing(percent: board.byte(.battery) ?? (session.connected ? nil : session.lastReading?.battery),
                        charging: board.isCharging == true,
                        range: session.rangeEstimate.map { "about \(p.number($0.miles)) \(p.unit) left" }, full: session.fullIn)
                .opacity(session.connected ? 1 : 0.5)
        }
        // Controls come right after the battery, so they never start out behind Start ride.
        TimelineView(.periodic(from: .now, by: 1)) { clock in
            let now = max(clock.date, Date.now)
            let stacked = typeSize.isAccessibilitySize
            VStack(spacing: 14) {
                let tiles = stacked ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                // Both tiles take the taller one's height, so a two-line note can't leave them uneven.
                tiles {
                    modeTile(at: now)
                    if !session.connected || session.discovered.contains(.lights) { lightsTile(at: now) }
                }.fixedSize(horizontal: false, vertical: true)
                let row = stacked ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 4))
                row {
                    let speed = session.correctedSpeed(at: now)
                    Button { sheet = .speed } label: {
                        Metric(title: "Speed", amount: p.number(speed), unit: p.speedUnit).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("liveSpeed")
                    .accessibilityLabel("Speed")
                    .accessibilityValue(speed == nil ? "Unavailable" : p.number(speed) + " " + p.speedUnit)
                    if !stacked { Divider().frame(height: 36) }
                    NavigationLink { MileageView(session: session) } label: {
                        Metric(title: distanceTitle, amount: p.number(distance), unit: p.unit)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("openMileage")
                    if !stacked { Divider().frame(height: 36) }
                    NavigationLink { BatteryView(session: session) } label: {
                        RangeMetric(shown: session.shownRange, prefs: p).frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("openRange")
                }
            }
        }
        Deck(setup: p.setup, startUnderneath: p.appearance.underneath).id(p.appearance.underneath)
            .frame(maxWidth: 300).frame(height: 120)
    }

    private var mileage: Mileage? { session.currentMileage ?? (session.connected ? nil : session.lastMileage) }

    /// The odometer is the controller's own count, so it stays in stock miles. The trip meter is Coast's, in true miles.
    private var distance: Double? {
        switch p.appearance.distance {
        case .odometer: mileage?.total
        case .trip: mileage?.shownTrip(on: p.setup)?.miles
        case .recorded: session.recordedMiles
        }
    }

    private var distanceTitle: String {
        switch p.appearance.distance {
        case .odometer: "Stock odometer"
        case .trip: mileage?.shownTrip(on: p.setup)?.stock == true ? "Stock trip" : "Trip meter"
        case .recorded: p.appearance.distance.label
        }
    }

    private func modeTile(at now: Date) -> some View {
        let name = board.modeName ?? "—"
        let place = board.selection.flatMap { board.modeValues.firstIndex(of: $0) }.map { "\($0 + 1) of \(board.modeValues.count)" }
        return Button { sheet = .modes } label: {
            VStack(alignment: .leading, spacing: 6) {
                tileIcon("speedometer", lit: false, busy: session.pending == .mode || session.unlocking)
                Text("Ride mode").font(.caption).foregroundStyle(Color.quiet)
                Text(name).font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                Text(place ?? " ").font(.caption).foregroundStyle(Color.quiet)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).panel()
        }
        .accessibilityLabel("Ride mode, " + [name, place].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("rideMode")
    }

    private func lightsTile(at now: Date) -> some View {
        let lock = session.controlLock(for: .lights, at: now)
        let busy = session.pending?.beams == true
        let on = board.byte(.lights) == 1
        let value = board.values[.lights] == nil ? "—" : board.display(.lights)
        let ready = session.pending == nil && !session.unlocking
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                tileIcon("headlight.low.beam.fill", lit: on, busy: busy || session.unlocking)
                Text("Beams").font(.caption).foregroundStyle(Color.quiet)
                Text(value).font(.headline)
                Text(busy ? "Updating…" : (session.unlocking ? "Connecting…" : lock.flatMap(tileNote) ?? " "))
                    .font(.caption).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            // Tap turns Beams on or off. Touch and hold opens every setting, like the settings button beside it.
            .onTapGesture { if ready { tapLights(lock) } }
            .onLongPressGesture(minimumDuration: 0.5) { openBeamsSettings() }
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits([.isButton, .isToggle])
            .accessibilityLabel("Beams")
            .accessibilityValue(busy ? "Updating" : value)
            .accessibilityHint(lock.flatMap(tileNote) ?? "")
            .accessibilityAction { if ready { tapLights(lock) } }
            .accessibilityAction(named: on ? "Turn Beams off" : "Turn Beams on") { if ready { tapLights(lock) } }
            .accessibilityAction(named: "Beams settings") { sheet = .beams }
            .accessibilityIdentifier("beamsToggle")
            Button { sheet = .beams } label: {
                Image(systemName: "sun.max").frame(width: 44, height: 44).background(.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Beams settings")
            .accessibilityIdentifier("beamsSettings")
        }
        .frame(maxHeight: .infinity, alignment: .top).panel()
        .sensoryFeedback(.impact(weight: .medium), trigger: beamsHolds)
    }

    private func openBeamsSettings() {
        beamsHolds += 1
        sheet = .beams
    }

    /// Short checks between readings aren't worth a label that flickers.
    private func tileNote(_ lock: ControlLock) -> String? { lock == .checking || lock == .offline ? nil : lock.text }

    private func tapLights(_ lock: ControlLock?) {
        switch lock {
        case nil: lightChange = session.lightTap(.lights, to: board.byte(.lights) == 1 ? 0 : 1)
        case .unlock: unlock = session.linkID
        case .checking: session.notice = "Checking the board. Try again in a moment."
        case .some(let lock): session.notice = lock.text
        }
    }

    private func tileIcon(_ symbol: String, lit: Bool, busy: Bool) -> some View {
        Group {
            if busy { ProgressView() } else { Image(systemName: symbol).font(.title3).foregroundStyle(lit ? Color.ember : .white) }
        }.frame(height: 26)
    }
}

private struct NoticeTimer: Equatable {
    let notice: String?
    let held: Bool
}

enum DashboardSheet: String, Identifiable {
    case speed, guide, beams, modes
    var id: String { rawValue }
}

private struct ControlSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            content.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

/// Coast's calibrated miles left, with the original Boosted figure underneath so the two can be compared.
struct RangeMetric: View {
    let shown: (estimate: RangeEstimate, live: Bool)?
    let prefs: Preferences

    var body: some View {
        VStack(spacing: 6) {
            Metric(title: "Range", amount: prefs.number(shown?.estimate.miles), unit: prefs.unit)
            if let rated = shown?.estimate.ratedLeft {
                Text(Self.rated(rated, prefs: prefs)).font(.caption2.weight(.medium)).foregroundStyle(Color.quiet)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .opacity(shown?.live == false ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Range")
        .accessibilityValue(value)
    }

    /// "Rated 7.9 mi", with its unit like the estimate above it.
    static func rated(_ miles: Double, prefs: Preferences) -> String { "Rated \(prefs.number(miles)) \(prefs.unit)" }

    private var value: String {
        guard let shown else { return "Unavailable" }
        var parts = ["\(prefs.number(shown.estimate.miles)) \(prefs.unit), Coast estimate"]
        if let rated = shown.estimate.ratedLeft { parts.append("rated \(prefs.number(rated)) \(prefs.unit)") }
        if !shown.live { parts.append("from the last reading") }
        return parts.joined(separator: ", ")
    }
}

struct BatteryRing: View {
    let percent: Int?
    let charging: Bool
    let range: String?
    /// Time to full from the learned charge rate, such as "40 min".
    var full: String?
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 62
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 8) {
            ring
            // Large text doesn't fit inside the ring.
            if typeSize.isAccessibilitySize { caption.multilineTextAlignment(.center) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue(Self.spoken(percent: percent, charging: charging, full: full))
        .accessibilityIdentifier("battery")
    }

    /// The range caption stays on screen, but VoiceOver hears range once, from the Range metric.
    static func spoken(percent: Int?, charging: Bool, full: String?) -> String {
        [percent.map { "\($0) percent" } ?? "Unavailable", charging ? ["charging", full.map { "full in \($0)" }].compactMap { $0 }.joined(separator: ", ") : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    @ViewBuilder private var caption: some View {
        if charging { Label(full.map { "Full in \($0)" } ?? "Charging", systemImage: "bolt.fill").font(.subheadline.weight(.medium)).foregroundStyle(.mint) }
        else if let range { Text(range).font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet) }
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.1), lineWidth: 13)
            Circle().trim(from: 0, to: CGFloat(percent ?? 0) / 100)
                .stroke(Color.ember, style: StrokeStyle(lineWidth: 13, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: percent)
            VStack(spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(percent.map(String.init) ?? "—").font(.system(size: size, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("%").font(.title2.bold()).foregroundStyle(Color.quiet)
                }.lineLimit(1).minimumScaleFactor(0.5)
                if !typeSize.isAccessibilitySize { caption }
            }.padding(24)
        }
        .frame(width: 190, height: 190).padding(7)
    }
}

/// Speed is the hero. Everything that can't be used while riding is gone.
private struct RecordingPanel: View {
    let session: BoardSession
    let ride: Ride
    let openSpeed: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 112

    var body: some View {
        let p = session.prefs
        VStack(spacing: 26) {
            HStack {
                Label { Text(ride.start, style: .timer).monospacedDigit() } icon: { Image(systemName: "record.circle").foregroundStyle(Color.ember) }
                Spacer()
                Label(session.board.byte(.battery).map { "\($0)%" } ?? "\(ride.remaining)%", systemImage: "battery.75percent")
            }.font(.headline)
            if session.rideGap != nil {
                Label("Reconnecting. Your ride is still recording.", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.subheadline).foregroundStyle(.yellow).accessibilityIdentifier("rideGap")
            }
            if let reserve = session.reserveWarning {
                Label("Battery at \(reserve)%.", systemImage: "battery.25percent")
                    .font(.headline).foregroundStyle(.black)
                    .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.yellow, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("reserveBanner")
            }
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                let now = max(clock.date, Date.now)
                let speed = session.correctedSpeed(at: now)
                VStack(spacing: 30) {
                    Button(action: openSpeed) {
                        VStack(spacing: 0) {
                            Text(p.number(speed)).font(.system(size: min(size, 150), weight: .heavy, design: .rounded))
                                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.4)
                            Text(p.speedUnit).font(.title3.weight(.medium)).foregroundStyle(Color.quiet)
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("liveSpeed")
                    .accessibilityLabel("Speed")
                    .accessibilityValue(speed == nil ? "Unavailable" : p.number(speed) + " " + p.speedUnit)
                    .accessibilityAddTraits(.updatesFrequently)
                    HStack(spacing: 4) {
                        Metric(title: "Distance", amount: p.number(ride.miles, digits: 2), unit: p.unit)
                        if session.gps.tracking {
                            Divider().frame(height: 36)
                            Metric(title: "GPS", amount: p.number(session.gps.liveSpeed(at: now)?.mph), unit: p.speedUnit)
                        }
                    }
                }
            }
        }
        .padding(.top, 10)
        .sensoryFeedback(.warning, trigger: session.reserveWarning) { _, new in new != nil }
        .onChange(of: session.reserveWarning) { _, reserve in
            if let reserve { AccessibilityNotification.Announcement("Battery at \(reserve) percent").post() }
        }
    }
}

/// Status, one line and one action. Used wherever the board needs the rider.
struct StatusCard: View {
    let status: BoardStatus
    let perform: (BoardStatus.Action) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let title = status.title { Text(title).font(.headline) }
                if let line = status.line { Text(line).font(.subheadline).foregroundStyle(Color.quiet) }
            }
            Spacer(minLength: 8)
            if let action = status.action {
                Button(status.actionTitle ?? action.title) { perform(action) }
                    .font(.headline).foregroundStyle(Color.ember).frame(minWidth: 44, minHeight: 44)
            }
        }.panel()
    }
}

private struct ConnectPanel: View {
    let session: BoardSession
    let perform: (BoardStatus.Action) -> Void
    let showGuide: () -> Void
    private var status: BoardStatus { session.status }

    private var working: Bool {
        switch status {
        case .searching, .pairingPrompt, .connecting, .looking: true
        default: false
        }
    }

    var body: some View {
        VStack(spacing: 22) {
            Deck(setup: session.prefs.setup, startUnderneath: session.prefs.appearance.underneath)
                .id(session.prefs.appearance.underneath).frame(maxHeight: 220).padding(.top, 8)
            VStack(spacing: 8) {
                if let title = status.title {
                    Text(title).font(.system(.title, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("statusTitle")
                }
                if let line = status.line { Text(line).font(.body).foregroundStyle(Color.quiet) }
                if working { ProgressView().tint(.ember).padding(.top, 6) }
            }.multilineTextAlignment(.center)
            if session.savedID != nil, session.nearby.isEmpty, let last = session.lastReading {
                VStack(spacing: 2) {
                    Text("\(last.battery)%").font(.system(.title, design: .rounded, weight: .bold)).monospacedDigit()
                    Text(last.date, format: .relative(presentation: .named)).font(.subheadline)
                }
                .foregroundStyle(Color.quiet)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Last battery reading")
                .accessibilityValue("\(last.battery) percent, " + last.date.formatted(.relative(presentation: .named)))
                .accessibilityIdentifier("lastReading")
                if let away = session.shownRange, !away.live {
                    RangeMetric(shown: away, prefs: session.prefs).accessibilityIdentifier("offlineRange")
                }
            }
            if !session.nearby.isEmpty { boards }
            actions
        }
    }

    private var boards: some View {
        VStack(spacing: 12) {
            ForEach(session.nearby) { item in
                let twins = session.nearby.filter { $0.name == item.name }.count > 1
                let name = twins ? "\(item.name) · \(item.id.uuidString.suffix(4))" : item.name
                HStack {
                    Text(name).font(.headline).lineLimit(2)
                    Spacer()
                    Button { session.pair(item.id) } label: {
                        Text("Connect").font(.headline).foregroundStyle(.black).padding(.horizontal, 18).frame(minHeight: 44)
                            .background(Color.ember, in: Capsule())
                    }
                    .accessibilityLabel("Connect to \(name)")
                    .accessibilityIdentifier("connectBoard")
                }.panel()
            }
            Text("Keep the remote off for now.").font(.subheadline).foregroundStyle(Color.quiet)
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            if let action = status.action {
                if action == .cancel {
                    secondary("Cancel") { perform(.cancel) }
                } else {
                    Button { perform(action) } label: { Text(status.actionTitle ?? action.title).primaryAction() }
                }
            }
            if case .looking = status { secondary("Scan") { session.scan() } }
            switch status {
            case .newRider, .searching, .notFound, .noReply, .unsupported: secondary("How to pair", showGuide)
            default: EmptyView()
            }
            if session.savedID == nil, !working { secondary("Try the demo") { session.preview() } }
        }
    }

    private func secondary(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).foregroundStyle(Color.quiet).frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
        }
    }
}
