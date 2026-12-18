import MapKit
import SwiftUI

/// The top of the trip screen while Coast follows a street leg: the accepted line on the map, the rider's
/// dot from the trip's own fixes (no second location feed), the next turn and what to do off route.
struct FollowPanel: View {
    let trips: TripSession
    let metric: Bool
    @State private var camera = MapCameraPosition.automatic
    @State private var showsTurns = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var follower: RouteFollower? { trips.follower }
    private var here: Spot? { trips.guide?.fix?.spot }

    var body: some View {
        ZStack(alignment: .top) {
            map.ignoresSafeArea(edges: .horizontal)
            VStack(alignment: .leading, spacing: 8) {
                TurnBanner(state: trips.state, status: trips.status)
                if follower?.phase == .offRoute || trips.recovery.state != .idle { OffRouteCard(trips: trips, metric: metric) }
            }
            .padding(.horizontal, 12).padding(.top, 8)
        }
        .overlay(alignment: .bottom) { controls.padding(10) }
        .onChange(of: trips.guide?.fix?.time) { follow() }
        .onAppear { follow() }
        .sheet(isPresented: $showsTurns) { TurnList(trips: trips, metric: metric) }
    }

    // MARK: Map

    private var map: some View {
        Map(position: $camera) {
            if let route = trips.followed {
                let index = follower?.index ?? RouteIndex(route.path)
                let along = follower?.along ?? 0
                let ahead = index.slice(from: along, to: index.length)
                MapPolyline(coordinates: ahead.map(\.coordinate)).stroke(Color(white: 0.04).opacity(0.9), lineWidth: 11)
                MapPolyline(coordinates: ahead.map(\.coordinate))
                    .stroke(route.walking ? .white : Color.ember,
                            style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round, dash: route.walking ? [1, 9] : []))
                if along > 0 {
                    MapPolyline(coordinates: index.slice(from: 0, to: along).map(\.coordinate)).stroke(.gray.opacity(0.7), lineWidth: 5)
                }
                if let cue = follower?.next, cue.turn != .arrive {
                    Annotation(cue.turn.name, coordinate: index.spot(at: cue.along).coordinate) {
                        Image(systemName: cue.turn.symbol).font(.caption.bold()).foregroundStyle(.black)
                            .frame(width: 26, height: 26).background(Color.ember, in: Circle())
                    }
                }
                if let end = route.path.last {
                    Marker(trips.guide?.leg.endName ?? "", systemImage: "flag.fill", coordinate: end.coordinate).tint(Color.ember)
                }
            }
            if trips.recovery.state != .idle, trips.recovery.state != .loading, let here, let back = trips.rejoin {
                MapPolyline(coordinates: [here.coordinate, back.spot.coordinate])
                    .stroke(.yellow, style: StrokeStyle(lineWidth: 3, dash: [4, 6]))
            }
            if let here {
                Annotation("You", coordinate: here.coordinate) {
                    Circle().fill(.blue).frame(width: 16, height: 16).overlay(Circle().stroke(.white, lineWidth: 3)).shadow(radius: 3)
                }
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        .mapControls { MapCompass() }
        // The round buttons sit along the bottom. MapKit moves its logo and Legal link above them (Screens M6).
        .safeAreaPadding(.bottom, Self.controlsHeight)
        .accessibilityLabel("Map of your route")
    }

    /// Heading up, on the rider, until they pan. Recenter returns to it.
    private func follow() {
        guard !camera.positionedByUser, let center = here ?? trips.followed?.path.first else { return }
        var heading = 0.0
        if let follower {
            heading = follower.index.spot(at: follower.along).bearing(to: follower.index.spot(at: follower.along + 40))
        }
        let next = MapCameraPosition.camera(MapCamera(centerCoordinate: center.coordinate, distance: 900, heading: heading))
        if reduceMotion { camera = next } else { withAnimation(.easeInOut(duration: 0.6)) { camera = next } }
    }

    // MARK: Controls

    /// A 48 pt button with 10 pt around it, and room to spare.
    private static let controlsHeight: CGFloat = 68

    private var controls: some View {
        HStack(spacing: 10) {
            if camera.positionedByUser {
                round("location.fill", "Recenter") {
                    camera = .automatic
                    follow()
                }
            }
            round("list.bullet", "Turns") { showsTurns = true }
            round(trips.voice.on ? "speaker.wave.2.fill" : "speaker.slash.fill", trips.voice.on ? "Mute turns" : "Unmute turns") {
                trips.setVoice(!trips.voice.on)
            }
            .accessibilityIdentifier("muteTurns")
            Spacer(minLength: 0)
        }
    }

    private func round(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3.weight(.semibold)).foregroundStyle(.white)
                .frame(width: 48, height: 48).background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}

/// "In 200 ft" above Apple's instruction, with one status line when something is off.
struct TurnBanner: View {
    let state: TripAttributes.ContentState
    let status: String?

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: state.symbol).font(.system(size: 38, weight: .bold))
                .foregroundStyle(state.phase == .offRoute ? Color.yellow : Color.ember).frame(width: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let distance = state.distance {
                    Text(distance).font(.system(.title, design: .rounded).bold()).monospacedDigit()
                }
                Text(state.text).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if let status {
                    Text(status).font(.subheadline.weight(.medium)).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("followStatus")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(white: 0.09).opacity(0.94), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.08)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("turnBanner")
    }
}

/// Off route (S22): Coast finds a new route on its own. Until it has one, or when a drift is small, a request isn't
/// allowed yet or the trip's reroutes are used up, it points back to the route. No choices to make while skating.
struct OffRouteCard: View {
    let trips: TripSession
    let metric: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if trips.recovery.state == .loading {
                HStack(spacing: 10) { ProgressView(); Text("Rerouting…").font(.headline) }
            } else if let back = trips.rejoin {
                Label("\(TurnWords.distance(back.meters, metric: metric)) \(back.heading) to your route", systemImage: "arrow.triangle.merge")
                    .font(.headline).accessibilityIdentifier("backToRoute")
            }
            if case .failed(let text) = trips.recovery.state {
                Text(text).font(.subheadline).foregroundStyle(Color.quiet).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(white: 0.09).opacity(0.94), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("offRouteCard")
    }
}

/// Every Apple step of the accepted route in order, with the ones behind dimmed.
struct TurnList: View {
    let trips: TripSession
    let metric: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let follower = trips.follower {
                    ForEach(follower.cues, id: \.ordinal) { cue in
                        HStack(spacing: 12) {
                            Image(systemName: cue.turn.symbol).foregroundStyle(Color.ember).frame(width: 28).accessibilityHidden(true)
                            Text(cue.text)
                            Spacer()
                            if cue.along > follower.along {
                                Text(TurnWords.distance(cue.along - follower.along, metric: metric)).foregroundStyle(Color.quiet).monospacedDigit()
                            }
                        }
                        .opacity(cue.along > follower.along ? 1 : 0.45)
                        .accessibilityElement(children: .combine)
                    }
                }
                if let notices = trips.followed?.notices, !notices.isEmpty {
                    Section { ForEach(notices, id: \.self) { Text($0).font(.footnote) } }
                }
            }
            .navigationTitle("Turns").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }
}

/// How to navigate, when a trip starts: Coast keeps the accepted route, other apps choose their own.
/// The last pick is the highlighted one, and every choice stays one tap away.
struct NavigatorChooser: View {
    let preferred: Navigator
    let coast: String
    let maps: DirectionsHandoff?
    let google: DirectionsHandoff?
    let pick: (Navigator) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Scrolls when larger text makes the rows taller than the sheet.
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Navigate with").font(.headline).foregroundStyle(Color.quiet).padding(.bottom, 2).accessibilityAddTraits(.isHeader)
                row(.coast, "Follow in Coast", coast, icon: "location.north.line.fill").accessibilityIdentifier("followInCoast")
                if let maps { row(.apple, "Open in Maps", maps.note, icon: "map.fill").accessibilityIdentifier("openInMaps") }
                if let google { row(.google, "Google Maps", google.note, icon: "globe.americas.fill").accessibilityIdentifier("openInGoogle") }
            }
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(google == nil ? 270 : 360), .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private func row(_ navigator: Navigator, _ title: String, _ detail: String, icon: String) -> some View {
        let chosen = navigator == preferred
        return Button {
            dismiss()
            pick(navigator)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title3.weight(.semibold)).frame(width: 30).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(chosen ? .black.opacity(0.75) : Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(chosen ? .black : .white)
            .padding(14).frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(chosen ? Color.ember : Color.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// A planned trip waiting for the rider to pick who navigates.
struct TripStart: Identifiable {
    let guide: TripGuide
    let routes: [Int: FrozenRoute]
    /// Runs just before the trip starts: the plan's promise must exist before the guide claims a ride already
    /// recording, or that ride's leg binding is lost (Release20-Plan M1).
    var onStart: (() -> Void)?
    var id: UUID { guide.id }

    /// After the pick: the promise, then the trip, which may claim or start the first skate leg's ride.
    @MainActor func begin(in trips: TripSession, choosing navigator: Navigator, opener: any MapsOpening) async {
        onStart?()
        await trips.start(guide, routes: routes, choosing: navigator, opener: opener)
    }
}

extension View {
    /// Start shows the chooser. The trip opens once the sheet has gone, so its full-screen cover can show.
    func tripChooser(_ start: Binding<TripStart?>) -> some View { modifier(TripChooser(start: start)) }
}

private struct TripChooser: ViewModifier {
    @Binding var start: TripStart?
    @Environment(TripSession.self) private var trips
    @State private var picked: Navigator?
    @State private var chosen: TripStart?

    func body(content: Content) -> some View {
        content.sheet(item: $start, onDismiss: begin) { start in
            let choices = trips.choices(start.guide, routes: start.routes, opener: SystemMapsOpener())
            NavigatorChooser(preferred: choices.preferred, coast: choices.coast, maps: choices.maps, google: choices.google) { navigator in
                chosen = start
                picked = navigator
            }
        }
    }

    private func begin() {
        guard let chosen, let picked else { return }
        self.chosen = nil
        self.picked = nil
        Task { await chosen.begin(in: trips, choosing: picked, opener: SystemMapsOpener()) }
    }
}
