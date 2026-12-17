import CoreLocation
import Foundation

/// A ride's Watch heart rate lined up with its route by time. Nil when the ride has no usable
/// heart rate (no Watch workout, Health access denied, or too few readings), so the map layer,
/// stats and chart simply don't appear.
struct RideHeartRate: Sendable {
    /// A reading is placed on the route only when a GPS fix lies this close in time.
    static let alignment: TimeInterval = 15
    /// Heart rate lags effort, so the speed credited to a peak is the highest in this window before it.
    static let lag: TimeInterval = 30
    /// A second peak must be this far from the first and this far above the average.
    static let peakSpacing: TimeInterval = 180
    static let peakLift = 10

    struct Point: Identifiable, Sendable {
        let id: Int
        let time: Date
        /// Minutes since the ride started.
        let minutes: Double
        let bpm: Int
        /// Speed at the matched fix, calibrated mph.
        let mph: Double?
        let miles: Double?
        let coordinate: CLLocationCoordinate2D?
    }

    struct Peak: Sendable {
        let bpm: Int
        let minutes: Double
        /// The top speed in the half minute before the peak.
        let mph: Double?
        let miles: Double?
        let coordinate: CLLocationCoordinate2D?
    }

    let average: Int
    let maximum: Int
    let minimum: Int
    let points: [Point]
    /// The highest reading first, then at most one more distinct spike.
    let peaks: [Peak]

    /// Enough readings sit on the route to color it.
    var mapped: Bool { points.filter { $0.coordinate != nil }.count >= HeartRateTrace.minimumSamples }

    init?(trace: HeartRateTrace?, rideStart: Date, route: [RoutePoint], along: [Double]) {
        guard let trace, trace.isUsable, let average = trace.average, let maximum = trace.maximum else { return nil }
        let samples = trace.samples
        self.average = average
        self.maximum = maximum
        minimum = samples.map(\.bpm).min() ?? maximum
        let times = route.map(\.time)
        func speed(_ point: RoutePoint) -> Double? {
            point.boardMPH ?? point.gpsSpeed.map { $0 * RideAnalysis.mphPerMetersPerSecond }
        }
        points = samples.enumerated().map { offset, sample in
            let index = Self.nearest(sample.time, in: times)
            return Point(id: offset, time: sample.time, minutes: sample.time.timeIntervalSince(rideStart) / 60,
                         bpm: sample.bpm, mph: index.flatMap { speed(route[$0]) },
                         miles: index.map { along[$0] / RideAnalysis.metersPerMile },
                         coordinate: index.map { route[$0].coordinate })
        }
        var peaks: [Peak] = []
        for point in points.sorted(by: { $0.bpm > $1.bpm }) {
            if let first = peaks.first {
                guard peaks.count < 2, point.bpm >= average + Self.peakLift,
                      abs(point.minutes - first.minutes) * 60 >= Self.peakSpacing else { continue }
            }
            let window = point.time.addingTimeInterval(-Self.lag)...point.time.addingTimeInterval(5)
            let top = route.filter { window.contains($0.time) }.compactMap(speed).max()
            peaks.append(Peak(bpm: point.bpm, minutes: point.minutes, mph: top, miles: point.miles,
                              coordinate: point.coordinate))
            if peaks.count == 2 { break }
        }
        self.peaks = peaks
    }

    /// Index of the fix nearest `time`, within `alignment`.
    static func nearest(_ time: Date, in times: [Date]) -> Int? {
        guard !times.isEmpty else { return nil }
        var low = 0, high = times.count - 1
        while low < high {
            let mid = (low + high) / 2
            if times[mid] < time { low = mid + 1 } else { high = mid }
        }
        let best = [low - 1, low].filter(times.indices.contains).min {
            abs(times[$0].timeIntervalSince(time)) < abs(times[$1].timeIntervalSince(time))
        }
        guard let best, abs(times[best].timeIntervalSince(time)) <= alignment else { return nil }
        return best
    }

    /// One plain sentence about the highest reading.
    func insight(_ prefs: Preferences) -> String {
        guard let peak = peaks.first else { return "Average heart rate \(average) bpm." }
        var text = "Heart rate peaked at \(peak.bpm) bpm"
        if let mph = peak.mph, mph >= 1 { text += " right after \(prefs.number(mph, digits: 0)) \(prefs.speedUnit)" }
        if let miles = peak.miles {
            text += ", \(prefs.number(miles)) \(prefs.unit) in."
        } else {
            text += ", \(max(0, Int(peak.minutes.rounded()))) min in."
        }
        return text
    }

    /// Chart summary for VoiceOver and the audio graph.
    func summary(_ prefs: Preferences) -> String {
        "Average \(average) bpm, lowest \(minimum), highest \(maximum). " + insight(prefs)
    }
}
