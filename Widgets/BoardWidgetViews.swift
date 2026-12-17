import SwiftUI
import WidgetKit

// Same values as the app's palette in CoastApp.swift.
extension Color {
    static let ember = Color(red: 1, green: 0.404, blue: 0.114)
    static let flare = Color(red: 1, green: 0.62, blue: 0.25)
    static let road = Color(red: 0.048, green: 0.05, blue: 0.06)
    static let quiet = Color(white: 0.7)
}

struct WidgetBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.115, blue: 0.125), .road], startPoint: .top, endPoint: .bottom)
            GeometryReader { space in
                RadialGradient(colors: [.ember.opacity(0.34), .clear], center: UnitPoint(x: 0.1, y: 1.1),
                               startRadius: 0, endRadius: max(space.size.width, space.size.height) * 0.85)
            }
        }
    }
}

struct BoardWidgetView: View {
    let entry: BoardEntry
    let family: WidgetFamily
    @Environment(\.showsWidgetContainerBackground) private var background

    private var snapshot: WidgetSnapshot { entry.snapshot }
    private var status: WidgetSnapshot.Status { snapshot.status(at: entry.date) }
    private var old: Bool { status == .old }
    private var detail: (text: String, unit: String) { entry.detail.value(snapshot) }

    var body: some View {
        Group {
            switch family {
            case .systemMedium: medium
            case .systemLarge: large
            case .accessoryCircular: circular
            case .accessoryRectangular: rectangular
            case .accessoryInline: inline
            default: small
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .widgetURL(CoastRoute.board.url)
    }

    // MARK: Home Screen

    private var small: some View {
        VStack(spacing: background ? 8 : 5) {
            BatteryRing(entry: entry)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 1) {
                if snapshot.asOf != nil { detailLine(size: background ? 16 : 20) }
                StatusLine(entry: entry)
            }
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(snapshot.name).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
            StatusLine(entry: entry)
        }
    }

    /// Named, because a bare distance could be the range, the odometer or a ride.
    private func detailLine(size: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(entry.detail.title).font(.system(size: max(12, size * 0.8), weight: .medium)).foregroundStyle(Color.quiet)
            Reading(value: detail.text, unit: detail.unit, size: size)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
    }

    private var charge: some View {
        VStack(alignment: .trailing, spacing: -2) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                if snapshot.isCharging(at: entry.date) {
                    Image(systemName: "bolt.fill").font(.title3).foregroundStyle(Color.mint)
                }
                Text(snapshot.battery.map { String($0.value) } ?? "—")
                    .font(.system(size: 42, weight: .heavy, design: .rounded)).monospacedDigit()
                if snapshot.battery != nil {
                    Text("%").font(.system(.title3, design: .rounded).bold()).foregroundStyle(Color.quiet)
                }
            }
            .widgetAccentable()
            if snapshot.asOf != nil { detailLine(size: 15) }
        }
        .lineLimit(1).fixedSize()
        .opacity(old ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue(chargeSpoken)
    }

    private var chargeSpoken: String {
        guard snapshot.asOf != nil else { return "No reading" }
        let battery = snapshot.battery.map { "\($0.value) percent" } ?? "No reading"
        return battery + ", " + entry.detail.title + " " + entry.detail.text(snapshot)
    }

    private var tiles: some View {
        HStack(spacing: 0) {
            ForEach(Array(entry.tiles.enumerated()), id: \.offset) { index, metric in
                if index > 0 {
                    Rectangle().fill(.white.opacity(0.13)).frame(width: 1, height: 24)
                }
                Tile(metric: metric, snapshot: snapshot, dim: old)
            }
        }
    }

    private var medium: some View {
        VStack(spacing: 9) {
            HStack(alignment: .top, spacing: 6) {
                header.frame(maxWidth: 132, alignment: .leading).layoutPriority(1)
                BoardArt(model: snapshot.art).frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, -7)
                charge
            }
            BatteryBar(entry: entry)
            tiles
        }
        .foregroundStyle(.white)
    }

    private var large: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top) {
                header
                Spacer(minLength: 8)
                charge
            }
            BoardArt(model: snapshot.art).frame(maxWidth: .infinity, maxHeight: 138).frame(maxHeight: .infinity)
                .padding(.top, -20).padding(.trailing, 56)
            BatteryBar(entry: entry)
            tiles
            if entry.history {
                Rectangle().fill(.white.opacity(0.1)).frame(height: 1)
                Link(destination: CoastRoute.rides.url) { RideHistory(snapshot: snapshot) }
            }
        }
        .foregroundStyle(.white)
    }

    // MARK: Lock Screen

    private var circular: some View {
        Gauge(value: Double(snapshot.battery?.value ?? 0), in: 0...100) {
            Text("Battery")
        } currentValueLabel: {
            VStack(spacing: -3) {
                Text(snapshot.battery.map { String($0.value) } ?? "—")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                if snapshot.isCharging(at: entry.date) {
                    Image(systemName: "bolt.fill").font(.system(size: 11))
                } else {
                    Text(snapshot.shortAge(at: entry.date)).font(.system(size: 11, weight: .semibold))
                }
            }
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .widgetAccentable()
        .opacity(old ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(snapshot.battery.map { "\($0.value)%" } ?? "—").font(.system(.title2, design: .rounded).bold())
                    .widgetAccentable()
                Spacer(minLength: 4)
                if snapshot.asOf != nil {
                    Text(entry.detail.text(snapshot)).font(.system(.headline, design: .rounded))
                }
            }
            BatteryBar(entry: entry, plain: true)
            StatusLine(entry: entry)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .opacity(old ? 0.7 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var inline: some View {
        Label(inlineText, systemImage: snapshot.isCharging(at: entry.date) ? "bolt.fill" : "figure.skateboarding")
            .accessibilityLabel(spoken)
    }

    /// The name gives way to the age once the reading isn't recent.
    private var inlineText: String {
        guard let battery = snapshot.battery else { return snapshot.shortName + " · Connect" }
        let reading = "\(battery.value)% · \(entry.detail.text(snapshot))"
        let age = snapshot.shortAge(at: entry.date)
        return age == "now" ? snapshot.shortName + " " + reading : reading + " · " + age
    }

    private var spoken: String {
        let battery = snapshot.battery.map { "\($0.value) percent" } ?? "no charge reading"
        guard snapshot.asOf != nil else { return "\(snapshot.name), \(battery). \(snapshot.statusText(at: entry.date))" }
        return "\(snapshot.name), \(battery), \(entry.detail.title) \(entry.detail.text(snapshot)). \(snapshot.statusText(at: entry.date))"
    }
}

// MARK: - Pieces

struct BoardArt: View {
    /// The model's picture stem. Files from older versions don't name one.
    let model: String?
    private var name: String { "Board-\(model ?? "mini-x")-top" }

    var body: some View {
        art.scaledToFit()
            // The deck is black, so light it from behind.
            .background {
                Ellipse().fill(EllipticalGradient(colors: [.white.opacity(0.3), .clear], center: .center,
                                                  startRadiusFraction: 0, endRadiusFraction: 0.5))
                    .scaleEffect(x: 1.35, y: 1.3)
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var art: some View {
        // Keep the deck's detail when the Home Screen is tinted or clear.
        if #available(iOS 18, *) {
            Image(name).resizable().widgetAccentedRenderingMode(.desaturated)
        } else {
            Image(name).resizable()
        }
    }
}

struct BatteryRing: View {
    let entry: BoardEntry
    private var snapshot: WidgetSnapshot { entry.snapshot }
    private var old: Bool { snapshot.status(at: entry.date) == .old }

    var body: some View {
        GeometryReader { space in
            let side = min(space.size.width, space.size.height)
            let line = side * 0.1
            ZStack {
                Circle().stroke(.white.opacity(0.13), lineWidth: line)
                if let battery = snapshot.battery {
                    Circle().trim(from: 0, to: max(0.01, Double(battery.value) / 100))
                        .stroke(snapshot.chargeColors(at: entry.date).ring, style: StrokeStyle(lineWidth: line, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .widgetAccentable()
                }
                VStack(spacing: -side * 0.03) {
                    if snapshot.battery == nil {
                        Image(systemName: "figure.skateboarding").font(.system(size: side * 0.32, weight: .semibold))
                            .foregroundStyle(Color.quiet)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(String(snapshot.battery?.value ?? 0))
                                .font(.system(size: side * 0.36, weight: .heavy, design: .rounded)).monospacedDigit()
                            Text("%").font(.system(size: side * 0.16, weight: .bold, design: .rounded)).foregroundStyle(Color.quiet)
                        }
                        if snapshot.isCharging(at: entry.date) {
                            Image(systemName: "bolt.fill").font(.system(size: side * 0.15)).foregroundStyle(Color.mint)
                        }
                    }
                }
            }
            .padding(line / 2)
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .opacity(old ? 0.55 : 1)
    }
}

struct BatteryBar: View {
    let entry: BoardEntry
    /// The Lock Screen works in gray, so it needs brightness instead of color.
    var plain = false

    var body: some View {
        let snapshot = entry.snapshot
        GeometryReader { space in
            ZStack(alignment: .leading) {
                Capsule().fill(plain ? Color(white: 0.4) : .white.opacity(0.14))
                if let battery = snapshot.battery {
                    Capsule().fill(plain ? AnyShapeStyle(.white) : AnyShapeStyle(snapshot.chargeColors(at: entry.date).bar))
                        .frame(width: max(space.size.height, space.size.width * Double(battery.value) / 100))
                        .widgetAccentable()
                }
            }
        }
        .frame(height: 6)
        .opacity(snapshot.status(at: entry.date) == .old ? 0.55 : 1)
        .accessibilityHidden(true)
    }
}

extension WidgetSnapshot {
    /// Low and charging also have an icon or a number, so color is never the only cue.
    func chargeColors(at time: Date) -> (ring: AngularGradient, bar: LinearGradient) {
        let colors: [Color] = isCharging(at: time) ? [.mint, .green] : belowReserve ? [.red, .red] : [.flare, .ember]
        return (AngularGradient(colors: colors, center: .center, startAngle: .degrees(0),
                                endAngle: .degrees(3.6 * Double(max(1, battery?.value ?? 1)))),
                LinearGradient(colors: colors.reversed(), startPoint: .leading, endPoint: .trailing))
    }
}

struct StatusLine: View {
    let entry: BoardEntry

    private var icon: String {
        switch entry.snapshot.status(at: entry.date) {
        case .empty: "antenna.radiowaves.left.and.right"
        case .riding: "figure.skateboarding"
        case .charging: "bolt.fill"
        case .recent, .old: "clock"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).imageScale(.small)
            Text(entry.snapshot.statusText(at: entry.date))
        }
        .font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
        .foregroundStyle(Color.quiet)
        .accessibilityElement(children: .combine)
    }
}

struct Reading: View {
    let value: String
    let unit: String
    let size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value).font(.system(size: size, weight: .bold, design: .rounded)).monospacedDigit()
            if !unit.isEmpty {
                Text(unit).font(.system(size: max(11, size * 0.72), weight: .semibold, design: .rounded)).foregroundStyle(Color.quiet)
            }
        }
        .lineLimit(1).minimumScaleFactor(0.6)
    }
}

struct Tile: View {
    let metric: WidgetMetric
    let snapshot: WidgetSnapshot
    let dim: Bool

    var body: some View {
        if metric.route == .board { content } else { Link(destination: metric.route.url) { content } }
    }

    private var content: some View {
        let value = metric.value(snapshot)
        return VStack(spacing: 1) {
            Reading(value: value.text, unit: value.unit, size: 15)
            Label(metric.title, systemImage: metric.icon)
                .font(.system(size: 11, weight: .medium)).imageScale(.small).labelStyle(TightLabel())
                .foregroundStyle(Color.quiet)
        }
        .opacity(dim && metric != .lastRide && metric != .setup ? 0.6 : 1)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.title)
        .accessibilityValue(value.text == "—" ? "No reading" : metric.text(snapshot))
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon; configuration.title }.lineLimit(1).minimumScaleFactor(0.8)
    }
}

struct RideHistory: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        if let ride = snapshot.rides.first {
            HStack(alignment: .bottom, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last ride").font(.caption.weight(.medium)).foregroundStyle(Color.quiet)
                    Reading(value: snapshot.distance(ride.miles), unit: snapshot.unit, size: 22)
                    Text("\(ride.minutes) min · \(ride.spent)% used").font(.caption).foregroundStyle(Color.quiet)
                    Text(ride.start, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                        .font(.caption).foregroundStyle(Color.quiet)
                }
                .lineLimit(1).fixedSize()
                .accessibilityElement(children: .combine)
                bars
            }
            .privacySensitive()
        } else {
            Label("No rides yet", systemImage: "road.lanes").font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Oldest to newest. The latest ride is the bright one.
    private var bars: some View {
        let rides = Array(snapshot.rides.reversed())
        let longest = max(0.1, rides.map(\.miles).max() ?? 0.1)
        return HStack(alignment: .bottom, spacing: 5) {
            ForEach(rides) { ride in
                let latest = ride.id == rides.last?.id
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(latest ? AnyShapeStyle(LinearGradient(colors: [.flare, .ember], startPoint: .top, endPoint: .bottom))
                                     : AnyShapeStyle(Color.white.opacity(0.24)))
                        .frame(height: max(4, 48 * ride.miles / longest))
                        .widgetAccentable(latest)
                    Text(ride.start, format: .dateTime.weekday(.narrow))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.quiet)
                }
                .frame(maxWidth: 26)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last \(rides.count) rides")
        .accessibilityValue(rides.map { snapshot.distance($0.miles) }.joined(separator: ", ") + " " + snapshot.unit)
    }
}
