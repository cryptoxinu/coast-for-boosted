import SwiftUI

/// The vertical pager. Readings sit on true black, which blends into the bezel and costs least on
/// OLED. During a ride the speed face is the page the wrist raise lands on.
struct Instruments: View {
    let packet: WatchPacket
    let bridge: WatchReceiver
    let ride: WatchRideController
    @State private var page: Page
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.scenePhase) private var phase

    /// A followed trip's navigation leads the pager while it lasts.
    enum Page: Hashable { case nav, board(WatchPage) }

    init(packet: WatchPacket, bridge: WatchReceiver, ride: WatchRideController) {
        self.packet = packet
        self.bridge = bridge
        self.ride = ride
        _page = State(initialValue: bridge.nav == nil ? .board(packet.dashboard.startPage) : .nav)
    }

    private var settings: WatchDashboard { packet.dashboard }
    private var accent: Color { settings.accent.color }
    private var workout: RideWorkout { ride.workout }
    /// Without a workout, watchOS suspends Coast when the wrist drops; readings would be stale.
    private var resting: Bool { (dimmed || phase != .active) && !workout.running }
    /// Always On during a workout: a dimmed face that still updates about once a second.
    private var alwaysOn: Bool { dimmed && workout.running }

    var body: some View {
        // Keep the pager and its focus stable while readings change. The navigation stack gives
        // each page the top corners beside the clock for toolbar items, as watchOS 10 intends.
        NavigationStack {
            TabView(selection: $page) {
                if let nav = bridge.nav {
                    NavigationPage(nav: nav, accent: accent, alwaysOn: alwaysOn)
                        .tag(Page.nav)
                        .containerBackground(Color.black, for: .tabView)
                }
                ForEach(settings.pages, id: \.self) { page in
                    content(page)
                        .tag(Page.board(page))
                        .containerBackground(Color.black, for: .tabView)
                }
            }
            .tabViewStyle(.verticalPage)
        }
        .tint(accent)
        .onChange(of: settings.openingPage) { _, _ in if page != .nav { page = .board(settings.startPage) } }
        .onChange(of: settings.pages) { _, pages in
            if case .board(let shown) = page, !pages.contains(shown) { page = .board(settings.startPage) }
        }
        // A trip starting on the phone brings its navigation forward; its end goes back to the readings.
        .onChange(of: bridge.nav?.trip) { _, trip in
            if trip != nil { page = .nav } else if page == .nav { page = .board(settings.startPage) }
        }
        // Like the Workout app, move to the readings once a ride starts, unless a trip is being followed.
        .onChange(of: workout.running) { _, running in
            guard running, page == .board(.ride), let face = settings.pages.first(where: { $0 == .board || $0 == .gps })
            else { return }
            page = .board(face)
        }
    }

    @ViewBuilder
    private func content(_ page: WatchPage) -> some View {
        switch page {
        case .board, .gps:
            timed { time in SpeedFace(model: face(page, at: time), alwaysOn: alwaysOn) }
        case .dashboard:
            timed { time in dashboard(at: time) }
        case .ride:
            RidePage(packet: packet, bridge: bridge, ride: ride, accent: accent, alwaysOn: alwaysOn)
        }
    }

    private func timed<Content: View>(@ViewBuilder content: @escaping (Date) -> Content) -> some View {
        let now = Date.now
        let ticks = resting ? [] : packet.expirations.filter { $0 > now }
        return TimelineView(.explicit([now] + ticks)) { tick in
            content(max(tick.date, Date.now))
        }
    }

    /// Nil while live. Otherwise one short reason.
    private func issue(at time: Date) -> String? {
        if resting { return "Paused" }
        if packet.sentAt == .distantPast { return "Open Coast on iPhone" }
        // Outside a ride the phone lets the board link go; that is normal, not a fault.
        if !packet.connected { return bridge.readings == nil ? "Connect board on iPhone" : "Disconnected" }
        if !packet.isFresh(at: time) { return bridge.reachable ? "Waiting for iPhone" : "iPhone not reachable" }
        return nil
    }

    private func shown(_ metric: WatchMetric, at time: Date, problem: String?) -> WatchShown {
        guard !resting else { return .missing }
        if problem == nil {
            let sample = packet.reading(metric, at: time)
            if sample != .missing { return WatchShown(value: sample.value, unit: sample.unit) }
        }
        guard let last = bridge.readings?.lastKnown(metric) else { return .missing }
        return WatchShown(value: last.value, unit: last.unit, stale: true)
    }

    // MARK: Speed

    private func face(_ source: WatchPage, at time: Date) -> SpeedFace.Model {
        let gps = source == .gps
        let problem = issue(at: time)
        let reading = problem != nil ? WatchReading.missing :
            (gps ? packet.liveGPS(at: time) : packet.reading(.speed, at: time))
        let status: String?
        if let problem { status = problem }
        else if reading == .missing { status = gps ? (packet.gpsHint ?? "Check GPS on iPhone") : "Waiting for board" }
        else { status = nil }
        let unit = packet.readings[.speed]?.unit ?? packet.gpsSpeed?.unit ?? bridge.readings?.readings[.speed]?.unit ?? "mph"
        let battery = shown(.battery, at: time, problem: problem)
        let trailing: SpeedFace.Detail?
        if workout.running, settings.showsHeartRate, let rate = workout.heartRate {
            trailing = SpeedFace.Detail(value: "\(Int(rate.rounded()))", unit: "BPM", icon: "heart.fill", tint: .red,
                                        stale: false, label: "Heart rate")
        } else if gps, reading != .missing, let accuracy = packet.gpsAccuracy {
            trailing = SpeedFace.Detail(value: accuracy, unit: "", icon: "scope", tint: .secondary, stale: false,
                                        label: "GPS accuracy")
        } else {
            let range = shown(.range, at: time, problem: problem)
            trailing = range == .missing ? nil :
                SpeedFace.Detail(value: range.value, unit: range.unit, icon: "location.north.fill", tint: accent,
                                 stale: range.stale, label: "Estimated range")
        }
        return SpeedFace.Model(
            title: gps ? "GPS" : "BOARD",
            label: gps ? "iPhone GPS speed" : "Board speed",
            value: reading == .missing ? nil : reading.value,
            unit: reading == .missing ? unit : reading.unit,
            scale: unit == "km/h" ? 40 : 25,
            tint: gps ? .mint : accent,
            status: status,
            since: problem != nil && bridge.readings != nil && problem != "Paused" ? bridge.readings?.sentAt : nil,
            battery: Int(battery.value).map {
                SpeedFace.Battery(percent: $0, stale: battery.stale,
                                  low: $0 <= packet.reserve ?? bridge.readings?.reserve ?? WatchPacket.defaultReserve)
            },
            detail: trailing,
            rideStart: workout.running ? workout.startDate : nil,
            recording: workout.running || (packet.recording && problem == nil)
        )
    }

    // MARK: Dashboard

    private func dashboard(at time: Date) -> some View {
        let problem = issue(at: time)
        let values = [settings.main, settings.left, settings.right].map { shown($0, at: time, problem: problem) }
        let stale = values.contains(where: \.stale)
        // The fullest layout that fits without scrolling; scrolling only at large text sizes.
        return ViewThatFits(in: .vertical) {
            dashboardReadout(at: time, problem: problem, stale: stale, density: .regular)
            dashboardReadout(at: time, problem: problem, stale: stale, density: .compact)
            dashboardReadout(at: time, problem: problem, stale: stale, density: .tight)
            ScrollView { dashboardReadout(at: time, problem: problem, stale: stale, density: .regular) }
        }
        .toolbar {
            // A one-word state beside the clock, so a snapshot never reads as live. A longer
            // item would push the clock off a small watch, so reasons go in the content.
            ToolbarItem(placement: .topBarLeading) {
                dashboardStatus(problem: problem, stale: stale)
            }
            // In the bottom corner, which the readings can't use anyway.
            if problem != nil && !resting {
                ToolbarItemGroup(placement: .bottomBar) {
                    Spacer()
                    Button { bridge.requestUpdate() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                            // The bar fills the button with the accent; the glyph needs its own color.
                            .foregroundStyle(.black)
                    }
                    .accessibilityHint("Requests the latest readings from your iPhone.")
                }
            }
        }
    }

    private func dashboardReadout(at time: Date, problem: String?, stale: Bool,
                                  density: WatchReadout.Density) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // A stale snapshot already says "as of" beside the clock.
            if let problem, !stale {
                Text(problem).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WatchReadout(dashboard: settings, setup: packet.setup, density: density) { metric in
                shown(metric, at: time, problem: problem)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }

    private func dashboardStatus(problem: String?, stale: Bool) -> some View {
        Group {
            if stale, let since = bridge.readings?.sentAt {
                AgeText(date: since, style: .narrow)
                    .accessibilityLabel("Last known readings")
            } else if problem != nil {
                Text(resting ? "Paused" : "No data")
            } else {
                HStack(spacing: 4) {
                    Circle().fill(packet.recording ? Color.red : Color.green).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(packet.recording ? "Riding" : "Live")
                }
            }
        }
        .font(.footnote.weight(.medium))
        // Explicit, so the toolbar doesn't tint it with the accent color.
        .foregroundStyle(Color(white: 0.7))
        .lineLimit(1)
    }
}

/// "As of 12 min ago" for a snapshot. Redrawn once a minute only while it is on screen.
struct AgeText: View {
    var prefix = ""
    let date: Date
    /// `.narrow` reads "12m ago", short enough to sit beside the clock.
    var style = Date.RelativeFormatStyle.UnitsStyle.abbreviated

    var body: some View {
        TimelineView(.everyMinute) { _ in
            Text(prefix + date.formatted(.relative(presentation: .numeric, unitsStyle: style)))
        }
    }
}

// MARK: - Speed face

/// One speed, read at a glance: a 270° speedometer arc, a large number, and battery plus one
/// detail in the arc's open bottom.
struct SpeedFace: View {
    struct Battery: Equatable {
        let percent: Int
        let stale: Bool
        /// At or below the rider's low-battery level from iPhone.
        let low: Bool
    }

    struct Detail: Equatable {
        let value: String
        let unit: String
        let icon: String
        let tint: Color
        let stale: Bool
        let label: String
    }

    struct Model: Equatable {
        let title: String
        let label: String
        /// Nil when there is no current speed. Never an old number.
        let value: String?
        let unit: String
        let scale: Double
        let tint: Color
        let status: String?
        let since: Date?
        let battery: Battery?
        let detail: Detail?
        let rideStart: Date?
        let recording: Bool

        var fraction: Double {
            guard let value, let speed = Double(value.replacingOccurrences(of: ",", with: ".")) else { return 0 }
            return min(1, max(0, speed / scale))
        }
    }

    let model: Model
    let alwaysOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Laid out on the whole display. The paged view's safe area keeps a wide band at the top
        // and bottom on every size (56 pt and 40 pt on a 49 mm Ultra); centring the gauge in it
        // left the face sitting low. The layout keeps clear of the clock instead.
        GeometryReader { geometry in
            let layout = WatchFaceLayout(display: geometry.size)
            let size = layout.diameter
            ZStack {
                gauge(size)
                center(size)
                    .offset(y: -size * 0.02)
                // Inset from the display's rounded corners.
                footer(size)
                    .frame(width: layout.footerWidth)
                    .offset(y: layout.footerY - layout.center.y)
            }
            .frame(width: size, height: size)
            .position(layout.center)
        }
        .ignoresSafeArea()
        // Speed isn't private. A privacy-sensitive face would be redacted in Always On mid-ride.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.label)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func gauge(_ size: CGFloat) -> some View {
        let line = max(6, size * 0.055)
        let style = StrokeStyle(lineWidth: line, lineCap: .round)
        return ZStack {
            Circle().trim(from: 0, to: 0.75)
                .stroke(Color.white.opacity(alwaysOn ? 0.08 : 0.14), style: style)
            Circle().trim(from: 0, to: 0.75 * model.fraction)
                .stroke(alwaysOn ? AnyShapeStyle(Color.white.opacity(0.55)) :
                            AnyShapeStyle(AngularGradient(colors: [model.tint.opacity(0.55), model.tint],
                                                          center: .center, startAngle: .zero,
                                                          endAngle: .degrees(270))),
                        style: style)
                .animation(reduceMotion || alwaysOn ? nil : .easeOut(duration: 0.35), value: model.fraction)
        }
        .rotationEffect(.degrees(135))
        .padding(line / 2)
    }

    private func center(_ size: CGFloat) -> some View {
        VStack(spacing: size * 0.005) {
            HStack(spacing: 4) {
                if model.recording {
                    Circle().fill(alwaysOn ? Color.secondary : Color.red).frame(width: 6, height: 6)
                }
                Text(model.title)
                    .font(.system(size: size * 0.072, weight: .bold, design: .rounded))
                    .tracking(1.2)
                    .foregroundStyle(alwaysOn ? AnyShapeStyle(.secondary) : AnyShapeStyle(model.tint))
            }
            if let value = model.value {
                Text(value)
                    .font(.system(size: size * 0.34, weight: alwaysOn ? .medium : .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .foregroundStyle(alwaysOn ? Color.white.opacity(0.75) : .white)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                Text(model.unit.uppercased())
                    .font(.system(size: size * 0.072, weight: .semibold, design: .rounded))
                    .tracking(1)
                    .foregroundStyle(.secondary)
            } else {
                // No number at all when speed isn't current: just say why.
                Text(model.status ?? "No speed")
                    .font(.system(size: size * 0.1, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(alwaysOn ? 0.5 : 0.7))
                    .multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.7)
                    .frame(maxWidth: size * 0.66)
                    .padding(.vertical, size * 0.03)
                if let since = model.since {
                    AgeText(prefix: "As of ", date: since)
                        .font(.system(size: size * 0.068, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            if let start = model.rideStart, model.value != nil {
                Text(timerInterval: start...Date.distantFuture, countsDown: false)
                    .font(.system(size: size * 0.07, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(alwaysOn ? AnyShapeStyle(.secondary) : AnyShapeStyle(model.tint))
            }
        }
    }

    private func footer(_ size: CGFloat) -> some View {
        let font = Font.system(size: size * 0.078, weight: .semibold, design: .rounded)
        return HStack(alignment: .center) {
            if let battery = model.battery {
                HStack(spacing: 4) {
                    BatteryBar(percent: battery.percent,
                               tint: battery.stale || alwaysOn ? .gray : (battery.low ? .red : .green))
                        .frame(width: size * 0.13, height: size * 0.06)
                    Text("\(battery.percent)%")
                        .foregroundStyle(battery.stale || alwaysOn ? .secondary : .primary)
                }
            }
            Spacer(minLength: 4)
            if let detail = model.detail {
                HStack(spacing: 3) {
                    Image(systemName: detail.icon)
                        .font(.system(size: size * 0.06))
                        .foregroundStyle(detail.stale || alwaysOn ? AnyShapeStyle(.secondary) : AnyShapeStyle(detail.tint))
                    Text(detail.unit.isEmpty ? detail.value : "\(detail.value) \(detail.unit)")
                        .foregroundStyle(detail.stale || alwaysOn ? .secondary : .primary)
                }
            }
        }
        .font(font)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var accessibilityValue: String {
        var parts = [model.value.map { "\($0) \(model.unit)" } ?? "Unavailable"]
        if let status = model.status { parts.append(status) }
        if let battery = model.battery {
            parts.append("Battery \(battery.percent) percent" + (battery.stale ? ", last known" : ""))
        }
        if let detail = model.detail {
            parts.append("\(detail.label) \(detail.value) \(detail.unit)" + (detail.stale ? ", last known" : ""))
        }
        return parts.joined(separator: ". ")
    }
}

/// A small battery glyph whose fill tracks the charge.
struct BatteryBar: View {
    let percent: Int
    let tint: Color

    var body: some View {
        GeometryReader { geometry in
            let cap = geometry.size.width * 0.08
            HStack(spacing: 1) {
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: geometry.size.height * 0.28, style: .continuous)
                        .stroke(Color.white.opacity(0.45), lineWidth: 1)
                    RoundedRectangle(cornerRadius: geometry.size.height * 0.18, style: .continuous)
                        .fill(tint)
                        .padding(2)
                        .frame(width: max(4, (geometry.size.width - cap - 1) * CGFloat(percent) / 100))
                }
                RoundedRectangle(cornerRadius: 1).fill(Color.white.opacity(0.45))
                    .frame(width: cap, height: geometry.size.height * 0.4)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Ride page

/// Session controls lead the pager, as in the Workout app: one large Start, or End with the
/// ride's time and heart rate, and a summary afterwards.
struct RidePage: View {
    let packet: WatchPacket
    let bridge: WatchReceiver
    let ride: WatchRideController
    let accent: Color
    let alwaysOn: Bool

    @ScaledMetric(relativeTo: .title) private var scaledTimer: CGFloat = 32
    private var timerSize: CGFloat { min(scaledTimer, 44) }
    private var workout: RideWorkout { ride.workout }
    private var settings: WatchDashboard { packet.dashboard }

    var body: some View {
        // Everything on one screen where it fits, as on a 49 mm Ultra; a tighter version on
        // small watches; scrolling only at large text sizes.
        ViewThatFits(in: .vertical) {
            page(compact: false)
            page(compact: true)
            ScrollView { page(compact: false) }
        }
    }

    private func page(compact: Bool) -> some View {
        VStack(spacing: compact ? 4 : 8) {
            if workout.running, let start = workout.startDate { running(start, compact: compact) } else { idle(compact: compact) }
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }

    private func running(_ start: Date, compact: Bool) -> some View {
        VStack(spacing: compact ? 4 : 8) {
            Text(timerInterval: start...Date.distantFuture, countsDown: false)
                .font(.system(size: compact ? timerSize * 0.85 : timerSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(alwaysOn ? .white : accent)
                .accessibilityLabel("Ride time")
            // Units go before the numbers do on a narrow watch; the icons still say which is which.
            ViewThatFits(in: .horizontal) {
                stats(units: true, spacing: compact ? 10 : 18)
                stats(units: false, spacing: 10)
            }
            if !alwaysOn {
                RoundAction(title: "End", icon: "xmark", tint: .red, disabled: workout.phase == .ending, compact: true,
                            inline: compact, scale: 0.8) {
                    ride.endRide()
                }
                status(phoneLine)
            }
        }
    }

    private func stats(units: Bool, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            if settings.showsHeartRate {
                Stat(value: workout.heartRate.map { "\(Int($0.rounded()))" }, unit: "BPM", icon: "heart.fill",
                     tint: .red, label: "Heart rate", dimmed: alwaysOn, showsUnit: units)
            }
            Stat(value: workout.energy.map { "\(Int($0.rounded()))" }, unit: "CAL", icon: "flame.fill",
                 tint: .orange, label: "Active energy", dimmed: alwaysOn, showsUnit: units)
        }
    }

    @ViewBuilder
    private func idle(compact: Bool) -> some View {
        if let summary = workout.summary, workout.phase == .idle {
            RideSummary(summary: summary, accent: accent)
        }
        RoundAction(title: ride.phoneRideWaiting ? "Join Ride" : "Start Ride", icon: "figure.skateboarding",
                    tint: accent, disabled: workout.phase == .starting, prominent: true, scale: compact ? 0.8 : 1) {
            ride.startRide()
        }
        .accessibilityHint("Starts a workout on your watch and records the ride on iPhone.")
        if workout.phase == .starting { ProgressView().frame(height: 20) }
        if let problem = workout.problem { status(problem) }
        if let reply = bridge.commandStatus { status(reply.message) }
        else if ride.phoneRideWaiting { status("Riding on iPhone") }
    }

    private var phoneLine: String {
        if packet.rideStart != nil && packet.isRecent(at: .now) { return "Riding on iPhone" }
        // "Starting" means the phone accepted the request; if no ride follows, say so.
        if let status = bridge.commandStatus, let at = bridge.commandStatusAt,
           status.outcome != .starting || Date.now.timeIntervalSince(at) < WatchCommand.startWindow { return status.message }
        return WatchCommandReply.idle.message
    }

    private func status(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A circular control with its title beneath, as in the Workout app's controls page.
private struct RoundAction: View {
    let title: String
    let icon: String
    let tint: Color
    var disabled = false
    var prominent = false
    var compact = false
    /// A capsule with the title beside the icon, for a small display.
    var inline = false
    /// Share of the full-size control's diameter.
    var scale: CGFloat = 1
    let action: () -> Void
    @ScaledMetric(relativeTo: .title) private var base: CGFloat = 64
    private var diameter: CGFloat { base * scale }

    var body: some View {
        Button(action: action) {
            if inline {
                Label(title, systemImage: icon)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 40)
                    .background(Capsule().fill(tint.opacity(0.22)))
            } else {
                stacked
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
    }

    private var stacked: some View {
        VStack(spacing: compact ? 3 : 6) {
                Image(systemName: icon)
                    .font(.system(size: diameter * 0.42, weight: .semibold))
                    .foregroundStyle(prominent ? Color.black : tint)
                    .frame(width: prominent ? diameter * 1.25 : diameter, height: prominent ? diameter * 1.25 : diameter)
                    .background(Circle().fill(prominent ? tint : tint.opacity(0.22)))
                Text(title).font(.headline)
        }
    }
}

/// The end-of-ride summary Apple's workout guidance calls for.
private struct RideSummary: View {
    let summary: RideWorkout.Summary
    let accent: Color

    var body: some View {
        VStack(spacing: 2) {
            Text("LAST RIDE").font(.caption2.weight(.bold)).tracking(1).foregroundStyle(accent)
            Text(Duration.seconds(summary.duration)
                .formatted(.time(pattern: summary.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                .font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
            Text([summary.energy.map { "\(Int($0.rounded())) CAL" },
                  summary.savedToHealth ? "Saved to Health" : nil].compactMap { $0 }.joined(separator: " · "))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.bottom, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct Stat: View {
    let value: String?
    let unit: String
    let icon: String
    let tint: Color
    let label: String
    let dimmed: Bool
    var showsUnit = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Image(systemName: icon).font(.footnote).foregroundStyle(dimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint))
            Text(value ?? "--").font(.system(.title3, design: .rounded).weight(.semibold)).monospacedDigit()
            // The unit never wraps onto a second line ("BP M" on a 40 mm watch).
            if showsUnit { Text(unit).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).fixedSize() }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value.map { "\($0) \(unit)" } ?? "Unavailable")
    }
}
