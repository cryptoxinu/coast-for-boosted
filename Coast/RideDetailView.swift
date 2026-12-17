import Accessibility
import Charts
import MapKit
import SwiftUI

struct RideDetail: View {
    let session: BoardSession
    let ride: Ride
    @State private var loaded: Loaded?
    @State private var metric = RouteMetric.energy
    @State private var selection: Double?
    @State private var confirmDelete = false
    @State private var showEvents = true
    @State private var more = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private var p: Preferences { session.prefs }
    private var demo: Bool { session.demo && ride.source == "demo" }

    private typealias Loaded = LoadedRide

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let loaded {
                    mapCard(loaded)
                    stats(loaded.analysis)
                    if loaded.analysis.hasRoute { charts(loaded.analysis) }
                    if let heart = loaded.analysis.heart { HeartRatePanel(heart: heart, prefs: p) }
                    if let behavior = loaded.analysis.behavior {
                        BehaviorPanel(behavior: behavior, prefs: p) { event in
                            selection = loaded.analysis.miles(at: event.start).map { $0 * p.conversion }
                        }
                    }
                    GPSCheckPanel(session: session, ride: ride, check: loaded.analysis.gpsCheck)
                    actions(loaded)
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 280)
                }
            }
            .padding(16)
        }
        .background(Color.road)
        .navigationTitle("Ride").navigationBarTitleDisplayMode(.inline)
        .task(id: "\(ride.id)\(p.metric)\(RideAnalysisCache.generation)\(ride.heartSummary?.count ?? 0)") { await load() }
        .confirmationDialog("Delete this route?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete route", role: .destructive) {
                RouteStore.shared.deleteRoute(ride.id)
                RideAnalysisCache.invalidate(ride.id)
                selection = nil
                Task { await load() }
            }
        } message: { Text("Ride stats stay.") }
    }

    private func load() async {
        let result = await RideAnalysisCache.load(ride, demo: demo, metric: p.metric)
        // A newer load replaced this one, for example after a delete.
        guard !Task.isCancelled else { return }
        loaded = result
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ride.start, format: .dateTime.weekday(.wide).month().day().hour().minute()).eyebrow()
            HStack(alignment: .firstTextBaseline) {
                Text("\(p.number(ride.miles, digits: 2)) \(p.unit)")
                    .font(.system(.largeTitle, design: .rounded).weight(.heavy)).monospacedDigit()
                Spacer()
                if ride.interrupted || loaded?.analysis.partialRoute == true {
                    Label("Partial", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.bold()).foregroundStyle(Color.ember)
                }
            }
            Text(ride.setup.title).font(.subheadline).foregroundStyle(Color.quiet)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func mapCard(_ loaded: Loaded) -> some View {
        switch loaded.state {
        case .saved where loaded.analysis.hasRoute:
            VStack(alignment: .leading, spacing: 12) {
                let metric = RouteMetric.available(loaded.analysis).contains(metric) ? metric : .energy
                RouteMap(analysis: loaded.analysis, metric: metric, highlight: highlighted(loaded.analysis)?.coordinate,
                         showEvents: showEvents, prefs: p)
                    .frame(height: typeSize.isAccessibilitySize ? 240 : 300)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                Picker("Color route by", selection: $metric) {
                    ForEach(RouteMetric.available(loaded.analysis)) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("routeMetric")
                if loaded.analysis.behavior?.events.isEmpty == false {
                    Toggle("Show events", isOn: $showEvents).font(.subheadline)
                }
                let hasElevation = loaded.analysis.elevationGain != nil
                if metric == .elevation && !hasElevation {
                    Text("No elevation data.").font(.caption).foregroundStyle(Color.quiet)
                } else {
                    RouteLegend(scale: RouteScale(metric, analysis: loaded.analysis), prefs: p)
                }
                if metric == .energy && loaded.analysis.hasBoardGap {
                    Text("Gray: no board data").font(.caption2).foregroundStyle(Color.quiet)
                }
                if metric == .heartRate {
                    Label("Peaks marked with their bpm", systemImage: "heart.fill")
                        .font(.caption2).foregroundStyle(Color.quiet)
                    if loaded.analysis.segments.contains(where: { $0.heartRate == nil }) {
                        Text("Gray: no heart rate").font(.caption2).foregroundStyle(Color.quiet)
                    }
                }
            }
            .panel()
        case .corrupt:
            emptyRoute("Route couldn’t be read.", systemImage: "exclamationmark.triangle")
        default:
            emptyRoute("No route saved.", systemImage: "map")
        }
    }

    private func emptyRoute(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.subheadline).foregroundStyle(Color.quiet)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel()
            .accessibilityIdentifier("noRoute")
    }

    /// Six readings by default. The rest sit under More so one ride doesn't read like a spreadsheet.
    private func stats(_ a: RideAnalysis) -> some View {
        let columns = typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 104), spacing: 10)]
        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                StatTile(title: "Distance", value: p.number(a.boardMiles, digits: 2), unit: p.unit)
                StatTile(title: "Duration", value: clock(a.duration), unit: "")
                StatTile(title: "Average", value: p.number(a.averageMPH), unit: p.speedUnit)
                StatTile(title: "Top speed", value: p.number(a.maxMPH), unit: p.speedUnit)
                StatTile(title: "Battery", value: a.batteryUsed.map(String.init) ?? "—", unit: "% used")
                StatTile(title: "Efficiency", value: p.efficiency(a.whPerMile), unit: p.efficiencyUnit, estimate: true)
                if let heart = a.heart {
                    StatTile(title: "Avg heart rate", value: "\(heart.average)", unit: "bpm")
                    StatTile(title: "Max heart rate", value: "\(heart.maximum)", unit: "bpm")
                }
            }
            .accessibilityIdentifier("rideStats")
            DisclosureGroup(isExpanded: $more) {
                VStack(alignment: .leading, spacing: 14) {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                        if let gps = a.gpsMiles { StatTile(title: "GPS distance", value: p.number(gps, digits: 2), unit: p.unit) }
                        if let moving = a.movingTime { StatTile(title: "Moving", value: clock(moving), unit: "") }
                        if let moving = a.movingMPH { StatTile(title: "Moving avg", value: p.number(moving), unit: p.speedUnit) }
                        StatTile(title: "Energy", value: a.energyWh.map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "—",
                                 unit: "Wh", estimate: true)
                        if let gain = a.elevationGain { StatTile(title: "Climb", value: p.elevation(gain), unit: "") }
                        if let loss = a.elevationLoss { StatTile(title: "Descent", value: p.elevation(loss), unit: "") }
                    }
                    EfficiencyPanel(analysis: a, prefs: p, typical: RideInsights.typicalWhPerMile(p.rides, like: ride))
                }
                .padding(.top, 10)
            } label: {
                Text("More").font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
            .tint(.white)
            .accessibilityIdentifier("moreStats")
            Text("\(ride.initial)% → \(ride.remaining)% of a \(Int(a.packWattHours)) Wh \(a.packReported ? "pack" : "pack (assumed)")")
                .font(.caption).foregroundStyle(Color.quiet)
            if let hardest = a.hardestSegment, metric == .energy, a.segments.count > 2 {
                Button {
                    selection = (hardest.startMeters + hardest.meters / 2) / RideAnalysis.metersPerMile * p.conversion
                } label: {
                    Label("Most energy at \(p.number(hardest.startMeters / RideAnalysis.metersPerMile)) \(p.unit)" +
                          (hardest.whPerMile.map { " · \(p.efficiency($0)) \(p.efficiencyUnit) Est." } ?? ""),
                          systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).foregroundStyle(Color.ember)
            }
        }
    }

    @ViewBuilder private func charts(_ a: RideAnalysis) -> some View {
        let point = highlighted(a)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Along the route").eyebrow()
                Spacer()
                if let point { Text(readout(point)).font(.caption.monospacedDigit()).foregroundStyle(.primary) }
            }
            .accessibilityElement(children: .combine)
            TraceChart(title: "Speed", unit: p.speedUnit, color: .ember, step: false, area: false,
                       values: a.trace.compactMap { t in t.mph.map { (t.miles * p.conversion, $0 * p.conversion) } },
                       xTitle: "Distance (\(p.unit))", selection: $selection)
                .accessibilityIdentifier("speedChart")
            TraceChart(title: "Battery", unit: "%", color: .mint, step: true, area: false,
                       values: a.trace.compactMap { t in t.battery.map { (t.miles * p.conversion, Double($0)) } },
                       xTitle: "Distance (\(p.unit))", selection: $selection)
                .accessibilityIdentifier("batteryChart")
            if a.elevationGain != nil {
                TraceChart(title: "Elevation", unit: p.metric ? "m" : "ft", color: Color(red: 0.55, green: 0.7, blue: 1), step: false, area: true,
                           values: a.trace.compactMap { t in t.altitude.map { (t.miles * p.conversion, p.metric ? $0 : $0 * 3.28084) } },
                           xTitle: "Distance (\(p.unit))", selection: $selection)
                    .accessibilityIdentifier("elevationChart")
            }
        }
        .panel()
    }

    @ViewBuilder private func actions(_ loaded: Loaded) -> some View {
        let route = loaded.analysis.hasRoute ? loaded.route : nil
        let deletable = !demo && (loaded.route != nil || loaded.corrupt)
        if route != nil || deletable {
            VStack(spacing: 0) {
                if let route {
                    ShareLink(item: GPXFile(route: route, name: gpxName),
                              preview: SharePreview(gpxName, image: Image(systemName: "map"))) {
                        row("Export GPX", systemImage: "square.and.arrow.up")
                    }
                }
                if route != nil && deletable { Divider() }
                if deletable {
                    Button(role: .destructive) { confirmDelete = true } label: {
                        row("Delete route", systemImage: "trash").foregroundStyle(.red)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16).padding(.vertical, 4)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private func row(_ title: String, systemImage: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .frame(minHeight: 48).contentShape(Rectangle())
    }

    // MARK: Helpers

    private var gpxName: String {
        "Coast ride " + ride.start.formatted(.iso8601.year().month().day())
    }

    private func clock(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private func highlighted(_ a: RideAnalysis) -> TracePoint? {
        guard let selection, !a.trace.isEmpty else { return nil }
        let miles = selection / p.conversion
        return a.trace.min { abs($0.miles - miles) < abs($1.miles - miles) }
    }

    private func readout(_ point: TracePoint) -> String {
        var parts = ["\(p.number(point.miles, digits: 2)) \(p.unit)"]
        if let mph = point.mph { parts.append("\(p.number(mph)) \(p.speedUnit)") }
        if let battery = point.battery { parts.append("\(battery)%") }
        if let altitude = point.altitude { parts.append(p.elevation(altitude)) }
        return parts.joined(separator: " · ")
    }
}

struct StatTile: View {
    let title: String
    let value: String
    let unit: String
    var estimate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(title)
                if estimate {
                    Text("Est.").font(.caption2.bold()).padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.white.opacity(0.1), in: Capsule())
                }
            }
            .font(.caption.weight(.medium)).foregroundStyle(Color.quiet)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value).font(.system(.title3, design: .rounded).weight(.bold)).monospacedDigit()
                if !unit.isEmpty { Text(unit).font(.caption2.weight(.medium)).foregroundStyle(Color.quiet) }
            }
            .lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(estimate ? "\(title), estimated" : title)
        .accessibilityValue(value == "—" ? "Unavailable" : "\(value) \(unit)")
    }
}

/// A line chart against distance. Dragging selects a distance shared with the map.
struct TraceChart: View {
    let title: String
    let unit: String
    let color: Color
    let step: Bool
    let area: Bool
    let values: [(Double, Double)]
    let xTitle: String
    @Binding var selection: Double?
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 110

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(title) · \(unit)").font(.caption.weight(.semibold)).foregroundStyle(Color.quiet)
            if values.count < 2 {
                Text("No data").font(.caption).foregroundStyle(.secondary).frame(height: 40)
            } else {
                Chart {
                    ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                        if area {
                            AreaMark(x: .value(xTitle, value.0), yStart: .value(title, lowest),
                                     yEnd: .value(title, value.1))
                                .foregroundStyle(color.opacity(0.18))
                        }
                        LineMark(x: .value(xTitle, value.0), y: .value(title, value.1))
                            .interpolationMethod(step ? .stepEnd : .monotone)
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                    if let selection {
                        RuleMark(x: .value(xTitle, selection)).foregroundStyle(.white.opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: 1))
                    }
                }
                .chartYScale(domain: lowest...highest)
                .chartXSelection(value: $selection)
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
                .frame(height: height)
                .accessibilityChartDescriptor(TraceDescriptor(title: title, unit: unit, xTitle: xTitle, values: values))
            }
        }
    }

    private var lowest: Double {
        let low = values.map(\.1).min() ?? 0
        return title == "Battery" ? max(0, low - 2) : (area ? low - 3 : min(0, low))
    }
    private var highest: Double {
        let high = values.map(\.1).max() ?? 1
        return max(lowest + 1, title == "Battery" ? min(100, high + 2) : high * 1.08)
    }
}

/// Audio graph and VoiceOver chart summary.
struct TraceDescriptor: AXChartDescriptorRepresentable {
    let title: String
    let unit: String
    let xTitle: String
    let values: [(Double, Double)]

    func makeChartDescriptor() -> AXChartDescriptor {
        let xs = values.map(\.0), ys = values.map(\.1)
        let xRange = (xs.min() ?? 0)...max((xs.min() ?? 0) + 0.01, xs.max() ?? 1)
        let yRange = (ys.min() ?? 0)...max((ys.min() ?? 0) + 1, ys.max() ?? 1)
        let x = AXNumericDataAxisDescriptor(title: xTitle, range: xRange, gridlinePositions: []) {
            $0.formatted(.number.precision(.fractionLength(2)))
        }
        let y = AXNumericDataAxisDescriptor(title: "\(title) (\(unit))", range: yRange, gridlinePositions: []) {
            "\($0.formatted(.number.precision(.fractionLength(0)))) \(unit)"
        }
        let series = AXDataSeriesDescriptor(name: title, isContinuous: true,
                                            dataPoints: values.map { AXDataPoint(x: $0.0, y: $0.1) })
        return AXChartDescriptor(title: "\(title) along the route", summary: nil, xAxis: x, yAxis: y,
                                 additionalAxes: [], series: [series])
    }
}
