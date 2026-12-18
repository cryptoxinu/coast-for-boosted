import SwiftUI
import WidgetKit

struct BoardEntry: TimelineEntry {
    let date: Date
    let summary: WatchComplication?
    let relevance: TimelineEntryRelevance?

    var stale: Bool { summary?.isStale(at: date) ?? true }
}

/// Reads what the watch app last wrote. The second entry marks the values as last known
/// once they are old, so no reload is spent just to age them.
struct BoardProvider: TimelineProvider {
    private var shared: UserDefaults? { UserDefaults(suiteName: WatchComplication.appGroup) }

    func placeholder(in context: Context) -> BoardEntry {
        BoardEntry(date: .now, summary: .sample, relevance: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (BoardEntry) -> Void) {
        let summary = context.isPreview ? .sample : WatchComplication.load(from: shared)
        completion(BoardEntry(date: .now, summary: summary, relevance: nil))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BoardEntry>) -> Void) {
        let summary = WatchComplication.load(from: shared)
        // Rank higher in the Smart Stack during a ride.
        let relevance = TimelineEntryRelevance(score: summary?.riding == true ? 100 : 1)
        var entries = [BoardEntry(date: .now, summary: summary, relevance: relevance)]
        // Stale entries count the short age up, so a morning glance shows "9h", not yesterday as current.
        if let summary {
            entries += summary.ageSteps(after: .now).map {
                BoardEntry(date: $0, summary: summary, relevance: TimelineEntryRelevance(score: 1))
            }
        }
        completion(Timeline(entries: entries, policy: .never))
    }
}

extension WatchComplication {
    static let sample = WatchComplication(battery: 82, range: "6.8", odometer: "327.4", unit: "mi", asOf: .now,
                                          riding: false, accent: .orange, focus: .battery)

    var batteryText: String { battery.map { "\($0)%" } ?? "—" }
    var rangeText: String { range.map { "\($0) \(unit)" } ?? "—" }
    var odometerText: String { odometer.map { "\($0) \(unit)" } ?? "—" }

    var focusValue: String {
        switch focus {
        case .battery: battery.map(String.init) ?? "—"
        case .range: range ?? "—"
        case .odometer: odometer ?? "—"
        }
    }

    var focusIcon: String {
        switch focus {
        case .battery: "battery.75percent"
        case .range: "location.north.fill"
        case .odometer: "gauge.with.dots.needle.67percent"
        }
    }
}

struct BoardComplicationView: View {
    let entry: BoardEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var rendering

    private var tint: Color {
        guard let summary = entry.summary, !entry.stale else { return .gray }
        if summary.isLow { return .red }
        return summary.accent.color
    }

    /// Color alone doesn't survive tinted faces, so stale values also carry their age.
    private var age: String? {
        guard entry.stale, let summary = entry.summary else { return nil }
        return summary.shortAge(at: entry.date)
    }

    private func spoken(_ value: String) -> String { age == nil ? value : value + ", last known" }

    var body: some View {
        content
            .privacySensitive()
            .widgetAccentable()
            .containerBackground(for: .widget) { Color.black }
    }

    @ViewBuilder
    private var content: some View {
        let summary = entry.summary
        switch family {
        case .accessoryCircular:
            if summary?.focus ?? .battery == .battery {
                Gauge(value: Double(summary?.battery ?? 0), in: 0...100) {
                    if let age { Text(age) } else { Image(systemName: "skateboard") }
                } currentValueLabel: {
                    Text(summary?.battery.map(String.init) ?? "—")
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(tint)
                .accessibilityLabel("Board battery")
                .accessibilityValue(summary.map { spoken($0.batteryText) } ?? "Unavailable")
            } else {
                VStack(spacing: 0) {
                    Image(systemName: summary?.focusIcon ?? "skateboard").font(.caption2)
                    Text(summary?.focusValue ?? "—").font(.system(.body, design: .rounded).bold())
                        .minimumScaleFactor(0.5)
                    Text(age ?? summary?.unit ?? "").font(.caption2)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(summary?.focus.title ?? "Coast")
                .accessibilityValue(summary.map { spoken("\($0.focusValue) \($0.unit)") } ?? "Unavailable")
            }
        case .accessoryCorner:
            Image(systemName: summary?.focusIcon ?? "skateboard")
                .font(.title3)
                .widgetLabel {
                    if summary?.focus ?? .battery == .battery {
                        Gauge(value: Double(summary?.battery ?? 0), in: 0...100) {
                            Text("Battery")
                        } currentValueLabel: {
                            Text([summary?.batteryText ?? "—", age].compactMap { $0 }.joined(separator: " · "))
                        }
                        .tint(tint)
                    } else {
                        Text(summary.map { [$0.focusValue + " " + $0.unit, age].compactMap { $0 }.joined(separator: " · ") } ?? "Coast")
                    }
                }
                .accessibilityLabel(summary?.focus.title ?? "Coast")
                .accessibilityValue(summary.map { spoken($0.focus == .battery ? $0.batteryText : "\($0.focusValue) \($0.unit)") } ?? "")
        case .accessoryInline:
            if let summary {
                Label("\(summary.batteryText) · \(age ?? summary.rangeText)", systemImage: "skateboard")
                    .accessibilityLabel(spoken("Battery \(summary.batteryText), range \(summary.rangeText)"))
            } else {
                Label("Coast", systemImage: "skateboard")
            }
        default:
            rectangular(summary)
        }
    }

    private func rectangular(_ summary: WatchComplication?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: "skateboard")
                Text(summary?.riding == true && !entry.stale ? "Coast · Riding" : "Coast")
            }
            .font(.headline)
            .foregroundStyle(tint)
            if let summary {
                Text("\(summary.batteryText) · \(summary.rangeText) left")
                    .font(.body.bold()).monospacedDigit()
                Group {
                    if entry.stale {
                        Text("As of \(summary.asOf, style: .time)")
                    } else {
                        Text("Stock odometer \(summary.odometerText)")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Open Coast").font(.body)
            }
        }
        // Three lines fit the 40 mm rectangle at the default size; larger text scales rather
        // than clipping a line.
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct BoardComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchComplication.kind, provider: BoardProvider()) { entry in
            BoardComplicationView(entry: entry)
        }
        .configurationDisplayName("Board")
        .description("Battery, range and odometer.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

@main
struct CoastComplications: WidgetBundle {
    var body: some Widget {
        BoardComplication()
    }
}
