import MapKit
import SwiftUI

extension StreetKind {
    var uiColor: UIColor {
        switch self {
        case .greenway: UIColor(red: 0.20, green: 0.80, blue: 0.40, alpha: 1)
        case .protected: UIColor(red: 0.25, green: 0.85, blue: 0.80, alpha: 1)
        case .painted: UIColor(red: 0.35, green: 0.60, blue: 1, alpha: 1)
        case .shared: UIColor(white: 0.65, alpha: 1)
        case .avoid: UIColor(red: 1, green: 0.30, blue: 0.35, alpha: 1)
        case .poor: UIColor(red: 1, green: 0.80, blue: 0.20, alpha: 1)
        }
    }
    /// Line weight and dashes carry the meaning too, so color isn’t the only cue.
    var width: CGFloat { self == .greenway || self == .protected ? 3 : self == .painted ? 2 : 1.5 }
    var dash: [NSNumber]? {
        switch self {
        case .shared: [2, 4]
        case .avoid: [6, 4]
        case .poor: [1, 5]
        default: nil
        }
    }
}

/// Official MTA line colors.
enum LineColor {
    static func ui(_ line: String) -> UIColor {
        func rgb(_ hex: Int) -> UIColor {
            UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
        }
        return switch line {
        case "1", "2", "3": rgb(0xEE352E)
        case "4", "5", "6": rgb(0x00933C)
        case "7": rgb(0xB933AD)
        case "A", "C", "E": rgb(0x2850AD)
        case "B", "D", "F", "M": rgb(0xFF6319)
        case "G": rgb(0x6CBE45)
        case "J", "Z": rgb(0x996633)
        case "L": rgb(0xA7A9AC)
        case "N", "Q", "R", "W": rgb(0xFCCC0A)
        case "S": rgb(0x808183)
        default: rgb(0x1D6FD0)
        }
    }
    static func text(_ line: String) -> Color { ["N", "Q", "R", "W", "L", "G"].contains(line) ? .black : .white }
}

/// MKMapView draws each street type as one MKMultiPolyline, which SwiftUI’s Map can’t do.
struct PlanMap: UIViewRepresentable {
    let streets: StreetMap?
    let showStreets: Bool
    let option: TripOption?
    let origin: PlanPlace?
    let destination: PlanPlace?
    /// Space covered by the panel.
    let bottom: CGFloat
    /// Changes when the rider asks to see the whole route again.
    let recenter: Int

    final class StreetOverlay: MKMultiPolyline { var kind = StreetKind.shared }
    final class RouteLine: MKPolyline { var casing = false; var style = TripPath.Style.skate; var approximate = false }
    final class Pin: MKPointAnnotation { var isDestination = false; var color = UIColor.white }
    /// Names a ride drawn straight through its stops, at the middle of the line.
    final class Approximate: MKPointAnnotation {}

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var hasStreets = false
        var paths: [TripPath] = []
        var places: [PlanPlace?] = []
        var bottom: CGFloat = 0
        var recenter = 0
        var area = MKMapRect.null
        private var drawing: Task<Void, Never>?

        func mapView(_ map: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
            if let street = overlay as? StreetOverlay {
                let renderer = MKMultiPolylineRenderer(multiPolyline: street)
                renderer.strokeColor = street.kind.uiColor.withAlphaComponent(0.75)
                renderer.lineWidth = street.kind.width
                renderer.lineDashPattern = street.kind.dash
                renderer.alpha = paths.isEmpty ? 1 : 0.35
                return renderer
            }
            guard let line = overlay as? RouteLine else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            let color: UIColor = switch line.style {
            case .skate: UIColor(Color.ember)
            case .walk: .white
            case .ride(let name): LineColor.ui(name)
            }
            renderer.strokeColor = line.casing ? UIColor(white: 0.04, alpha: 0.9) : color
            renderer.lineWidth = line.casing ? 10 : 6
            renderer.lineCap = .round
            renderer.lineJoin = .round
            if line.style == .walk, !line.casing { renderer.lineWidth = 4; renderer.lineDashPattern = [1, 9] }
            // Long dashes, unlike a walk's dots, for a ride whose real track isn't known.
            if line.approximate { renderer.lineDashPattern = [10, 8]; renderer.lineCap = .butt }
            renderer.strokeEnd = UIAccessibility.isReduceMotionEnabled ? 1 : 0
            return renderer
        }

        /// Draws the route from start to finish.
        func draw(_ map: MKMapView) {
            drawing?.cancel()
            guard !UIAccessibility.isReduceMotionEnabled else { return }
            drawing = Task { [weak map] in
                let start = ContinuousClock.now
                while !Task.isCancelled {
                    guard let map else { return }
                    let t = min(1, (ContinuousClock.now - start) / .milliseconds(700))
                    for line in map.overlays where line is RouteLine {
                        guard let renderer = map.renderer(for: line) as? MKPolylineRenderer else { continue }
                        renderer.strokeEnd = 1 - pow(1 - t, 3)
                        renderer.setNeedsDisplay()
                    }
                    if t >= 1 { return }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }

        func mapView(_ map: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            if let note = annotation as? Approximate {
                let view = map.dequeueReusableAnnotationView(withIdentifier: "approximate") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: note, reuseIdentifier: "approximate")
                view.annotation = note
                view.glyphImage = UIImage(systemName: "scribble")
                view.markerTintColor = UIColor(white: 0.3, alpha: 1)
                view.titleVisibility = .visible
                view.displayPriority = .defaultHigh
                return view
            }
            guard let pin = annotation as? Pin else { return nil }
            if pin.isDestination {
                let view = map.dequeueReusableAnnotationView(withIdentifier: "end") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: pin, reuseIdentifier: "end")
                view.annotation = pin
                view.glyphImage = UIImage(systemName: "flag.fill")
                view.markerTintColor = UIColor(Color.ember)
                view.animatesWhenAdded = !UIAccessibility.isReduceMotionEnabled
                view.displayPriority = .required
                return view
            }
            let view = map.dequeueReusableAnnotationView(withIdentifier: "dot") ?? MKAnnotationView(annotation: pin, reuseIdentifier: "dot")
            view.annotation = pin
            view.canShowCallout = true
            view.zPriority = .max
            view.image = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 18)).image { context in
                UIColor(white: 0.04, alpha: 1).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 18, height: 18))
                pin.color.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 2, y: 2, width: 14, height: 14))
                UIColor(white: 0.04, alpha: 1).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 6, y: 6, width: 6, height: 6))
            }
            return view
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.overrideUserInterfaceStyle = .dark
        let style = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        style.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = style
        map.isPitchEnabled = false
        map.showsCompass = false
        map.region = PlanSearch.region
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let state = context.coordinator
        let wanted = showStreets && streets != nil
        if wanted != state.hasStreets {
            state.hasStreets = wanted
            map.removeOverlays(map.overlays.filter { $0 is StreetOverlay })
            if wanted, let streets {
                for kind in StreetKind.allCases.reversed() {
                    let overlay = StreetOverlay((streets.lines[kind] ?? []).map { path in
                        MKPolyline(coordinates: path.map(\.coordinate), count: path.count)
                    })
                    overlay.kind = kind
                    map.insertOverlay(overlay, at: 0, level: .aboveRoads)
                }
            }
        }
        if bottom != state.bottom {
            state.bottom = bottom
            // Keeps Apple's logo and legal link above the panel.
            map.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: bottom, right: 0)
        }
        // New train times alone shouldn't redraw or move the map.
        let paths = option?.paths ?? []
        guard paths != state.paths || [origin, destination] != state.places else {
            if recenter != state.recenter { show(map, state) }
            return
        }
        state.paths = paths
        state.places = [origin, destination]
        for overlay in map.overlays where overlay is StreetOverlay { map.renderer(for: overlay)?.alpha = paths.isEmpty ? 1 : 0.35 }
        map.removeOverlays(map.overlays.filter { $0 is RouteLine })
        map.removeAnnotations(map.annotations)
        for casing in [true, false] {
            for path in paths where path.spots.count > 1 {
                let line = RouteLine(coordinates: path.spots.map(\.coordinate), count: path.spots.count)
                line.casing = casing
                line.style = path.style
                line.approximate = path.approximate
                map.addOverlay(line, level: .aboveLabels)
            }
        }
        for path in paths where path.approximate && path.spots.count > 1 {
            let note = Approximate()
            note.title = PlanStep.approximate
            note.coordinate = path.spots[path.spots.count / 2].coordinate
            map.addAnnotation(note)
        }
        state.draw(map)
        func pin(_ name: String, _ spot: Spot, _ color: UIColor, end: Bool = false) {
            let pin = Pin()
            pin.title = name
            pin.coordinate = spot.coordinate
            pin.color = color
            pin.isDestination = end
            map.addAnnotation(pin)
        }
        if let origin { pin(origin.name, origin.spot, .white) }
        for ride in option?.draft.rides ?? [] {
            for stop in [ride.from, ride.to] { pin(stop.name, stop.spot, LineColor.ui(ride.line)) }
        }
        if let destination { pin(destination.name, destination.spot, .white, end: true) }
        let spots = [origin?.spot, destination?.spot].compactMap { $0 } + paths.flatMap(\.spots)
        guard !spots.isEmpty else { return }
        let area = spots.reduce(MKMapRect.null) { $0.union(MKMapRect(origin: MKMapPoint($1.coordinate), size: .init(width: 1, height: 1))) }
        let padded = area.insetBy(dx: min(0, area.width - 8000) / 2, dy: min(0, area.height - 8000) / 2)
        state.area = padded
        show(map, state)
    }

    private func show(_ map: MKMapView, _ state: Coordinator) {
        state.recenter = recenter
        guard !state.area.isNull else { return }
        map.setVisibleMapRect(state.area, edgePadding: .init(top: 90, left: 44, bottom: 24, right: 60),
                              animated: !UIAccessibility.isReduceMotionEnabled)
    }
}

extension Spot {
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}
