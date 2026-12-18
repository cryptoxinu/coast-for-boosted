import MapKit
import SwiftUI

/// The followed trip on the wrist: the leg, the next turn with its distance, the accepted line around
/// the rider and progress. Transit shows the line, the stop to get off at and stops left when known.
/// Nothing is planned on the Watch; everything comes from the phone.
struct NavigationPage: View {
    let nav: WatchNav
    let accent: Color
    let alwaysOn: Bool

    var body: some View {
        // Redrawn when the turn's distance ages, when the train's times expire and as they age.
        TimelineView(.explicit(nav.redraws)) { context in
            let fresh = nav.isFresh(at: context.date)
            let shown = nav.shown(at: context.date)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Label(nav.title, systemImage: legSymbol).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let transit = nav.shownTransit(at: context.date) { ride(transit, stopsLeft: shown.stopsLeft) } else { turn(shown) }
                    if let status = shown.status {
                        Text(status).font(.footnote).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("navStatus")
                    }
                    if fresh, !alwaysOn, nav.path.count > 1 { map }
                    if nav.transit == nil {
                        ProgressView(value: nav.progress).tint(accent).accessibilityLabel("Leg progress")
                            .accessibilityValue("\(Int(nav.progress * 100)) percent")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var legSymbol: String {
        switch nav.leg {
        case .skate: "skateboard.fill"
        case .walk: "figure.walk"
        case .transit: "tram.fill"
        }
    }

    private func turn(_ shown: WatchNav.Shown) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: shown.symbol).font(.system(size: 34, weight: .bold))
                    .foregroundStyle(alwaysOn || !shown.current ? .white : accent)
                    .accessibilityHidden(true)
                if let distance = shown.distance {
                    Text(distance).font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                        .minimumScaleFactor(0.6).lineLimit(1)
                }
            }
            Text(shown.text).font(.headline).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel([shown.distance, shown.text].compactMap { $0 }.joined(separator: ", "))
    }

    /// The action first ("Board", "Ride", "Exit"), then the line and where it goes, then the time with its source word,
    /// then stops left (S21). A phone from before S21 sends no action, so the line leads as before.
    private func ride(_ transit: WatchNav.Transit, stopsLeft: Int?) -> some View {
        let card = transit.card(stopsLeft: stopsLeft)
        return VStack(alignment: .leading, spacing: 4) {
            if let action = card.action { Text(action).font(.title3.bold()).foregroundStyle(accent) }
            HStack(spacing: 8) {
                Text(transit.line).font(.headline.bold()).foregroundStyle(.black)
                    .frame(minWidth: 30, minHeight: 30).padding(.horizontal, transit.line.count > 2 ? 6 : 0)
                    .background(accent, in: Capsule())
                Text(card.beside).font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(card.details.enumerated()), id: \.offset) { _, row in
                Text(row).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.spoken)
        .accessibilityIdentifier("navTransit")
    }

    private var map: some View {
        let line = nav.path.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
        let here = nav.position.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) } ?? line[0]
        return Map(position: .constant(.region(MKCoordinateRegion(center: here, latitudinalMeters: 450, longitudinalMeters: 450))),
                   interactionModes: []) {
            MapPolyline(coordinates: line).stroke(accent, lineWidth: 5)
            Annotation("You", coordinate: here) {
                Circle().fill(.white).frame(width: 10, height: 10).overlay(Circle().stroke(.blue, lineWidth: 3))
            }
        }
        .frame(height: 90)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
    }
}
