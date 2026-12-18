import MapKit
import SwiftUI

/// The step list for a trip that mixes skating and transit, in the spirit of Maps: the current step on
/// top, the whole trip below. Steps move on from location, with a button for each step as the fallback.
struct TripGuideView: View {
    let guide: TripGuide
    let session: BoardSession
    let close: () -> Void
    @State private var confirmEnd = false
    @Environment(TripSession.self) private var trips
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    private var prefs: Preferences { session.prefs }
    private var refreshes: Bool { guide.state == .active && scene == .active && guide.hasLiveSource && guide.ridesAhead }
    /// The map and turn banner, while a street leg has its accepted route.
    private var follows: Bool { guide.state == .active && guide.leg.kind != .ride && trips.followed != nil }

    #if DEBUG
    static let noLocation = ProcessInfo.processInfo.arguments.contains("-trip-no-location")
    #else
    static let noLocation = false
    #endif

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
            VStack(spacing: 0) {
                if follows {
                    FollowPanel(trips: trips, metric: prefs.metric).frame(maxHeight: .infinity)
                }
                TimelineView(.periodic(from: .now, by: 10)) { _ in
                    let now = guide.now
                    ScrollView {
                        VStack(alignment: .leading, spacing: 22) {
                            switch guide.state {
                            case .arrived: arrived(now)
                            case .ended: ended(now)
                            case .active: current(now)
                            }
                            steps(now)
                            if guide.canSwitch { alternatives(now) }
                            footer
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                }
                // The map never takes the current step and its buttons (Release20-Screens C1).
                .frame(height: follows ? Self.stepsHeight(proxy.size.height, large: typeSize.isAccessibilitySize) : nil)
            }
            }
            .background(Color.road.ignoresSafeArea())
            .navigationTitle("To \(guide.destination)").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Wait for a ride start in flight, so it can't record after the trip view is gone.
                    if guide.state == .active { Button("End") { confirmEnd = true }.disabled(guide.starting).accessibilityIdentifier("endTrip") }
                    else { Button("Done") { trips.close(); close() }.disabled(guide.starting) }
                }
                ToolbarItem(placement: .primaryAction) {
                    if guide.state == .active { navigatorButton }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task(id: refreshes) {
            // The plan's times are fresh when the trip starts, so wait before the first refresh.
            while refreshes, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(guide.refreshDelay))
                guard refreshes, !Task.isCancelled else { return }
                await guide.refresh()
            }
        }
        .sensoryFeedback(.selection, trigger: guide.index)
        // Steps that move on by location, with the phone in a pocket, are spoken too.
        .onChange(of: guide.index) { if guide.state == .active { AccessibilityNotification.Announcement(Self.stepAnnouncement(guide)).post() } }
        // A failed handoff to Maps is heard wherever it shows: banner, step card or missed-connection card.
        .onChange(of: trips.problem) { _, problem in if let problem { AccessibilityNotification.Announcement(problem).post() } }
        // The trip session gives the arrival and Trip ended haptics, on screen or not (S22).
        // The Watch couldn't start its workout after Start: said once, as the line appears.
        .onChange(of: trips.watchNote) { _, note in if let note { AccessibilityNotification.Announcement(note).post() } }
        .onChange(of: trips.ending) { _, ending in
            if let ending { AccessibilityNotification.Announcement("Trip ended. \(ending.reason.text).").post() }
        }
        .confirmationDialog("End this trip?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End trip", role: .destructive) { trips.close(); close() }
        } message: {
            Text(guide.recording ? "Your ride keeps recording. Stop it on the Board tab." : "Guidance stops. Nothing else changes.")
        }
    }

    /// One tap either way, mid-leg. Neither touches the recording or the accepted route.
    @ViewBuilder private var navigatorButton: some View {
        if trips.external {
            Button("Follow in Coast") { trips.followInCoast() }.accessibilityIdentifier("followInCoast")
        } else {
            Button {
                let opener = SystemMapsOpener()
                let app: Navigator = trips.preferred == .google && opener.hasGoogle ? .google : .apple
                Task { await trips.handOff(to: app, opener: opener) }
            } label: { Image(systemName: "arrow.triangle.turn.up.right.diamond.fill") }
                .accessibilityLabel(trips.preferred == .google ? "Open in Google Maps" : "Open in Maps")
                .accessibilityIdentifier("openInMaps")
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
                    Text([ride.stopCount, "about \(Int(ride.minutes.rounded())) min"].compactMap { $0 }.joined(separator: ", "))
                        .foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
            } else {
                Text(remaining(leg, now)).font(.headline).monospacedDigit().foregroundStyle(Color.quiet)
            }
            if let next = guide.nextRide, leg.kind != .ride, let board = guide.board(for: next, now: now), let ride = guide.legs[next].ride {
                countdown(ride, board, reaching: guide.reaching(next, now: now), now: now)
            }
            let missed = guide.missed(now: now)
            if let missed { missedConnection(missed) }
            rideStatus
            if let problem = Self.stepProblem(trips, follows: follows, missed: missed != nil) {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("tripProblem")
            }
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
                Text(Self.departures(board, ride: ride, now: now) ?? "No live times").font(.headline).monospacedDigit()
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

    /// One tap to Apple Maps for the rest of the trip, the same handoff as any leg's. Guidance stays here, "Follow in
    /// Coast" brings the turns back, and a recording ride keeps going.
    private func missedConnection(_ ride: TransitRide) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(Self.missedText(ride, aim: guide.aim), systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await trips.recoverMissed(opener: SystemMapsOpener()) }
            } label: {
                Label("Open in Maps", systemImage: "map.fill").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(PressStyle()).accessibilityIdentifier("tripRecover")
            .accessibilityHint("Shows routes from \(ride.from.name) to \(guide.destination) in Apple Maps")
            if let problem = trips.problem { Text(problem).font(.footnote).foregroundStyle(Color.quiet) }
        }
        .accessibilityIdentifier("tripMissed")
        // It appears mid-trip, so VoiceOver hears it without having to find it.
        .onAppear { AccessibilityNotification.Announcement(Self.missedText(ride, aim: guide.aim)).post() }
    }

    /// "The 3:05 PM L has left."
    static func missedText(_ ride: TransitRide, aim: TripGuide.Aim?) -> String {
        let time = aim.map { " " + $0.departs.formatted(date: .omitted, time: .shortened) } ?? ""
        return "The\(time) \(ride.line) has left."
    }

    /// A failed handoff to Maps, in the step card when neither the turn banner nor the missed-connection card says it
    /// (Release20-Screens M1).
    static func stepProblem(_ trips: TripSession, follows: Bool, missed: Bool) -> String? {
        follows || missed ? nil : trips.problem
    }

    /// The step list's share of the screen while the map shows: 42%, at least 260 pt; 55% at accessibility sizes.
    static func stepsHeight(_ height: CGFloat, large: Bool) -> CGFloat {
        large ? height * 0.55 : max(260, height * 0.42)
    }

    static func stepAnnouncement(_ guide: TripGuide) -> String {
        "Step \(guide.index + 1) of \(guide.legs.count). \(guide.leg.title)"
    }

    /// "Next in 2, 9, 15 min" live, or the timetable run while it can be caught. Nil when there is neither.
    static func departures(_ board: TripTiming.Board, ride: TransitRide, now: Date) -> String? {
        guard board.live else { return board.timetable.map { "Timetable: leaves \($0.formatted(date: .omitted, time: .shortened))" } }
        let minutes = board.departures.map { max(0, Int(($0.timeIntervalSince(now) / 60).rounded(.down))) }
        return "Next in " + minutes.map(String.init).joined(separator: ", ") + " min"
    }

    @ViewBuilder private var rideStatus: some View {
        if guide.recording {
            Label("Recording this leg", systemImage: "record.circle").font(.subheadline.weight(.semibold)).foregroundStyle(.red)
            // The Plan's own riding figure, so Skate's guided Start shows the arrival too (Release20-Plan M5).
            if let arrival = trips.arrival(riding: session.active) {
                Label("\(arrival.middle)% on arrival, ±\(arrival.margin)", systemImage: "battery.75percent")
                    .font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(arrival.reach.color)
                    .accessibilityIdentifier("tripArrival")
            }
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
            endRideButton
            if guide.offersSkate {
                Button { trips.startSkating() } label: {
                    Label("Start skating", systemImage: "skateboard.fill").font(.headline).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 50).background(Color.ember, in: Capsule())
                }.buttonStyle(PressStyle()).accessibilityHint("Starts recording a ride on the board")
            }
            Button { trips.next() } label: {
                Text(nextLabel(leg)).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                    .background(guide.offersSkate ? Color.surface : Color.white.opacity(0.12), in: Capsule())
            }.buttonStyle(PressStyle()).accessibilityIdentifier("tripNext")
        }
    }

    /// A station radius moved on with the phone locked and left the ride recording.
    @ViewBuilder private var endRideButton: some View {
        if guide.offersFinish {
            Button { trips.endRide() } label: {
                Label("End ride", systemImage: "stop.circle.fill").font(.headline).foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 50).background(Color.ember, in: Capsule())
            }.buttonStyle(PressStyle()).accessibilityIdentifier("tripEndRide").accessibilityHint("Finishes the ride on the board")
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
            endRideButton
            Button { trips.close(); close() } label: {
                Text(guide.starting ? "Starting ride…" : "Done").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 50).background(Color.ember, in: Capsule())
            }.buttonStyle(PressStyle()).disabled(guide.starting)
        }
        .padding(18).background(Color(white: 0.145), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    /// Ended on its own (S22): why, Resume for 10 min, and End ride if a ride still records.
    private func ended(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Trip ended", systemImage: "flag.slash.fill").font(.title2.bold())
            if let ending = trips.ending {
                Text(ending.reason.text + ".").foregroundStyle(Color.quiet).accessibilityIdentifier("tripEndReason")
            }
            endRideButton
            if trips.canResume, let ending = trips.ending {
                Button { trips.resumeEnded() } label: {
                    Text("Resume").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 50)
                        .background(Color.ember, in: Capsule())
                }
                .buttonStyle(PressStyle()).accessibilityIdentifier("tripResume")
                .accessibilityHint("Follows the trip again from here, until \(ending.until.formatted(date: .omitted, time: .shortened))")
            }
            Button { trips.close(); close() } label: {
                Text("Done").font(.headline).frame(maxWidth: .infinity, minHeight: 50).background(Color.white.opacity(0.12), in: Capsule())
            }.buttonStyle(PressStyle()).disabled(guide.starting)
        }
        .padding(18).background(Color(white: 0.145), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityIdentifier("tripEnded")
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
            var text = "Off at \(ride.to.name)" + (ride.stopCount.map { ", " + $0 } ?? "")
            if let board = guide.board(for: leg.id, now: now), let times = Self.departures(board, ride: ride, now: now) {
                text += ". " + times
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
                Button { trips.choose(other, routes: other.followRoutes) } label: {
                    HStack(spacing: 8) {
                        // Two ways can share lines and differ only in skating or walking to them.
                        Image(systemName: other.skateMiles > 0 ? "skateboard.fill" : "figure.walk").font(.footnote.weight(.bold))
                            .foregroundStyle(other.skateMiles > 0 ? Color.ember : .white)
                            .accessibilityLabel(other.skateMiles > 0 ? "Skate" : "Walk")
                        ForEach(Array(other.rides.enumerated()), id: \.offset) { _, ride in LineBadge(ride: ride, size: 22) }
                        if let first = TripTiming.plan(other, live: guide.live, now: now),
                           let times = Self.departures(first.board, ride: first.ride, now: now) {
                            Text(times)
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
            if guide.state == .active, let note = trips.watchNote {
                Label(note, systemImage: "applewatch").accessibilityIdentifier("tripWatchNote")
            }
            if guide.state == .active, let text = locationText {
                Text(text)
                if trips.location.state == .denied || trips.location.state == .approximate {
                    Button("Open Settings") { URL(string: UIApplication.openSettingsURLString).map { openURL($0) } }
                        .frame(minHeight: 44)
                }
            }
            if let footer = Self.timesFooter(guide.legs.compactMap(\.ride), live: guide.hasLiveSource) { Text(footer) }
        }
        .font(.footnote).foregroundStyle(Color.quiet)
    }

    /// The MTA credit, only on a trip with a train or bus. MTA terms: don't claim the data is timely, and say it may
    /// lag when it comes through a server.
    nonisolated static func timesFooter(_ rides: [TransitRide], live: Bool) -> String? {
        guard !rides.isEmpty else { return nil }
        let noun = !rides.isEmpty && rides.allSatisfy(\.bus) ? "Bus times" : rides.contains(where: \.bus) ? "Times" : "Train times"
        return live ? "\(noun) are MTA data passed on by Coast’s server and can lag behind." : "Times are from the MTA timetable, not live."
    }

    private var locationText: String? {
        if Self.noLocation { return "Tap the button at each step." }
        switch trips.location.state {
        case .denied: return "Location is off for Coast. Tap the button at each step."
        case .approximate: return follows ? "Precise Location is off. Turns need it." : "Precise Location is off. Tap the button at each step."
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
        guard let leave = first.leaveBy else {
            return times.map { "\($0) from \(first.ride.from.name)" } ?? "\(first.ride.line) from \(first.ride.from.name)"
        }
        let start = leave.timeIntervalSince(now) < 60 ? "Leave now" : "Leave by \(leave.formatted(date: .omitted, time: .shortened))"
        return [start, times].compactMap { $0 }.joined(separator: ". ")
    }
}
