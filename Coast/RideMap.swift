import MapKit
import SwiftUI

enum RouteMetric: String, CaseIterable, Identifiable {
    case energy = "Energy", speed = "Speed", elevation = "Elevation", heartRate = "Heart rate"
    var id: String { rawValue }

    /// Heart rate is offered only for rides that have it on the route.
    static func available(_ analysis: RideAnalysis) -> [RouteMetric] {
        allCases.filter { $0 != .heartRate || analysis.heart?.mapped == true }
    }

    func value(_ segment: RouteSegment) -> Double? {
        switch self {
        case .energy: segment.meters >= 20 && !segment.boardGap ? segment.intensity : nil
        case .speed: segment.mph
        case .elevation: segment.altitude
        case .heartRate: segment.heartRate
        }
    }
}

/// Maps a metric onto a cool-to-hot ramp. Energy, speed and elevation trim the top and bottom 5%
/// so one GPS spike doesn't flatten the colors. Heart rate uses the ride's true lowest and highest
/// reading instead, so every peak marker's bpm lies inside the range the legend prints.
struct RouteScale {
    static let stops: [(Double, Double, Double)] = [
        (0.30, 0.62, 1.00), (0.33, 0.86, 0.72), (1.00, 0.84, 0.30), (1.00, 0.34, 0.14),
    ]
    static let gradient = Gradient(colors: stops.map { Color(red: $0.0, green: $0.1, blue: $0.2) })

    let low: Double
    let high: Double
    let metric: RouteMetric

    init(_ metric: RouteMetric, analysis: RideAnalysis) {
        if metric == .heartRate, let heart = analysis.heart {
            self.init(metric, low: Double(heart.minimum), high: Double(heart.maximum))
        } else {
            self.init(metric, segments: analysis.segments)
        }
    }

    private init(_ metric: RouteMetric, low: Double, high: Double) {
        self.metric = metric
        self.low = low
        self.high = high
    }

    init(_ metric: RouteMetric, segments: [RouteSegment]) {
        self.metric = metric
        let values = segments.compactMap(metric.value).sorted()
        guard !values.isEmpty else { low = 0; high = 0; return }
        low = values[Int(Double(values.count - 1) * 0.05)]
        high = values[Int(Double(values.count - 1) * 0.95)]
    }

    func fraction(_ value: Double) -> Double {
        guard high > low else { return 0.5 }
        return min(1, max(0, (value - low) / (high - low)))
    }

    func color(_ segment: RouteSegment) -> Color {
        guard let value = metric.value(segment) else { return .gray }
        return Self.color(at: fraction(value))
    }

    func color(_ value: Double) -> Color { Self.color(at: fraction(value)) }

    static func color(at fraction: Double) -> Color {
        let position = fraction * Double(stops.count - 1)
        let index = min(stops.count - 2, Int(position))
        let t = position - Double(index)
        let a = stops[index], b = stops[index + 1]
        return Color(red: a.0 + (b.0 - a.0) * t, green: a.1 + (b.1 - a.1) * t, blue: a.2 + (b.2 - a.2) * t)
    }
}

struct RouteMap: View {
    let analysis: RideAnalysis
    let metric: RouteMetric
    var highlight: CLLocationCoordinate2D?
    var showEvents = false
    var prefs = Preferences()
    @State private var position: MapCameraPosition = .automatic

    private var markers: [(RideEvent, CLLocationCoordinate2D)] {
        guard showEvents, let events = analysis.behavior?.events else { return [] }
        return events.filter { $0.kind != .stop }.compactMap { event in analysis.coordinate(at: event.start).map { (event, $0) } }
    }

    var body: some View {
        let scale = RouteScale(metric, analysis: analysis)
        Map(position: $position) {
            ForEach(analysis.segments) { segment in
                MapPolyline(coordinates: segment.coordinates)
                    .stroke(scale.color(segment), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            if let start = analysis.segments.first?.coordinates.first {
                Annotation("Start", coordinate: start) {
                    Circle().fill(.green).frame(width: 14, height: 14).overlay(Circle().stroke(.white, lineWidth: 2))
                }
            }
            if let finish = analysis.segments.last?.coordinates.last {
                Annotation("Finish", coordinate: finish) {
                    Image(systemName: "flag.checkered").font(.caption.bold()).padding(5)
                        .background(.black, in: Circle()).overlay(Circle().stroke(.white, lineWidth: 1.5))
                }
            }
            if metric == .energy {
                ForEach(analysis.stretches) { stretch in
                    Annotation(stretch.kind.rawValue, coordinate: stretch.coordinate, anchor: .bottom) {
                        Text(callout(stretch)).font(.caption2.bold()).padding(.horizontal, 7).padding(.vertical, 4)
                            .foregroundStyle(.black)
                            .background(stretch.kind == .highDrain ? RouteScale.color(at: 1) : RouteScale.color(at: 0),
                                        in: Capsule())
                    }
                    .annotationTitles(.hidden)
                }
            }
            if metric == .heartRate, let heart = analysis.heart {
                ForEach(Array(heart.peaks.enumerated()), id: \.offset) { _, peak in
                    if let coordinate = peak.coordinate {
                        Annotation("Heart rate peak, \(peak.bpm) bpm", coordinate: coordinate, anchor: .bottom) {
                            Label("\(peak.bpm)", systemImage: "heart.fill")
                                .font(.caption2.bold()).monospacedDigit()
                                .padding(.horizontal, 7).padding(.vertical, 4)
                                .foregroundStyle(.black)
                                .background(scale.color(Double(peak.bpm)), in: Capsule())
                                .overlay(Capsule().stroke(.white, lineWidth: 1))
                        }
                        .annotationTitles(.hidden)
                    }
                }
            }
            ForEach(markers, id: \.0.id) { event, coordinate in
                Annotation(event.kind.label, coordinate: coordinate) {
                    Image(systemName: event.kind.symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20).background(event.kind.tint, in: Circle())
                        .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
                }
                .annotationTitles(.hidden)
            }
            if let highlight {
                Annotation("Selected point", coordinate: highlight) {
                    Circle().fill(.white).frame(width: 16, height: 16).overlay(Circle().stroke(Color.ember, lineWidth: 4))
                }
                .annotationTitles(.hidden)
            }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .mapControls { MapCompass(); MapScaleView() }
        .accessibilityLabel("Route map")
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("rideMap")
    }
}

extension RouteMap {
    private var accessibilityValue: String {
        var parts: [String] = []
        if metric == .heartRate, let heart = analysis.heart {
            parts.append("Colored by heart rate, \(heart.minimum) to \(heart.maximum) bpm")
            if let peak = heart.peaks.first { parts.append("Peak of \(peak.bpm) bpm marked") }
        }
        if !markers.isEmpty { parts.append("\(markers.count) events marked") }
        return parts.joined(separator: ". ")
    }

    private func callout(_ stretch: RideAnalysis.Stretch) -> String {
        guard let whPerMile = stretch.whPerMile else { return stretch.kind.rawValue }
        return "\(stretch.kind.rawValue) · \(prefs.efficiency(whPerMile)) \(prefs.efficiencyUnit)"
    }
}

struct RouteLegend: View {
    let scale: RouteScale
    let prefs: Preferences

    var body: some View {
        HStack(spacing: 8) {
            Text(label(scale.low, low: true)).monospacedDigit()
            Capsule().fill(LinearGradient(gradient: RouteScale.gradient, startPoint: .leading, endPoint: .trailing))
                .frame(height: 6).frame(maxWidth: 140)
            Text(label(scale.high, low: false)).monospacedDigit()
        }
        .font(.caption2.weight(.medium)).foregroundStyle(Color.quiet)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Color scale")
        .accessibilityValue("\(label(scale.low, low: true)) to \(label(scale.high, low: false))")
    }

    private func label(_ value: Double, low: Bool) -> String {
        switch scale.metric {
        case .energy: low ? "Less" : "More"
        case .speed: "\(prefs.number(value, digits: 0)) \(prefs.speedUnit)"
        case .elevation: prefs.elevation(value)
        case .heartRate: "\(Int(value.rounded())) bpm"
        }
    }
}

extension Preferences {
    func elevation(_ meters: Double?) -> String {
        guard let meters else { return "—" }
        let value = metric ? meters : meters * 3.28084
        return value.formatted(.number.precision(.fractionLength(0))) + (metric ? " m" : " ft")
    }

    func efficiency(_ whPerMile: Double?) -> String {
        guard let whPerMile else { return "—" }
        return (whPerMile / conversion).formatted(.number.precision(.fractionLength(0)))
    }

    var efficiencyUnit: String { metric ? "Wh/km" : "Wh/mi" }
}

/// A small route image for the ride list. Generated once, then read from Caches.
struct RouteThumbnail: View {
    let ride: Ride
    let demo: Bool
    @State private var image: UIImage?
    @Environment(\.displayScale) private var displayScale
    static let side: CGFloat = 56

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.surface)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "map").foregroundStyle(Color.quiet)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
        .task(id: ride.id) {
            image = await RouteThumbnails.image(for: ride, demo: demo, side: Self.side, scale: displayScale)
        }
    }
}

@MainActor
enum RouteThumbnails {
    static func image(for ride: Ride, demo: Bool, side: CGFloat, scale: CGFloat,
                      store: RouteStore = .shared) async -> UIImage? {
        if !demo, let data = try? Data(contentsOf: store.thumbnailURL(for: ride.id)), let cached = UIImage(data: data) {
            return cached
        }
        let id = ride.id
        let route: RideRoute?
        if demo { route = DemoRoute.make(for: ride) }
        else { route = await Task.detached { () -> RideRoute? in (try? store.load(id)) ?? nil }.value }
        guard let route, route.points.count >= 2, !Task.isCancelled else { return nil }
        let coordinates = RouteGeometry.decimate(route.points.map(\.coordinate), limit: 300)
        let options = MKMapSnapshotter.Options()
        options.region = RouteGeometry.region(coordinates)
        options.size = CGSize(width: side, height: side)
        options.scale = scale
        options.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        options.pointOfInterestFilter = .excludingAll
        options.showsBuildings = false
        guard let snapshot = try? await MKMapSnapshotter(options: options).start() else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: options.size, format: format).image { context in
            snapshot.image.draw(at: .zero)
            let path = UIBezierPath()
            for (index, coordinate) in coordinates.enumerated() {
                let point = snapshot.point(for: coordinate)
                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            path.lineWidth = 2.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            UIColor(Color.ember).setStroke()
            path.stroke()
        }
        // The route may have been deleted while the snapshot rendered.
        if !demo, store.exists(id), let png = image.pngData() { try? store.saveThumbnail(png, for: id) }
        return image
    }
}

enum RouteGeometry {
    static func decimate(_ coordinates: [CLLocationCoordinate2D], limit: Int) -> [CLLocationCoordinate2D] {
        guard coordinates.count > limit, limit > 1 else { return coordinates }
        let stride = Double(coordinates.count - 1) / Double(limit - 1)
        return (0..<limit).map { coordinates[min(coordinates.count - 1, Int((Double($0) * stride).rounded()))] }
    }

    static func region(_ coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
        let lats = coordinates.map(\.latitude), lons = coordinates.map(\.longitude)
        let minLat = lats.min() ?? 0, maxLat = lats.max() ?? 0
        let minLon = lons.min() ?? 0, maxLon = lons.max() ?? 0
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max(0.003, (maxLat - minLat) * 1.35),
                                    longitudeDelta: max(0.003, (maxLon - minLon) * 1.35))
        return MKCoordinateRegion(center: center, span: span)
    }
}
