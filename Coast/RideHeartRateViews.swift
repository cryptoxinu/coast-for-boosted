import Accessibility
import Charts
import SwiftUI

/// Heart rate over the ride, with speed underneath on the same time axis, so a spike can be
/// read against what the board was doing. Shown only for rides with Watch heart rate.
struct HeartRatePanel: View {
    let heart: RideHeartRate
    let prefs: Preferences
    @State private var selection: Double?
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 110

    private static let heartColor = Color(red: 1, green: 0.33, blue: 0.38)

    private var speeds: [(Double, Double)] {
        heart.points.compactMap { point in point.mph.map { (point.minutes, $0 * prefs.conversion) } }
    }

    private var domain: ClosedRange<Double> {
        let minutes = heart.points.map(\.minutes)
        let low = minutes.min() ?? 0
        return low...max(low + 1, minutes.max() ?? 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Heart rate").eyebrow()
                Spacer()
                if let point = selected { Text(readout(point)).font(.caption.monospacedDigit()) }
            }
            .accessibilityElement(children: .combine)
            Label(heart.insight(prefs), systemImage: "heart.fill")
                .font(.subheadline.weight(.semibold))
                .labelStyle(InsightLabelStyle(tint: Self.heartColor))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("heartRateInsight")
            heartChart
            if speeds.count >= 2 { speedChart }
        }
        .panel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("heartRatePanel")
    }

    private var heartChart: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Heart rate · bpm").font(.caption.weight(.semibold)).foregroundStyle(Color.quiet)
            Chart {
                ForEach(heart.points) { point in
                    LineMark(x: .value("Minutes", point.minutes), y: .value("Heart rate", point.bpm))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(Self.heartColor)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                RuleMark(y: .value("Average", heart.average))
                    .foregroundStyle(.white.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .top, alignment: .leading) {
                        Text("Avg \(heart.average)").font(.caption2).foregroundStyle(Color.quiet)
                    }
                ForEach(Array(heart.peaks.enumerated()), id: \.offset) { _, peak in
                    PointMark(x: .value("Minutes", peak.minutes), y: .value("Heart rate", peak.bpm))
                        .symbol(.diamond)
                        .foregroundStyle(.white)
                        .annotation(position: .top) {
                            Text("\(peak.bpm)").font(.caption2.bold()).monospacedDigit()
                        }
                }
                if let selection { RuleMark(x: .value("Minutes", selection)).foregroundStyle(.white.opacity(0.6)) }
            }
            .chartXScale(domain: domain)
            .chartYScale(domain: max(0, heart.minimum - 8)...(heart.maximum + 12))
            .chartXSelection(value: $selection)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: height)
            .accessibilityChartDescriptor(HeartRateDescriptor(heart: heart, prefs: prefs))
            .accessibilityIdentifier("heartRateChart")
        }
    }

    private var speedChart: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Speed · \(prefs.speedUnit)").font(.caption.weight(.semibold)).foregroundStyle(Color.quiet)
            Chart {
                ForEach(Array(speeds.enumerated()), id: \.offset) { _, value in
                    AreaMark(x: .value("Minutes", value.0), y: .value("Speed", value.1))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(Color.ember.opacity(0.35))
                    LineMark(x: .value("Minutes", value.0), y: .value("Speed", value.1))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(Color.ember)
                }
                if let selection { RuleMark(x: .value("Minutes", selection)).foregroundStyle(.white.opacity(0.6)) }
            }
            .chartXScale(domain: domain)
            .chartXSelection(value: $selection)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine()
                    AxisValueLabel { if let minutes = value.as(Double.self) { Text("\(Int(minutes)) min") } }
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: height * 0.7)
            .accessibilityChartDescriptor(TraceDescriptor(title: "Speed", unit: prefs.speedUnit,
                                                          xTitle: "Minutes", values: speeds))
            .accessibilityIdentifier("heartRateSpeedChart")
        }
    }

    private var selected: RideHeartRate.Point? {
        guard let selection else { return nil }
        return heart.points.min { abs($0.minutes - selection) < abs($1.minutes - selection) }
    }

    private func readout(_ point: RideHeartRate.Point) -> String {
        var parts = ["\(Int(point.minutes)) min", "\(point.bpm) bpm"]
        if let mph = point.mph { parts.append("\(prefs.number(mph)) \(prefs.speedUnit)") }
        return parts.joined(separator: " · ")
    }
}

private struct InsightLabelStyle: LabelStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.foregroundStyle(tint).accessibilityHidden(true)
            configuration.title
        }
    }
}

/// Audio graph and VoiceOver summary for heart rate against time. The speed chart below has its own.
struct HeartRateDescriptor: AXChartDescriptorRepresentable {
    let heart: RideHeartRate
    let prefs: Preferences

    func makeChartDescriptor() -> AXChartDescriptor {
        let minutes = heart.points.map(\.minutes)
        let low = minutes.min() ?? 0
        let x = AXNumericDataAxisDescriptor(title: "Minutes", range: low...max(low + 1, minutes.max() ?? 1),
                                            gridlinePositions: []) { "\(Int($0)) min" }
        let y = AXNumericDataAxisDescriptor(title: "Heart rate (bpm)",
                                            range: Double(heart.minimum)...Double(max(heart.minimum + 1, heart.maximum)),
                                            gridlinePositions: [Double(heart.average)]) { "\(Int($0)) bpm" }
        let series = AXDataSeriesDescriptor(name: "Heart rate", isContinuous: true,
                                            dataPoints: heart.points.map { AXDataPoint(x: $0.minutes, y: Double($0.bpm)) })
        return AXChartDescriptor(title: "Heart rate over the ride", summary: heart.summary(prefs), xAxis: x, yAxis: y,
                                 additionalAxes: [], series: [series])
    }
}
