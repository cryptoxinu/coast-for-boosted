import AppIntents
import SwiftUI
import WidgetKit

extension WidgetMetric: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Reading"
    static let caseDisplayRepresentations: [WidgetMetric: DisplayRepresentation] = [
        .range: "Range", .odometer: "Stock odometer", .mode: "Mode",
        .lights: "Lights", .lastRide: "Last ride", .setup: "Wheels"
    ]
}

/// One set of slots shared by every size. The editor shows only the ones that size uses.
struct BoardWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Board"
    static let description = IntentDescription("Choose the readings to show.")

    @Parameter(title: "Next to battery", default: .range) var detail: WidgetMetric
    @Parameter(title: "First", default: .odometer) var first: WidgetMetric
    @Parameter(title: "Second", default: .mode) var second: WidgetMetric
    @Parameter(title: "Third", default: .lights) var third: WidgetMetric
    @Parameter(title: "Ride history", default: true) var history: Bool

    static var parameterSummary: some ParameterSummary {
        Switch(.widgetFamily) {
            Case(.accessoryCircular) { Summary() }
            Case(.systemMedium) {
                Summary {
                    \.$detail
                    \.$first
                    \.$second
                    \.$third
                }
            }
            Case(.systemLarge) {
                Summary {
                    \.$detail
                    \.$first
                    \.$second
                    \.$third
                    \.$history
                }
            }
            DefaultCase { Summary { \.$detail } }
        }
    }
}

struct BoardEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    var detail = WidgetMetric.range
    var tiles: [WidgetMetric] = [.odometer, .mode, .lights]
    var history = true

    init(date: Date, snapshot: WidgetSnapshot, intent: BoardWidgetIntent? = nil) {
        self.date = date
        self.snapshot = snapshot
        guard let intent else { return }
        detail = intent.detail
        tiles = [intent.first, intent.second, intent.third]
        history = intent.history
    }
}

struct BoardProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> BoardEntry {
        BoardEntry(date: .now, snapshot: .sample(at: .now))
    }

    func snapshot(for intent: BoardWidgetIntent, in context: Context) async -> BoardEntry {
        let saved = WidgetStore.shared.read()
        // The gallery shows sample values until there is something real.
        let shown = context.isPreview && saved?.asOf == nil ? WidgetSnapshot.sample(at: .now) : saved ?? WidgetSnapshot()
        return BoardEntry(date: .now, snapshot: shown, intent: intent)
    }

    func timeline(for intent: BoardWidgetIntent, in context: Context) async -> Timeline<BoardEntry> {
        let now = Date.now
        let snapshot = WidgetStore.shared.read() ?? WidgetSnapshot()
        let changes = snapshot.changes(after: now)
        let entries = ([now] + changes.prefix(12)).map { BoardEntry(date: $0, snapshot: snapshot, intent: intent) }
        // New readings only come from the app, which asks for a reload itself.
        return Timeline(entries: entries, policy: changes.count > 12 ? .atEnd : .never)
    }
}

struct BoardWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetStore.kind, intent: BoardWidgetIntent.self, provider: BoardProvider()) { entry in
            BoardWidgetContent(entry: entry)
        }
        .configurationDisplayName("Board")
        .description("See your board’s charge, range and last reading.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct BoardWidgetContent: View {
    let entry: BoardEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        BoardWidgetView(entry: entry, family: family)
            .containerBackground(for: .widget) { WidgetBackdrop() }
    }
}

extension WidgetSnapshot {
    static func sample(at now: Date) -> WidgetSnapshot {
        let read = now.addingTimeInterval(-60)
        var result = WidgetSnapshot(setup: "80 mm · 56T")
        result.battery = .init(value: 82, date: read)
        result.charging = .init(value: false, date: read)
        result.range = .init(value: 4.7, date: read)
        result.odometer = .init(value: 369.9, date: read)
        result.mode = .init(value: "Pro", date: read)
        result.lights = .init(value: true, date: read)
        result.rides = [(0.2, 3.4, 48), (1, 2.1, 31), (2, 4.6, 63), (4, 1.2, 18), (5, 3.9, 55), (6, 2.8, 40), (8, 4.1, 58)].map {
            let start = now.addingTimeInterval(-$0.0 * 86400)
            return RideSummary(start: start, end: start.addingTimeInterval($0.1 * 290), miles: $0.1,
                               spent: $0.2, interrupted: false)
        }
        return result
    }
}

#Preview("Small", as: .systemSmall) { BoardWidget() } timeline: {
    BoardEntry(date: .now, snapshot: .sample(at: .now))
    BoardEntry(date: .now.addingTimeInterval(8 * 3600), snapshot: .sample(at: .now))
    BoardEntry(date: .now, snapshot: WidgetSnapshot())
}
#Preview("Medium", as: .systemMedium) { BoardWidget() } timeline: { BoardEntry(date: .now, snapshot: .sample(at: .now)) }
#Preview("Large", as: .systemLarge) { BoardWidget() } timeline: { BoardEntry(date: .now, snapshot: .sample(at: .now)) }
#Preview("Rectangular", as: .accessoryRectangular) { BoardWidget() } timeline: { BoardEntry(date: .now, snapshot: .sample(at: .now)) }
