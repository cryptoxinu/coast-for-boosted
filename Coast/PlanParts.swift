import SwiftUI

extension Reach {
    var color: Color {
        switch self {
        case .ok: .mint
        case .tight: .yellow
        case .short: Color(red: 1, green: 0.38, blue: 0.36)
        }
    }
}

struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// The battery now, what the trip uses, and what's left on arrival.
struct BatteryTrail: View {
    let charge: Int
    let arrival: Arrival?
    let reserve: Int

    var body: some View {
        GeometryReader { space in
            let width = space.size.width, left = arrival?.middle ?? charge
            let tint = arrival?.reach.color ?? .mint
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                // What the trip uses
                Capsule().fill(tint.opacity(0.22)).frame(width: max(14, width * Double(charge) / 100))
                Capsule().fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(14, width * Double(left) / 100))
                    .shadow(color: tint.opacity(0.35), radius: 8)
                RoundedRectangle(cornerRadius: 1).fill(left > reserve ? Color.black.opacity(0.45) : .white.opacity(0.5)).frame(width: 2, height: 14)
                    .offset(x: width * Double(reserve) / 100)
            }
        }
        .frame(height: 14)
        .accessibilityHidden(true)
    }
}

/// A subway bullet or bus badge.
struct LineBadge: View {
    let ride: TransitRide
    var size: CGFloat = 26

    var body: some View {
        let isCircle = !ride.bus && ride.line.count == 1
        Text(ride.line)
            .font(.system(size: size * (isCircle ? 0.62 : 0.46), weight: .bold)).foregroundStyle(LineColor.text(ride.line))
            .padding(.horizontal, isCircle ? 0 : 7)
            .frame(minWidth: size, minHeight: size)
            .background(Color(LineColor.ui(ride.bus ? "bus" : ride.line)), in: RoundedRectangle(cornerRadius: isCircle ? size / 2 : 7, style: .continuous))
            .fixedSize()
            .accessibilityLabel(ride.bus ? "\(ride.line) bus" : "\(ride.line) train")
    }
}

struct LiveMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "dot.radiowaves.up.forward").font(.caption2.weight(.bold)).foregroundStyle(.mint)
            .symbolEffect(.variableColor.iterative, isActive: !reduceMotion).accessibilityLabel("Live")
    }
}

extension RoadScore.Grade {
    var color: Color {
        switch self {
        case .great: .mint
        case .good: Color(red: 0.55, green: 0.85, blue: 0.45)
        case .fair: .yellow
        case .rough: Reach.short.color
        }
    }
}

/// The street mix as one stacked bar, best surface on the left. Poor and unpaved stretches are hatched,
/// so they read without color. The parent gives the spoken summary.
struct StreetMixBar: View {
    let quality: RouteQuality
    /// The share with street data. The rest is drawn as a plain grey stretch at the end.
    var coverage = 1.0
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            var x = 0.0
            if coverage < 1 { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.16))) }
            for kind in RouteQuality.order {
                let width = size.width * quality.share(kind) * coverage
                guard width > 0.5 else { continue }
                let box = CGRect(x: x, y: 0, width: width, height: size.height)
                context.fill(Path(box), with: .color(Color(kind.uiColor)))
                if kind == .poor || kind == .avoid {
                    var stripes = Path()
                    var at = box.minX - size.height
                    while at < box.maxX {
                        stripes.move(to: CGPoint(x: at, y: size.height))
                        stripes.addLine(to: CGPoint(x: at + size.height, y: 0))
                        at += 4
                    }
                    context.drawLayer { layer in
                        layer.clip(to: Path(box))
                        layer.stroke(stripes, with: .color(.black.opacity(0.55)), lineWidth: 1.2)
                    }
                }
                x += width
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

/// Score badge: the number and its word, never color alone.
struct RoadBadge: View {
    let road: RoadScore
    var body: some View {
        HStack(spacing: 4) {
            Text("\(road.value)").monospacedDigit()
            Text(road.grade.rawValue)
        }
        .font(.caption.weight(.bold)).foregroundStyle(road.grade.color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(road.grade.color.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

/// Each kind on the route with its share, using the map's line style as the swatch.
struct StreetMixLegend: View {
    let quality: RouteQuality
    var coverage = 1.0
    @ScaledMetric(relativeTo: .caption) private var swatch: CGFloat = 18

    var body: some View {
        let mix = quality.percents(coverage: coverage)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(mix.known, id: \.kind) { item in
                HStack(spacing: 6) {
                    Canvas { context, size in
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                        context.stroke(path, with: .color(Color(item.kind.uiColor)), style: StrokeStyle(
                            lineWidth: item.kind.width + 1.5, dash: (item.kind.dash ?? []).map { CGFloat(truncating: $0) }))
                    }.frame(width: swatch, height: 8)
                    Text("\(item.kind.shortTitle) \(item.percent)%").monospacedDigit()
                }
            }
            if mix.unknown > 0 {
                HStack(spacing: 6) {
                    Capsule().fill(.white.opacity(0.16)).frame(width: swatch, height: 6)
                    Text("No street data \(mix.unknown)%").monospacedDigit()
                }
            }
        }
        .font(.caption).foregroundStyle(Color.quiet)
        .accessibilityHidden(true)
    }
}

extension StreetKind {
    /// For the legend, where space is short.
    var shortTitle: String {
        switch self {
        case .greenway: "Greenway"
        case .protected: "Protected"
        case .painted: "Painted lane"
        case .shared: "Shared street"
        case .avoid: "Unpaved"
        case .poor: "Poor pavement"
        }
    }
}

/// The weather warning at the top of a plan. Text and an icon, so it doesn't rely on color.
struct WeatherBanner: View {
    let text: String
    let icy: Bool
    var body: some View {
        Label {
            Text(text).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: icy ? "snowflake" : "cloud.rain.fill").font(.title3)
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("weatherWarning")
    }
}

struct OptionCard: View {
    let option: TripOption
    let selected: Bool
    let updated: Date
    let shortcut: String?
    let distance: (Double) -> String
    var smoothest = false
    /// Another way there exists, so rough pavement can point to it.
    var transit = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                // Offered the whole free width first, so the strip wraps only when it really doesn't fit.
                strip.layoutPriority(1)
                Spacer(minLength: 4)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int(option.minutes.rounded()))").font(.system(.title2, design: .rounded).bold()).monospacedDigit()
                        .contentTransition(.numericText(value: option.minutes))
                    Text("min").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet)
                }.fixedSize()
            }
            HStack(spacing: 6) {
                if option.isLive { LiveMark() }
                Text(summary).font(.subheadline).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let battery = option.battery {
                    Text(battery.oneWay.reach == .short ? "Low battery" : "\(battery.oneWay.middle)%")
                        .font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(battery.oneWay.reach.color)
                        .contentTransition(.numericText(value: Double(battery.oneWay.middle)))
                }
            }
            if let road = option.road, let quality = option.quality { roadRow(road, quality) }
            if let shortcut { Label(shortcut, systemImage: "bolt.fill").font(.subheadline.weight(.semibold)).foregroundStyle(Color.ember) }
            if selected, option.kind == .transit { steps.transition(.opacity) }
            if selected, let alert = option.alert {
                Label(alert.header, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.yellow).lineLimit(4)
            }
            if selected {
                if !option.notices.isEmpty { Text(option.notices.joined(separator: " · ")).font(.footnote).foregroundStyle(Color.quiet) }
            }
        }
        .multilineTextAlignment(.leading).padding(16)
        .background(selected ? Color(white: 0.145) : Color.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(selected ? Color.ember.opacity(0.9) : .white.opacity(0.05), lineWidth: selected ? 1.5 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .accessibilityElement(children: .combine)
    }

    // MARK: Road quality

    @ViewBuilder private func roadRow(_ road: RoadScore, _ quality: RouteQuality) -> some View {
        // At accessibility sizes the bar, badge and Smoothest don't fit on one line, so they stack and may wrap.
        let stacked = typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 8) {
            (stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))) {
                StreetMixBar(quality: quality, coverage: road.coverage)
                RoadBadge(road: road)
                if smoothest {
                    Label("Smoothest", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.mint)
                        .fixedSize(horizontal: !stacked, vertical: true)
                }
            }
            if selected {
                StreetMixLegend(quality: quality, coverage: road.coverage)
                if let advice = road.advice(transit: transit && option.kind == .skate, distance: distance) {
                    Label(advice, systemImage: "exclamationmark.triangle.fill").font(.footnote.weight(.semibold))
                        .foregroundStyle(road.grade == .rough ? Reach.short.color : .yellow).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(road.spoken(quality) + (smoothest ? " Smoothest." : "")
                            + (selected ? road.advice(transit: transit && option.kind == .skate, distance: distance).map { " " + $0 } ?? "" : ""))
        .accessibilityIdentifier("roadQuality")
    }

    // MARK: Icons in a row, the way the trip goes

    private enum Piece { case move(TransitMove), ride(TransitRide) }
    private var pieces: [Piece] {
        option.itinerary.steps.compactMap { step in
            switch step {
            case .ride(let ride): .ride(ride)
            case .move(let move): !move.inStation && move.minutes >= 0.8 ? .move(move) : nil
            }
        }
    }

    private var strip: some View {
        // Wraps onto a second line when a trip has many legs, so nothing runs off the card.
        RowFlow(spacing: 5) {
            if option.kind == .apple { Image(systemName: "bus.fill").frame(height: 26); Text("Transit").font(.headline) }
            ForEach(Array(pieces.enumerated()), id: \.offset) { index, piece in
                if index > 0 { Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(Color.quiet.opacity(0.6)).accessibilityHidden(true) }
                switch piece {
                case .ride(let ride): LineBadge(ride: ride)
                case .move(let move):
                    HStack(alignment: .lastTextBaseline, spacing: 1) {
                        Image(systemName: move.walking ? "figure.walk" : "skateboard.fill").font(.body.weight(.semibold))
                            .foregroundStyle(move.walking ? .white : Color.ember)
                        if option.kind != .skate {
                            Text("\(Int(move.minutes.rounded()))").font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(Color.quiet)
                        }
                    }.frame(minHeight: 26).accessibilityElement().accessibilityLabel("\(move.walking ? "Walk" : "Skate") \(Int(move.minutes.rounded())) minutes")
                }
            }
            if option.kind == .skate { Text("Skate").font(.headline) }
        }.dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var summary: String {
        switch option.kind {
        case .apple: return "Steps in Apple Maps"
        case .skate:
            var parts = [distance(option.skateMiles)]
            // The road quality row shows the full mix.
            if option.road == nil, let lanes = option.quality.map({ $0.lanes * option.coverage }), lanes >= 0.1 { parts.append("\(Int((lanes * 100).rounded()))% bike lanes") }
            return parts.joined(separator: " · ")
        case .transit:
            guard !option.running, option.rides.isEmpty == false else { return firstRide }
            return "Not running now"
        }
    }

    private var firstRide: String {
        guard let first = option.rides.first else { return "" }
        if let leave = option.leaveBy(from: updated) { return "Leave by \(time(leave)) for the \(first.line) at \(first.from.name)" }
        if let departs = first.departs { return "\(first.line) leaves \(first.from.name) at \(time(departs))" }
        return "\(first.line) from \(first.from.name), about every \(TripTiming.every(first)) min"
    }
    private func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    // MARK: Step by step

    private var steps: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(option.itinerary.steps.enumerated()), id: \.offset) { index, step in
                let isLast = index == option.itinerary.steps.count - 1
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        icon(step).frame(width: 26, height: 26)
                        if !isLast { Capsule().fill(tint(step)).frame(width: 3).frame(minHeight: 14, maxHeight: .infinity).padding(.vertical, 3) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(step, isLast)).font(.subheadline.weight(.semibold))
                        Text(detail(step)).font(.footnote).foregroundStyle(Color.quiet)
                    }.padding(.top, 3).padding(.bottom, isLast ? 0 : 12).fixedSize(horizontal: false, vertical: true)
                }
            }
            if option.draft.extraFares > 0 {
                Text("Needs \(option.draft.extraFares + 1) fares.").font(.footnote).foregroundStyle(Color.quiet).padding(.top, 8)
            }
        }
    }

    @ViewBuilder private func icon(_ step: TransitStep) -> some View {
        switch step {
        case .ride(let ride): LineBadge(ride: ride, size: ride.line.count > 1 ? 20 : 24)
        case .move(let move):
            Image(systemName: move.inStation ? "arrow.triangle.swap" : move.walking ? "figure.walk" : "skateboard.fill")
                .font(.footnote.weight(.bold)).foregroundStyle(move.walking || move.inStation ? .white : Color.ember)
        }
    }
    private func tint(_ step: TransitStep) -> Color {
        switch step {
        case .ride(let ride): Color(LineColor.ui(ride.line))
        case .move(let move): move.walking || move.inStation ? .white.opacity(0.2) : Color.ember.opacity(0.6)
        }
    }
    private func title(_ step: TransitStep, _ isLast: Bool) -> String {
        switch step {
        case .ride(let ride): ride.swapped ? "\(ride.line) to \(ride.to.name)" : "\(ride.line) toward \(ride.toward)"
        case .move(let move):
            move.inStation ? "Change at \(move.toward)"
                : "\(move.walking ? "Walk" : "Skate") to \(isLast || move.toward.isEmpty ? "your destination" : move.toward)"
        }
    }
    private func detail(_ step: TransitStep) -> String {
        switch step {
        case .ride(let ride):
            let start = ride.departs.map { "Leaves \(time($0))" } ?? "About \(max(1, Int(ride.wait.rounded()))) min wait"
            return "\(start). \(ride.stops) stop\(ride.stops == 1 ? "" : "s"), \(Int(ride.minutes.rounded())) min, off at \(ride.to.name)"
        case .move(let move):
            let total = max(1, Int((move.minutes + move.station).rounded()))
            return move.inStation ? "\(total) min" : "\(distance(move.miles)), \(total) min" + (move.station > 0 ? " with stairs" : "")
        }
    }
}

/// Holds the result's shape while the plan loads.
struct PlanSkeleton: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text).font(.headline)
            PhaseAnimator(reduceMotion ? [0.6] : [0.35, 0.9]) { opacity in
                VStack(alignment: .leading, spacing: 14) {
                    HStack { bar(110, 40); Spacer(); bar(80, 40) }
                    bar(nil, 14)
                }.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.8) }.accessibilityHidden(true)
        }
    }
    private func bar(_ width: CGFloat?, _ height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.surface).frame(width: width, height: height).frame(maxWidth: width == nil ? .infinity : nil)
    }
}

/// Lays its views out left to right, starting a new row when the next one doesn't fit. Views in a row share
/// a vertical center.
struct RowFlow: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(subviews, width: proposal.width ?? .infinity)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + row.height / 2), anchor: .leading, proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func rows(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}
