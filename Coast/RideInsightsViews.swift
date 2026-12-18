import Charts
import SwiftUI

/// A ride's saved files and analysis. Built off the main thread when a ride opens.
struct LoadedRide: Sendable {
    enum RouteState: Sendable { case none, corrupt, saved(RideRoute) }
    let state: RouteState
    let analysis: RideAnalysis
    var route: RideRoute? { if case .saved(let route) = state { route } else { nil } }
    var corrupt: Bool { if case .corrupt = state { true } else { false } }
}

/// Counts deletions of saved ride files. Views that show loaded files reload when it changes.
@MainActor @Observable
final class RideFilesGeneration {
    static let shared = RideFilesGeneration()
    fileprivate(set) var value = 0
}

/// Keeps the last few analyses so reopening a ride doesn't redo the work.
@MainActor
enum RideAnalysisCache {
    private static var items: [String: LoadedRide] = [:]
    private static var order: [String] = []
    private static let limit = 12

    /// Observable, so an open ride reloads after its route is deleted anywhere.
    static var generation: Int { RideFilesGeneration.shared.value }

    static func load(_ ride: Ride, demo: Bool, metric: Bool, store: RouteStore = .shared) async -> LoadedRide {
        // Heart rate can reach a saved ride later, from the Watch.
        let key = "\(ride.id)|\(metric)|\(ride.remaining)|\(ride.end.timeIntervalSince1970)|\(ride.heartSummary?.count ?? 0)"
        if let hit = items[key] { return hit }
        let started = generation
        let result = await Task.detached(priority: .userInitiated) { () -> LoadedRide in
            let state: LoadedRide.RouteState
            var log: RideLog?
            var heartRate: HeartRateTrace?
            if demo {
                heartRate = DemoRoute.heartRate(for: ride)
                state = .saved(DemoRoute.make(for: ride))
                log = DemoRoute.log(for: ride)
            } else {
                do { state = try store.load(ride.id).map(LoadedRide.RouteState.saved) ?? .none }
                catch { state = .corrupt }
                log = try? store.loadLog(ride.id)
                // Only rides with a summary have a file; an unreadable one just hides heart rate.
                if ride.heartSummary != nil { heartRate = try? store.loadHeartRate(ride.id) }
            }
            let route: RideRoute? = if case .saved(let route) = state { route } else { nil }
            return LoadedRide(state: state, analysis: RideAnalysis(ride: ride, route: route, log: log, heartRate: heartRate,
                                                                   bandEdges: RideAnalysis.bandEdges(metric: metric)))
        }.value
        // A delete during the read means this result may hold removed data. Don't keep it.
        guard started == generation else { return result }
        items[key] = result
        order.append(key)
        if order.count > limit { items[order.removeFirst()] = nil }
        return result
    }

    static func removeAll() {
        items = [:]
        order = []
        RideFilesGeneration.shared.value += 1
    }

    static func invalidate(_ id: UUID) {
        RideFilesGeneration.shared.value += 1
        let prefix = id.uuidString
        items = items.filter { !$0.key.hasPrefix(prefix) }
        order.removeAll { $0.hasPrefix(prefix) }
    }
}

struct EfficiencyPanel: View {
    let analysis: RideAnalysis
    let prefs: Preferences
    let typical: Double?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 104), spacing: 10)]
        let compared = RideInsights.comparedToTypical(analysis.whPerMile, typical: typical)
        VStack(alignment: .leading, spacing: 10) {
            Text("Efficiency").eyebrow()
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                if let compared {
                    StatTile(title: "Vs usual", value: percent(compared), unit: compared > 0 ? "more" : "less", estimate: true)
                }
                if let range = analysis.projectedRange {
                    StatTile(title: "Full range", value: prefs.number(range.full), unit: prefs.unit, estimate: true)
                    StatTile(title: "Range left", value: prefs.number(range.left), unit: prefs.unit, estimate: true)
                }
                if let perMile = analysis.batteryPerMile {
                    StatTile(title: prefs.metric ? "Per km" : "Per mile",
                             value: (perMile / prefs.conversion).formatted(.number.precision(.fractionLength(1))), unit: "%")
                }
            }
            if !analysis.gradeEnergy.isEmpty {
                Text(analysis.gradeEnergy.map { "\($0.kind.rawValue) \(prefs.efficiency($0.whPerMile))" }
                    .joined(separator: " · ") + " \(prefs.efficiencyUnit) Est.")
                    .font(.caption.monospacedDigit()).foregroundStyle(Color.quiet)
            }
            if !analysis.modeSeconds.isEmpty { Text(modes).font(.caption).foregroundStyle(Color.quiet) }
            if analysis.chargingSeen { Label("Charger detected", systemImage: "bolt.batteryblock").font(.caption) }
        }
        .accessibilityElement(children: .contain)
    }

    private var modes: String {
        let total = analysis.modeSeconds.values.reduce(0, +)
        return "Mode " + analysis.modeSeconds.sorted { $0.value > $1.value }.map { slot, seconds in
            let name = Snapshot.modes.indices.contains(slot) ? Snapshot.modes[slot] : "Slot \(slot + 1)"
            return "\(name) \(Int((seconds / total * 100).rounded()))%"
        }.joined(separator: " · ")
    }

    private func percent(_ value: Double) -> String {
        abs(value * 100).formatted(.number.precision(.fractionLength(0))) + "%"
    }
}

struct BehaviorPanel: View {
    let behavior: RideBehavior
    let prefs: Preferences
    let select: (RideEvent) -> Void
    @State private var expanded = false
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Riding").eyebrow()
                Spacer()
                Text(behavior.source == .board ? "Board speed" : "GPS speed").font(.caption2).foregroundStyle(Color.quiet)
            }
            Text(behavior.summary).font(.subheadline.weight(.semibold)).accessibilityIdentifier("behaviorSummary")
            HStack(spacing: 16) {
                Label("\(behavior.count(.topSpeed)) top-speed", systemImage: RideEventKind.topSpeed.symbol)
                Label(Duration.seconds(behavior.idleSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)) + " idle",
                      systemImage: "pause.circle")
            }
            .font(.caption).foregroundStyle(Color.quiet)
            bands
            let listed = behavior.events.filter { $0.kind != .stop }
            if !listed.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(listed) { event in
                        Button { select(event) } label: { row(event) }.buttonStyle(.plain)
                    }
                } label: {
                    Text("Events (\(listed.count))").font(.subheadline)
                }
            }
        }
        .panel()
    }

    private var bands: some View {
        let total = max(1, behavior.bands.reduce(0) { $0 + $1.seconds })
        return Chart(behavior.bands) { band in
            BarMark(x: .value("Time", band.seconds / 60), y: .value("Speed", label(band)))
                .foregroundStyle(band.upper == RideBehavior.stoppedMPH ? Color.gray : Color.ember)
                .annotation(position: .trailing) {
                    Text("\(Int((band.seconds / total * 100).rounded()))%").font(.caption2).foregroundStyle(Color.quiet)
                }
        }
        .chartXAxisLabel("Minutes")
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
        .frame(height: CGFloat(behavior.bands.count) * rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time at speed")
        .accessibilityValue(behavior.bands.filter { $0.seconds >= 1 }.map {
            "\(label($0)): \(Int(($0.seconds / total * 100).rounded())) percent"
        }.joined(separator: ", "))
    }

    private func label(_ band: SpeedBand) -> String {
        if band.upper == RideBehavior.stoppedMPH { return "Idle" }
        let low = prefs.number(band.lower, digits: 0)
        guard let upper = band.upper else { return "\(low)+ \(prefs.speedUnit)" }
        return "\(low)–\(prefs.number(upper, digits: 0))"
    }

    private func row(_ event: RideEvent) -> some View {
        HStack(spacing: 10) {
            Image(systemName: event.kind.symbol).frame(width: 22).foregroundStyle(event.kind.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.kind.label).font(.subheadline)
                Text(detail(event)).font(.caption.monospacedDigit()).foregroundStyle(Color.quiet)
            }
            Spacer()
            Text(event.start, format: .dateTime.hour().minute().second()).font(.caption2).foregroundStyle(Color.quiet)
        }
        .frame(minHeight: 44).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows it on the map")
    }

    private func detail(_ event: RideEvent) -> String {
        switch event.kind {
        case .topSpeed: return "\(prefs.number(event.peak)) \(prefs.speedUnit)"
        case .stop: return Duration.seconds(event.peak).formatted(.units(width: .narrow))
        case .hardStart, .hardBrake:
            return "\(prefs.number(event.fromMPH, digits: 0)) → \(prefs.number(event.toMPH, digits: 0)) \(prefs.speedUnit) · " +
                "\(prefs.number(event.peak)) \(prefs.speedUnit)/s"
        }
    }
}

extension RideEventKind {
    var tint: Color {
        switch self {
        case .hardStart: .orange
        case .hardBrake: .red
        case .topSpeed: .mint
        case .stop: .gray
        }
    }
}

struct GPSCheckPanel: View {
    let session: BoardSession
    let ride: Ride
    let check: GPSCheck?

    var body: some View {
        if let check {
            VStack(alignment: .leading, spacing: 8) {
                Text("GPS speed check").eyebrow()
                Text(headline(check)).font(.subheadline.weight(.semibold))
                Text("\(check.samples) samples · \(session.prefs.number(check.miles)) \(session.prefs.unit) steady" +
                     (check.distanceRatio.map { " · GPS distance \(percent($0 - 1))" } ?? ""))
                    .font(.caption).foregroundStyle(Color.quiet)
                if abs(check.ratio - 1) >= CalibrationAdvisor.minimumChange,
                   let cause = CalibrationAdvisor.likelyCause(ratio: check.ratio, setup: ride.setup) {
                    Text(cause).font(.caption.weight(.medium)).foregroundStyle(Color.ember)
                }
                // The card offers this board's calibration, so only its own rides show it.
                if session.owns(ride), session.prefs.setup.sameParts(as: ride.setup) { CalibrationCard(session: session) }
            }
            .panel()
        }
    }

    private func headline(_ check: GPSCheck) -> String {
        let change = check.ratio - 1
        guard abs(change) >= CalibrationAdvisor.minimumChange else { return "Board speed matches GPS." }
        return "Board reads \(abs(change * 100).formatted(.number.precision(.fractionLength(0))))% \(change > 0 ? "slow" : "fast")."
    }

    private func percent(_ value: Double) -> String {
        (value * 100).formatted(.number.precision(.fractionLength(0)).sign(strategy: .always())) + "%"
    }
}
