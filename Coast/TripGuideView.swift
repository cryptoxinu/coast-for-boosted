import MapKit
import SwiftUI

/// The step list for a trip that mixes skating and transit, in the spirit of Maps: the current step on
/// top, the whole trip below. Steps move on from location, with a button for each step as the fallback.
struct TripGuideView: View {
    let guide: TripGuide
    let session: BoardSession
    let close: () -> Void
    @State private var locator = TripLocator()
    @State private var confirmEnd = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL

    private var prefs: Preferences { session.prefs }
    /// A recording ride already has GPS running. Follow it rather than start a second stream.
    private var usesRideGPS: Bool { session.gps.tracking && session.gps.keepsAppRunning }
    private var locates: Bool { guide.state == .active && scene == .active && !usesRideGPS && !Self.noLocation }
    private var refreshes: Bool { guide.state == .active && scene == .active && guide.hasLiveSource && guide.ridesAhead }

    #if DEBUG
    static let noLocation = ProcessInfo.processInfo.arguments.contains("-trip-no-location")
    #else
    static let noLocation = false
    #endif

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 10)) { _ in
                let now = guide.now
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if guide.state == .arrived { arrived(now) } else { current(now) }
                        steps(now)
                        if guide.canSwitch { alternatives(now) }
                        footer
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
            }
            .background(Color.road.ignoresSafeArea())
            .navigationTitle("To \(guide.destination)").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Wait for a ride start in flight, so it can't record after the trip view is gone.
                    if guide.state == .active { Button("End") { confirmEnd = true }.disabled(guide.starting).accessibilityIdentifier("endTrip") }
                    else { Button("Done") { close() }.disabled(guide.starting) }
                }
                ToolbarItem(placement: .primaryAction) {
                    if !guide.option.rides.isEmpty {
                        Button { TripMaps.openTransit(guide.option) } label: { Image(systemName: "tram.fill") }
                            .accessibilityLabel("Transit directions in Apple Maps")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { locator.onFix = { [guide] fix in guide.ingest(fix) } }
        .onChange(of: locates, initial: true) { _, on in if on { locator.start() } else { locator.stop() } }
        .onChange(of: session.gps.latest) { _, point in if usesRideGPS, let point { guide.ingest(TripFix(point)) } }
        .modifier(TripSessionSync(guide: guide, state: TripSessionSync.State(ride: session.active?.id, awaiting: session.awaitingMileage,
                                                                            connected: session.connected)))
        .task(id: refreshes) {
            // The plan's times are fresh when the trip starts, so wait before the first refresh.
            while refreshes, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(guide.refreshDelay))
                guard refreshes, !Task.isCancelled else { return }
                await guide.refresh()
            }
        }
        .onDisappear { locator.stop() }
        .sensoryFeedback(.selection, trigger: guide.index)
        // Steps that move on by location, with the phone in a pocket, are spoken too.
        .onChange(of: guide.index) { if guide.state == .active { AccessibilityNotification.Announcement(Self.stepAnnouncement(guide)).post() } }
        .sensoryFeedback(.success, trigger: guide.state == .arrived)
        .confirmationDialog("End this trip?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End trip", role: .destructive) { guide.end(); close() }
        } message: {
            Text(guide.recording ? "Your ride keeps recording. Stop it on the Board tab." : "Guidance stops. Nothing else changes.")
        }
    }

    // MARK: Current step

    private func current(_ now: Date) -> some View {
        let leg = guide.leg
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                LegIcon(leg: leg, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Step \(guide.index + 1) of \(guide.legs.count)").font(.caption.weight(.semibold)).foregroundStyle(Color.quiet)
                    Text(leg.title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                }
            }.accessibilityElement(children: .combine)
            if let ride = leg.ride {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Get off at \(ride.to.name)").font(.headline)
                    Text("\(ride.stops) stop\(ride.stops == 1 ? "" : "s"), about \(Int(ride.minutes.rounded())) min").foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
            } else {
                Text(remaining(leg, now)).font(.headline).monospacedDigit().foregroundStyle(Color.quiet)
            }
            if let next = guide.nextRide, leg.kind != .ride, let board = guide.board(for: next, now: now), let ride = guide.legs[next].ride {
                countdown(ride, board, reaching: guide.reaching(next, now: now), now: now)
            }
            rideStatus
            buttons(leg)
        }
        .padding(18)
        .background(Color(white: 0.145), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.ember.opacity(0.9), lineWidth: 1.5))
    }

    private func remaining(_ leg: TripLeg, _ now: Date) -> String {
        let minutes = TripTiming.minutesLeft(on: leg, fix: guide.fix, started: guide.legStarted, now: now)
        // Stairs come last, so the street part is what's left before them.
        let miles = leg.minutes > 0 ? leg.miles * min(3, max(0, minutes - leg.stairs) / leg.minutes) : leg.miles
        return "\(prefs.number(miles)) \(prefs.unit), about \(max(1, Int(minutes.rounded()))) min"
    }

    private func countdown(_ ride: TransitRide, _ board: TripTiming.Board, reaching: Date, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LineBadge(ride: ride, size: 24)
                Text(Self.departures(board, ride: ride, now: now)).font(.headline).monospacedDigit()
                Spacer(minLength: 0)
                if board.live { LiveMark() } else { ScheduledMark() }
            }
            Text("You’ll reach the \(ride.bus ? "stop" : "platform") about \(reaching.formatted(date: .omitted, time: .shortened)).")
                .font(.footnote).foregroundStyle(Color.quiet)
        }
        .padding(12).background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tripCountdown")
    }

    static func stepAnnouncement(_ guide: TripGuide) -> String {
        "Step \(guide.index + 1) of \(guide.legs.count). \(guide.leg.title)"
    }

    static func departures(_ board: TripTiming.Board, ride: TransitRide, now: Date) -> String {
        guard board.live else { return "About every \(board.every) min" }
        let minutes = board.departures.map { max(0, Int(($0.timeIntervalSince(now) / 60).rounded(.down))) }
        return "Next in " + minutes.map(String.init).joined(separator: ", ") + " min"
    }

    @ViewBuilder private var rideStatus: some View {
        if guide.recording {
            Label("Recording this leg", systemImage: "record.circle").font(.subheadline.weight(.semibold)).foregroundStyle(.red)
        } else if session.awaitingMileage {
            Label("Starting ride…", systemImage: "hourglass").font(.subheadline.weight(.semibold)).foregroundStyle(Color.quiet)
        }
        if let notice = guide.notice {
            Label(notice, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.yellow)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("tripNotice")
        }
    }

    private func buttons(_ leg: TripLeg) -> some View {
        VStack(spacing: 10) {
            if guide.offersSkate {
                Button { guide.startSkating() } label: {
                    Label("Start skating", systemImage: "skateboard.fill").font(.headline).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 50).background(Color.ember, in: Capsule())
                }.buttonStyle(PressStyle()).accessibilityHint("Starts recording a ride on the board")
            }
            Button { guide.next() } label: {
                Text(nextLabel(leg)).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                    .background(guide.offersSkate ? Color.surface : Color.white.opacity(0.12), in: Capsule())
            }.buttonStyle(PressStyle()).accessibilityIdentifier("tripNext")
        }
    }

    private func nextLabel(_ leg: TripLeg) -> String { Self.nextLabel(guide) }

    static func nextLabel(_ guide: TripGuide) -> String {
        if guide.isLast { return "I’ve arrived" }
        switch guide.leg.kind {
        case .ride: return guide.leg.ride?.bus == true ? "I’m off the bus" : "I’m off the train"
        case .skate, .walk:
            guard let ride = guide.legs[guide.index + 1].ride else { return "Next step" }
            return ride.bus ? "I’m at the stop" : "I’m at the station"
        }
    }

    private func arrived(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("You’ve arrived", systemImage: "checkmark.circle.fill").font(.title2.bold()).foregroundStyle(.mint)
            let minutes = Int(((guide.finishedAt ?? now).timeIntervalSince(guide.started) / 60).rounded())
            Text("\(minutes) min door to door" + (guide.rides.isEmpty ? "." : ", \(guide.rides.count) skate leg\(guide.rides.count == 1 ? "" : "s") in Rides."))
                .foregroundStyle(Color.quiet)
            Button { close() } label: {
                Text(guide.starting ? "Starting ride…" : "Done").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 50).background(Color.ember, in: Capsule())
            }.buttonStyle(PressStyle()).disabled(guide.starting)
        }
        .padding(18).background(Color(white: 0.145), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: Step list

    private func steps(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(guide.legs) { leg in
                let done = leg.id < guide.index || guide.state == .arrived
                let isCurrent = leg.id == guide.index && guide.state == .active
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        if done { Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(Color.quiet).frame(width: 28, height: 28) }
                        else { LegIcon(leg: leg, size: 28) }
                        if leg.id < guide.legs.count - 1 {
                            Capsule().fill(.white.opacity(0.15)).frame(width: 3).frame(minHeight: 14, maxHeight: .infinity).padding(.vertical, 3)
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        if let change = leg.change {
                            Text("Change at \(change)" + (leg.transfer >= 0.5 ? ", \(Int(leg.transfer.rounded())) min" : ""))
                                .font(.caption).foregroundStyle(Color.quiet)
                        }
                        Text(leg.title).font(.subheadline.weight(isCurrent ? .bold : .semibold))
                        Text(detail(leg, now)).font(.footnote).foregroundStyle(Color.quiet).monospacedDigit()
                    }
                    .padding(.top, 4).padding(.bottom, 14).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .opacity(done ? 0.55 : 1)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityValue(done ? "Done" : isCurrent ? "Current step" : "")
            }
        }
    }

    private func detail(_ leg: TripLeg, _ now: Date) -> String {
        switch leg.kind {
        case .ride:
            guard let ride = leg.ride else { return "" }
            var text = "Off at \(ride.to.name), \(ride.stops) stop\(ride.stops == 1 ? "" : "s")"
            if let board = guide.board(for: leg.id, now: now) {
                text += board.live ? ". " + Self.departures(board, ride: ride, now: now) : ". About every \(board.every) min, scheduled"
            }
            return text
        case .skate, .walk:
            return "\(prefs.number(leg.miles)) \(prefs.unit), \(max(1, Int((leg.minutes + leg.stairs).rounded()))) min"
        }
    }

    // MARK: Alternatives

    private func alternatives(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Other ways").font(.headline)
            ForEach(guide.alternatives) { other in
                Button { guide.choose(other) } label: {
                    HStack(spacing: 8) {
                        // Two ways can share lines and differ only in skating or walking to them.
                        Image(systemName: other.skateMiles > 0 ? "skateboard.fill" : "figure.walk").font(.footnote.weight(.bold))
                            .foregroundStyle(other.skateMiles > 0 ? Color.ember : .white)
                            .accessibilityLabel(other.skateMiles > 0 ? "Skate" : "Walk")
                        ForEach(Array(other.rides.enumerated()), id: \.offset) { _, ride in LineBadge(ride: ride, size: 22) }
                        if let first = TripTiming.plan(other, live: guide.live, now: now) {
                            Text(first.board.live ? Self.departures(first.board, ride: first.ride, now: now) : "About every \(first.board.every) min")
                                .font(.footnote).foregroundStyle(Color.quiet).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text("\(Int(other.minutes.rounded())) min").font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    .padding(12).frame(minHeight: 48)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                .accessibilityHint("Switches the trip to this way")
            }
        }
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if guide.state == .active, let text = locationText {
                Text(text)
                if locator.state == .denied || locator.state == .approximate {
                    Button("Open Settings") { URL(string: UIApplication.openSettingsURLString).map { openURL($0) } }
                        .frame(minHeight: 44)
                }
            }
            // MTA terms: don't claim the data is timely, and say it may lag when it comes through a server.
            Text(guide.hasLiveSource ? "\(timesNoun) are MTA data passed on by Coast’s server and can lag behind."
                                     : "Times are scheduled averages from the MTA timetable, not live.")
        }
        .font(.footnote).foregroundStyle(Color.quiet)
    }

    /// Bus, train or neutral wording for the times footer.
    private var timesNoun: String {
        let rides = guide.legs.compactMap(\.ride)
        if !rides.isEmpty, rides.allSatisfy(\.bus) { return "Bus times" }
        return rides.contains(where: \.bus) ? "Times" : "Train times"
    }

    private var locationText: String? {
        if usesRideGPS { return "Following your ride’s GPS." }
        if Self.noLocation { return "Tap the button at each step." }
        switch locator.state {
        case .denied: return "Location is off for Coast. Tap the button at each step."
        case .approximate: return "Precise Location is off. Tap the button at each step."
        case .finding: return "Finding your location…"
        case .on: return "Steps move on as you go. Underground, tap the button."
        case .off: return nil
        }
    }
}

private struct LegIcon: View {
    let leg: TripLeg
    let size: CGFloat

    var body: some View {
        if let ride = leg.ride {
            LineBadge(ride: ride, size: size)
        } else {
            Image(systemName: leg.skates ? "skateboard.fill" : "figure.walk")
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(leg.skates ? Color.ember : .white)
                .frame(width: size, height: size)
                .background(Color.surface, in: Circle())
                .accessibilityLabel(leg.skates ? "Skate" : "Walk")
        }
    }
}

struct ScheduledMark: View {
    var body: some View {
        Text("Scheduled").font(.caption2.weight(.bold)).foregroundStyle(Color.quiet)
            .padding(.horizontal, 6).padding(.vertical, 2).background(.white.opacity(0.08), in: Capsule())
    }
}

/// The next departures for the selected option, under the plan's headline.
struct TripDepartureLine: View {
    let option: TripOption
    let live: LiveTransit
    var clock: () -> Date = { .now }
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { _ in
            let now = clock()
            if let first = TripTiming.plan(option, live: live, now: now) {
                // At accessibility sizes the Live or Scheduled mark goes on its own line instead of splitting words.
                let row = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
                row {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        LineBadge(ride: first.ride, size: 22)
                        Text(text(first, now: now)).font(.subheadline.weight(.semibold)).monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    if first.board.live { LiveMark() } else { ScheduledMark() }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("tripDepartures")
            }
        }
    }

    private func text(_ first: (ride: TransitRide, board: TripTiming.Board, leaveBy: Date?), now: Date) -> String {
        let times = TripGuideView.departures(first.board, ride: first.ride, now: now)
        guard let leave = first.leaveBy else { return "\(times) from \(first.ride.from.name)" }
        let start = leave.timeIntervalSince(now) < 60 ? "Leave now" : "Leave by \(leave.formatted(date: .omitted, time: .shortened))"
        return "\(start). \(times)"
    }
}

/// Apple Maps has full NYC transit directions, so the transit part can open there.
enum TripMaps {
    static func item(_ name: String, _ spot: Spot) -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: spot.coordinate))
        item.name = name
        return item
    }

    /// From the first station to the last one, in transit mode.
    static func openTransit(_ option: TripOption) {
        guard let first = option.rides.first, let last = option.rides.last else { return }
        MKMapItem.openMaps(with: [item(first.from.name, first.from.spot), item(last.to.name, last.to.spot)],
                           launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeTransit])
    }
}

/// Reconciles the trip with the board session when the cover first appears and on every change after.
/// A ride start can land between `TripGuide.begin()` and the cover's first frame; the initial pass tags it.
struct TripSessionSync: ViewModifier {
    struct State: Equatable {
        let ride: UUID?
        let awaiting: Bool
        let connected: Bool
    }
    let guide: TripGuide
    let state: State

    func body(content: Content) -> some View {
        content.onChange(of: state, initial: true) { guide.sync() }
    }
}
