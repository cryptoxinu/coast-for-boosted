import MapKit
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

/// One wording for each state, with a word for tight and short, so none rests on colour alone.
extension Arrival {
    /// On a card or a mode: "16%", "16% · tight" or "Below reserve".
    var label: String {
        switch reach {
        case .ok: "\(middle)%"
        case .tight: "\(middle)% · tight"
        case .short: "Below reserve"
        }
    }

    /// Under the hero's big number.
    var caption: String {
        switch reach {
        case .ok: "on arrival, ±\(margin)"
        case .tight: "on arrival, tight"
        case .short: "below reserve"
        }
    }

    var spoken: String {
        switch reach {
        case .ok: "arrive with \(middle) percent"
        case .tight: "arrive with \(middle) percent, tight"
        case .short: "below reserve"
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
    var label = "Live"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "dot.radiowaves.up.forward").font(.caption2.weight(.bold)).foregroundStyle(.mint)
            .symbolEffect(.variableColor.iterative, isActive: !reduceMotion).accessibilityLabel(label)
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

/// Score badge: named, with the number and its word, never color alone. "Pavement 60 Fair" beside "Safety 61 Mixed".
struct RoadBadge: View {
    let road: RoadScore
    static func text(_ road: RoadScore) -> String { "Pavement \(road.value) \(road.grade.rawValue)" }
    var body: some View {
        Text(Self.text(road)).monospacedDigit()
        .font(.caption.weight(.bold)).foregroundStyle(road.grade.color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(road.grade.color.opacity(0.14), in: Capsule())
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension SafetyScore.Grade {
    var color: Color {
        switch self {
        case .calm: .mint
        case .mixed: .yellow
        case .busy: Reach.short.color
        }
    }
}

/// "Safety 22 Busy", next to the road quality badge. The number and its word, never color alone.
/// One text, so it wraps rather than running past the card at the largest sizes.
struct SafetyBadge: View {
    let safety: SafetyScore
    var body: some View {
        Text("Safety \(safety.value) \(safety.grade.rawValue)").monospacedDigit()
            .font(.caption.weight(.bold)).foregroundStyle(safety.grade.color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(safety.grade.color.opacity(0.14), in: Capsule())
            .fixedSize(horizontal: false, vertical: true)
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
    enum Tag: String { case recommended = "Recommended", fastest = "Fastest" }
    let option: TripOption
    let selected: Bool
    let updated: Date
    let shortcut: String?
    let distance: (Double) -> String
    var smoothest = false
    /// Another way there exists, so rough pavement can point to it.
    var transit = false
    var tag: Tag?
    /// Why it lost, or what it saves. One line.
    var note: String?
    /// While the planned ride records. The whole-trip minutes and battery no longer apply, so the card shows
    /// `progress`, the riding arrival from `PlanModel.arrival`, or no battery at all.
    var riding = false
    var progress: Arrival?
    /// The planner's clock, for the live badge's age.
    var clock: @Sendable () -> Date = { .now }
    /// Set on the two rows of the Coast and Apple transit pair, which then name their side and compare.
    var pair: TransitPair?
    /// Apple's row while MapKit hasn't answered.
    var checking = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var arrival: Arrival? { riding ? progress : option.battery?.oneWay }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // First, so VoiceOver reads the tag and service status before the legs.
            if tag != nil || option.impact != nil || pair != nil { badges }
            HStack(alignment: .center, spacing: 10) {
                // The icons get the free width first, so a short trip never wraps at default sizes.
                strip.layoutPriority(1)
                Spacer(minLength: 4)
                if !riding, option.timeKnown {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(Int(option.minutes.rounded()))").font(.system(.title2, design: .rounded).bold()).monospacedDigit()
                            .contentTransition(.numericText(value: option.minutes))
                        Text("min").font(.footnote.weight(.semibold)).foregroundStyle(Color.quiet)
                    }.fixedSize()
                }
            }
            // At accessibility sizes the summary, arrival and battery take a line each, so the card never widens.
            let stacked = typeSize.isAccessibilitySize
            (stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))) {
                HStack(spacing: 6) {
                    // Checked against the clock, so the badge goes when its reading is too old, refreshed or not.
                    TimelineView(.periodic(from: .now, by: 15)) { _ in
                        if let mark = Self.liveMark(option, at: clock()) { LiveMark(label: mark) }
                    }
                    Text(summary).font(.subheadline).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
                }
                if !stacked { Spacer(minLength: 0) }
                if let arrive = PlanMaps.arrival(option, from: updated) ?? (pair != nil ? PlanPair.arrival(option, from: updated) : nil) {
                    Text(arrive).font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let arrival {
                    Text(arrival.label)
                        .font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(arrival.reach.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.numericText(value: Double(arrival.middle))).accessibilityLabel(arrival.spoken)
                }
            }
            if let routeNote = option.routeNote {
                Label(routeNote, systemImage: "arrow.triangle.branch").font(.footnote).foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let road = option.road, let quality = option.quality { roadRow(road, quality) }
            if let note {
                Text(note).font(.footnote.weight(.medium)).foregroundStyle(Color.quiet).lineLimit(2)
            }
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

    // MARK: Tags and service

    /// Wraps rather than running past the card when the tag and a long status don't fit on one line. At accessibility
    /// sizes each badge takes its own line and wraps inside it, as the road badges do. The tag stops growing at the
    /// first accessibility size, so "Recommended" never breaks mid-word on a phone.
    private var badges: some View {
        let stacked = typeSize.isAccessibilitySize
        return (stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(WrappingRow(spacing: 6))) {
            // The tag first, as on every card, so VoiceOver reads "Recommended" before the pair's side and lead.
            if let tag {
                Text(tag.rawValue).font(.caption.weight(.bold)).foregroundStyle(tag == .recommended ? .black : .white)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(tag == .recommended ? Color.ember : Color.white.opacity(0.14), in: Capsule())
            }
            if let pair {
                Text(PlanPair.name(option)).font(.caption.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Color.white.opacity(0.14), in: Capsule())
                if let badge = PlanPair.badge(option, pair) {
                    // Words first: Faster gets a bolt as well, never colour alone.
                    Label(badge, systemImage: badge == PlanPair.faster ? "bolt.fill" : badge == PlanPair.same ? "equal" : "tortoise.fill")
                        .font(.caption.weight(.bold)).foregroundStyle(badge == PlanPair.faster ? .black : .white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(badge == PlanPair.faster ? Color.mint : Color.white.opacity(0.14), in: Capsule())
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("pairBadge-\(option.id)")
                }
            }
            if let impact = option.impact {
                Label(impact.label, systemImage: "exclamationmark.triangle.fill").font(.caption.weight(.bold)).foregroundStyle(.black)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Color.yellow, in: Capsule())
            }
        }
    }

    // MARK: Road quality

    @ViewBuilder private func roadRow(_ road: RoadScore, _ quality: RouteQuality) -> some View {
        // The named badges don't fit beside the bar, so the bar takes its own line and the badges wrap under it.
        let stacked = typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                StreetMixBar(quality: quality, coverage: road.coverage)
                (stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(WrappingRow(spacing: 6))) {
                    RoadBadge(road: road)
                    if let safety = option.safety { SafetyBadge(safety: safety) }
                    if smoothest {
                        Label("Smoothest", systemImage: "sparkles").font(.caption.weight(.semibold)).foregroundStyle(.mint)
                            .fixedSize(horizontal: !stacked, vertical: true)
                    }
                }
            }
            if selected {
                StreetMixLegend(quality: quality, coverage: road.coverage)
                if let note = option.safety?.note {
                    Text(note).font(.footnote.weight(.semibold)).foregroundStyle(option.safety?.grade == .busy ? Reach.short.color : Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let advice = road.advice(transit: transit && option.kind == .skate, distance: distance) {
                    Label(advice, systemImage: "exclamationmark.triangle.fill").font(.footnote.weight(.semibold))
                        .foregroundStyle(road.grade == .rough ? Reach.short.color : .yellow).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(road.spoken(quality) + (option.safety.map { " " + $0.spoken } ?? "") + (smoothest ? " Smoothest." : "")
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

    /// Wraps onto another row when a long trip doesn't fit, so the card never runs off the screen.
    private var strip: some View {
        WrappingRow(spacing: 5) {
            if option.kind == .apple { Image(systemName: "bus.fill").frame(height: 26); Text(PlanMaps.name(option)).font(.headline) }
            ForEach(Array(pieces.enumerated()), id: \.offset) { index, piece in
                // The chevron travels with the piece after it, so no row starts with one.
                HStack(spacing: 5) {
                    if index > 0 { Image(systemName: "chevron.compact.right").font(.caption).foregroundStyle(Color.quiet.opacity(0.6)).accessibilityHidden(true) }
                    switch piece {
                    case .ride(let ride): LineBadge(ride: ride)
                    case .move(let move):
                        HStack(alignment: .lastTextBaseline, spacing: 1) {
                            Image(systemName: move.walking ? "figure.walk" : "skateboard.fill").font(.body.weight(.semibold))
                                .foregroundStyle(move.walking ? .white : Color.ember)
                            if option.kind == .transit {
                                Text("\(Int(move.minutes.rounded()))").font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(Color.quiet)
                            }
                        }.frame(minHeight: 26).accessibilityElement().accessibilityLabel("\(move.walking ? "Walk" : "Skate") \(Int(move.minutes.rounded())) minutes")
                    }
                }
            }
            if option.kind == .skate { Text("Skate").font(.headline) }
            if option.kind == .walk { Text("Walk").font(.headline) }
        }.dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var summary: String {
        switch option.kind {
        case .apple: return checking ? PlanPair.checking : PlanMaps.summary
        case .walk: return distance(option.walkMiles)
        case .skate:
            var parts = [distance(option.skateMiles)]
            // The road quality row shows the full mix.
            if option.road == nil, let lanes = option.quality.map({ $0.lanes * option.coverage }), lanes >= 0.1 { parts.append("\(Int((lanes * 100).rounded()))% bike lanes") }
            return parts.joined(separator: " · ")
        case .transit:
            guard !option.running, option.rides.isEmpty == false else { return Self.firstRide(option, selected: selected, updated: updated) }
            return "Not running now"
        }
    }

    /// The card's live badge, by its spoken name: "Live" when every ride's times are, "Live departure" when only the
    /// first ride's boarding is. Nil when nothing is, or its reading is older than a live feed may be (delta audit R1).
    nonisolated static func liveMark(_ option: TripOption, at now: Date) -> String? {
        func fresh(_ ride: TransitRide) -> Bool { ride.fetched.map { abs(now.timeIntervalSince($0)) < LiveTransit.staleAfter } ?? false }
        guard option.isLive, let first = option.rides.first, fresh(first) else { return nil }
        return option.liveArrival && option.rides.allSatisfy(fresh) ? "Live" : "Live departure"
    }

    /// The transit card's first line: when to leave, or when and where the first ride leaves.
    nonisolated static func firstRide(_ option: TripOption, selected: Bool, updated: Date) -> String {
        func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        guard let first = option.rides.first else { return "" }
        // Selected, the departure line above the cards says when to leave.
        if selected, option.isLive { return "\(first.line) from \(first.from.name)" }
        if let leave = option.leaveBy(from: updated) { return "Leave by \(time(leave)) for the \(first.line) at \(first.from.name)" }
        if let departs = first.departs { return "\(first.line) leaves \(first.from.name) at \(time(departs))" }
        if let departs = first.timetableDeparts { return "\(first.line) leaves \(first.from.name) at \(time(departs)), timetable" }
        // No frequency is made up from one wait (delta audit R1).
        return "\(first.line) from \(first.from.name)"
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
                        if case .ride(let ride) = step {
                            // The time and its source age together: an old live time turns into its timetable time or
                            // an estimate on screen, not only at the next plan.
                            TimelineView(.periodic(from: .now, by: 30)) { context in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(PlanStep.board(ride, now: max(updated, context.date))).font(.subheadline.weight(.semibold))
                                    Text(rideDetail(ride, now: context.date)).font(.footnote).foregroundStyle(Color.quiet)
                                }
                            }
                            Text(PlanStep.getOff(ride)).font(.subheadline.weight(.semibold))
                            if ride.approximatePath {
                                Label(PlanStep.approximate, systemImage: "scribble").font(.footnote).foregroundStyle(Color.quiet)
                            }
                        } else {
                            Text(title(step, isLast)).font(.subheadline.weight(.semibold))
                            Text(detail(step)).font(.footnote).foregroundStyle(Color.quiet)
                        }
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
        case .ride(let ride): PlanStep.board(ride, now: updated)
        case .move(let move):
            move.inStation ? "Change at \(move.toward)"
                : "\(move.walking ? "Walk" : "Skate") to \(isLast || move.toward.isEmpty ? "your destination" : move.toward)"
        }
    }
    /// "Scheduled · 12 min ride", "Live · 2 min ago · 12 min ride", or the usual gap when no run is known.
    private func rideDetail(_ ride: TransitRide, now: Date) -> String {
        let ridden = "\(Int(ride.minutes.rounded())) min ride"
        // No run to name: the time is an estimate, and no frequency is made up from one wait.
        guard let source = PlanStep.source(ride, now: now) else { return "Estimated · \(ridden)" }
        return "\(source) · \(ridden)"
    }
    private func detail(_ step: TransitStep) -> String {
        switch step {
        case .ride(let ride): return rideDetail(ride, now: updated)
        case .move(let move):
            let total = max(1, Int((move.minutes + move.station).rounded()))
            if move.inStation { return "\(total) min" }
            // A straight-line guess says so: its time is an estimate and the trip has no turns for it (delta audit R1).
            return "\(distance(move.miles)), \(total) min" + (move.station > 0 ? " with stairs" : "") + (move.straightGuess ? ", estimated, no turns" : "")
        }
    }
}

/// Apple's transit card and a ruled-out skate leave Coast for Apple Maps, with no chooser (S20). Every other way
/// starts a Coast trip, whose chooser hands a leg to Maps.
enum PlanMaps {
    static let button = "Open Maps"

    /// Apple's transit option has no steps to follow, and a ruled-out skate shouldn't start a ride.
    static func opens(_ option: TripOption, blocked: Bool) -> Bool {
        option.kind == .apple || blocked && option.kind == .skate
    }

    /// The directions Maps opens with: cycling for a ruled-out skate, transit for Apple's card.
    static func mode(_ option: TripOption) -> String { option.kind == .skate ? "cycling" : "transit" }

    /// "Open Apple Maps, transit 32 min": where the tap goes, and which card it belongs to.
    static func label(_ option: TripOption) -> String {
        let name = "Open Apple Maps, \(mode(option))"
        return option.timeKnown ? "\(name) \(Int(option.minutes.rounded())) min" : name
    }

    /// What the tap does, under the hero's buttons and as the VoiceOver hint.
    static func footnote(_ option: TripOption) -> String { "Opens Apple Maps with \(mode(option)) directions." }
    static func hint(_ option: TripOption) -> String { footnote(option) }
    /// Apple's card in place of a route summary.
    static let summary = "Opens in Apple Maps"
    static let failure = TripMaps.openFailure + " Check that Maps is installed."

    /// Apple's card by name: "Transit", or "Transit in Apple Maps" when MapKit gave no time to show beside it.
    static func name(_ option: TripOption) -> String { option.timeKnown ? "Transit" : "Transit in Apple Maps" }

    /// "Arrive 2:04 PM" on Apple's card, when MapKit gave its time: from when it was asked, so it doesn't slide as the
    /// plan's clock `now` moves. Once the plan is due to ask again, it claims no arrival (delta audit R1).
    static func arrival(_ option: TripOption, from now: Date) -> String? {
        guard option.kind == .apple, option.timeKnown, let asked = option.fixedAt, now.timeIntervalSince(asked) < PlanModel.planLife
        else { return nil }
        return "Arrive \(asked.addingTimeInterval(option.minutes * 60).formatted(date: .omitted, time: .shortened))"
    }

    /// Door to door, from where the rider is or the typed start.
    static func request(_ option: TripOption, from origin: PlanPlace, to destination: PlanPlace) -> PlanMapsRequest {
        PlanMapsRequest(from: origin.isHere ? nil : origin, to: destination, mode: option.kind == .skate ? .cycling : .transit)
    }

    /// `-plan-maps-fails` stands in a Maps that refuses, so UI tests see the failure without leaving Coast.
    @MainActor static var forLaunch: any PlanMapsOpening {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-plan-maps-fails") { return RefusingPlanMaps() }
        #endif
        return SystemPlanMaps()
    }
}

struct PlanMapsRequest: Equatable {
    enum Mode: Equatable { case transit, cycling }
    /// Nil is where the rider is.
    let from: PlanPlace?
    let to: PlanPlace
    let mode: Mode
}

/// Opens Apple Maps. The real one asks MapKit; tests use a fake, as trips do with `MapsOpening`.
@MainActor
protocol PlanMapsOpening {
    /// False when Maps didn't open: deleted, restricted or refused.
    func open(_ request: PlanMapsRequest) -> Bool
}

@MainActor
struct SystemPlanMaps: PlanMapsOpening {
    func open(_ request: PlanMapsRequest) -> Bool {
        let start = request.from.map { TripMaps.item($0.name, $0.spot) } ?? MKMapItem.forCurrentLocation()
        let mode = request.mode == .cycling ? MKLaunchOptionsDirectionsModeCycling : MKLaunchOptionsDirectionsModeTransit
        return MKMapItem.openMaps(with: [start, TripMaps.item(request.to.name, request.to.spot)],
                                  launchOptions: [MKLaunchOptionsDirectionsModeKey: mode])
    }
}

#if DEBUG
private struct RefusingPlanMaps: PlanMapsOpening {
    func open(_ request: PlanMapsRequest) -> Bool { false }
}
#endif

/// The Plan's handoffs to Apple Maps. A Maps that doesn't open is said on the card that asked, with a haptic and a
/// VoiceOver announcement, until another way is chosen. Nothing starts in Coast either way.
@MainActor @Observable
final class PlanHandoff {
    @ObservationIgnored private let opener: any PlanMapsOpening
    /// The option whose handoff failed.
    private(set) var problem: String?
    /// Counts failures, for the error haptic.
    private(set) var failures = 0

    init(opener: any PlanMapsOpening) { self.opener = opener }

    func open(_ option: TripOption, from origin: PlanPlace, to destination: PlanPlace) {
        report(opener.open(PlanMaps.request(option, from: origin, to: destination)), for: option)
    }

    /// A Coast transit card's Maps button: the same door-to-door transit directions as Apple's card, no chooser.
    func openTransit(_ option: TripOption, from origin: PlanPlace, to destination: PlanPlace) {
        report(opener.open(PlanMapsRequest(from: origin.isHere ? nil : origin, to: destination, mode: .transit)), for: option)
    }

    func selected(_ id: String?) {
        if problem != id { problem = nil }
    }

    private func report(_ opened: Bool, for option: TripOption) {
        guard !opened else { problem = nil; return }
        problem = option.id
        failures += 1
        AccessibilityNotification.Announcement(PlanMaps.failure).post()
    }
}

/// Coast's best transit and Apple's, side by side (S21 §3.7.1 item 5). Each row names its side, says Faster or by
/// how much it is slower in words, never by colour alone, and shows its minutes and arrival.
enum PlanPair {
    static let title = "Transit"
    static let checking = "Checking Apple Maps…"
    static let usuallyFaster = "Apple Maps is usually faster here."
    static let faster = "Faster"
    static let same = "About the same"

    static func name(_ option: TripOption) -> String { option.kind == .apple ? "Apple Maps" : "Coast" }

    /// "Faster", "5 min slower" or "About the same" for one row. Nil until Apple's time is known.
    static func badge(_ option: TripOption, _ pair: TransitPair) -> String? {
        guard let lead = pair.lead else { return nil }
        let apple = option.kind == .apple
        switch lead {
        case .same: return same
        case .apple(let minutes): return apple ? faster : "\(minutes) min slower"
        case .coast(let minutes): return apple ? "\(minutes) min slower" : faster
        }
    }

    /// "Arrive 2:09 PM" on both rows of the pair, as the hero says it: Apple's from when it was asked, Coast's from
    /// the plan's leave time, "about" for an inferred arrival and none for an estimate.
    static func arrival(_ option: TripOption, from now: Date) -> String? { PlanView.arrival(option, at: now) }

    /// The row in one line, as VoiceOver reads it before the card: "Coast · 34 min · arrive 2:09 PM · L + M" or
    /// "Apple Maps · 29 min · arrive 2:04 PM". Apple's without a time: "Apple Maps · Checking Apple Maps…".
    static func line(_ option: TripOption, from now: Date, checking: Bool = false) -> String {
        var parts = [name(option)]
        if option.timeKnown {
            parts.append("\(Int(option.minutes.rounded())) min")
            if let arrive = arrival(option, from: now) { parts.append(arrive.replacingOccurrences(of: "Arrive", with: "arrive")) }
        } else if checking {
            parts.append(Self.checking)
        }
        if option.kind == .transit, !option.rides.isEmpty { parts.append(option.rides.map(\.line).joined(separator: " + ")) }
        return parts.joined(separator: " · ")
    }
}

/// A ride's step on a Plan card, in the guide's words (§3.7.1 item 6): "Board the L toward 8 Av at Bedford Av · 1:45 AM",
/// its time's source as a word, then "Get off at 14 St-Union Sq · 3 stops".
enum PlanStep {
    /// The run's time: live when a current feed gives it, else the timetable run the re-timed trip still catches. Once
    /// the live time is over 5 minutes old, the same run's own timetable time when it has one.
    static func time(_ ride: TransitRide, now: Date) -> Date? {
        if aged(ride, now: now) != nil, let scheduled = ride.scheduledDeparts { return scheduled }
        return ride.departs ?? ride.timetableDeparts
    }

    /// Whole minutes since a live time was fetched, from 5 minutes on (S23), as the feed and the guide count it. Nil for a fresh or timetable time.
    static func aged(_ ride: TransitRide, now: Date) -> Int? {
        guard ride.source != .scheduled, ride.departs != nil, let fetched = ride.fetched else { return nil }
        let age = now.timeIntervalSince(fetched)
        return age >= LiveTransit.staleAfter ? Int(age / 60) : nil
    }

    /// An aged live time with no timetable counterpart is an estimate: "about 1:41 AM", never relabelled scheduled.
    static func board(_ ride: TransitRide, now: Date) -> String {
        let text = "Board the \(ride.line) \(ride.way) at \(ride.from.name)"
        guard let time = time(ride, now: now) else { return text }
        let estimate = aged(ride, now: now) != nil && ride.scheduledDeparts == nil
        return text + " · " + (estimate ? "about " : "") + time.formatted(date: .omitted, time: .shortened)
    }

    static func getOff(_ ride: TransitRide) -> String {
        // The timetable's stops, or no number at all.
        "Get off at \(ride.to.name)" + (ride.stopCount.map { " · " + $0 } ?? "")
    }

    /// Where the time comes from, in a word: "Live", "Live · 3 min ago", "Live departure · arrival scheduled" or
    /// "Scheduled". Live data more than 5 minutes old is never called live (S23): it is the run's own timetable time
    /// when there is one, else "Last seen 6 min ago". Nil without a timetable run, when the card
    /// gives the usual gap instead.
    static func source(_ ride: TransitRide, now: Date) -> String? {
        guard time(ride, now: now) != nil else { return nil }
        if let age = aged(ride, now: now) { return ride.scheduledDeparts == nil ? "Last seen \(age) min ago" : "Scheduled" }
        guard ride.source != .scheduled, let fetched = ride.fetched else { return "Scheduled" }
        let age = now.timeIntervalSince(fetched)
        let live = ride.source == .live ? "Live" : "Live departure · arrival scheduled"
        return age >= 60 ? "\(live) · \(Int(age / 60)) min ago" : live
    }

    /// Under a ride drawn straight from stop to stop.
    static let approximate = "Map line is approximate"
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

/// Views left to right, each row centered vertically, starting a new row when the next view doesn't fit.
struct WrappingRow: Layout {
    var spacing: CGFloat

    private func rows(_ sizes: [CGSize], width: CGFloat) -> [[Int]] {
        var rows: [[Int]] = [[]], used: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if !rows[rows.count - 1].isEmpty, used + spacing + size.width > width {
                rows.append([])
                used = 0
            }
            used += (rows[rows.count - 1].isEmpty ? 0 : spacing) + size.width
            rows[rows.count - 1].append(index)
        }
        return rows
    }

    /// An item wider than the row gets the row's width, so it wraps its own text instead of widening the card.
    private func measure(_ subviews: Subviews, width: CGFloat?) -> (sizes: [CGSize], rows: [[Int]]) {
        let sizes = subviews.map { item in
            let ideal = item.sizeThatFits(.unspecified)
            guard let width, ideal.width > width else { return ideal }
            return item.sizeThatFits(ProposedViewSize(width: width, height: nil))
        }
        return (sizes, rows(sizes, width: width ?? .infinity))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (sizes, rows) = measure(subviews, width: proposal.width)
        let widths = rows.map { row in row.reduce(0) { $0 + sizes[$1].width } + spacing * CGFloat(max(0, row.count - 1)) }
        let heights = rows.map { row in row.map { sizes[$0].height }.max() ?? 0 }
        return CGSize(width: widths.max() ?? 0, height: heights.reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (sizes, rows) = measure(subviews, width: bounds.width)
        var y = bounds.minY
        for row in rows {
            let height = row.map { sizes[$0].height }.max() ?? 0
            var x = bounds.minX
            for index in row {
                subviews[index].place(at: CGPoint(x: x, y: y + height / 2), anchor: .leading, proposal: ProposedViewSize(sizes[index]))
                x += sizes[index].width + spacing
            }
            y += height + spacing
        }
    }
}
