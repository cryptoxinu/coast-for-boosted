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
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize

    private var prefs: Preferences { session.prefs }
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
        // Live times refresh in the trip session, on screen or not, until the rider gets off (S23).
        // Not while Maps has the rest of the trip: its way may not be Coast's legs.
        .sensoryFeedback(.selection, trigger: guide.index) { _, _ in !trips.restInMaps }
        // Steps that move on by location, with the phone in a pocket, are spoken too.
        .onChange(of: guide.index) {
            if guide.state == .active, !trips.restInMaps { AccessibilityNotification.Announcement(Self.stepAnnouncement(guide)).post() }
        }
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
            if trips.restInMaps {
                // Coast's own train times stopped with the handoff: none shown as if current.
                Text(trips.state.text).font(.headline).foregroundStyle(Color.quiet)
            } else if let ride = leg.ride {
                onBoard(leg, ride, now)
            } else {
                Text(remaining(leg, now)).font(.headline).monospacedDigit().foregroundStyle(Color.quiet)
            }
            if !trips.restInMaps, let next = guide.nextRide, let board = guide.board(for: next, now: now), let ride = guide.legs[next].ride {
                countdown(ride, board, reaching: guide.reaching(next, now: now), now: now)
            }
            let missed = guide.missedRun.flatMap { guide.legs[$0.leg].ride }
            if let missed { missedConnection(missed, now: now) }
            if let saves = trips.appleFaster { appleFaster(saves) }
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

    /// The train or bus the rider is on or waiting for: where to get off, and when it leaves or arrives, with the
    /// source of that time in words.
    private func onBoard(_ leg: TripLeg, _ ride: TransitRide, _ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let getOff = leg.getOff { Text(getOff).font(.headline).fixedSize(horizontal: false, vertical: true) }
            // Never a guess: only with the timetable's stop count and stops actually passed.
            if let stops = ride.stops, trips.stopsPassed > 0, case let left = max(0, stops - trips.stopsPassed) {
                Text("\(left) stop\(left == 1 ? "" : "s") left").foregroundStyle(Color.quiet)
            }
            if let run = guide.shownArrival(now: now) {
                let times = Self.rideTimes(run, now: now)
                Text(times.text).font(.subheadline).monospacedDigit().foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(times.spoken)
            } else {
                // The run it had was ruled out and none can be caught after it: no time to board by.
                Text("No times known").font(.subheadline).foregroundStyle(Color.quiet)
            }
        }
        // One element for VoiceOver, so the identifier sits on it: a child's is not exposed.
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tripOnBoard")
    }

    /// "Leaves 1:45 AM · scheduled" before the doors close, then "Arrive 2:15 AM · live, 2 min ago", or "Arrive about
    /// 2:15 AM · last seen 6 min ago" once the live time is too old to call live.
    static func rideTimes(_ run: RideDeparture, now: Date) -> (text: String, spoken: String) {
        if now < run.departs { return ("Leaves " + TripTiming.line(run, now: now), TripTiming.spoken(run, now: now)) }
        let time = run.arrives.formatted(date: .omitted, time: .shortened)
        if let age = TripTiming.age(run, now: now) {
            return ("Arrive about \(time) · last seen \(age) min ago", "Arrives about \(time), estimate last seen \(age) minutes ago")
        }
        switch TripTiming.shownSource(run, now: now) {
        case .live?:
            let age = run.fetched.map { now.timeIntervalSince($0) } ?? 0
            let aged = age >= TripTiming.showAgeAfter
            let words = aged ? "live · \(Int(age / 60)) min ago" : "live"
            return ("Arrive \(time) · \(words)", "Arrives \(time), live time" + (aged ? " from \(Int(age / 60)) minutes ago" : ""))
        case .liveBoarding?: return ("Arrive \(time) · arrival scheduled", "Arrives \(time), scheduled time")
        case .scheduled?, nil: return ("Arrive \(time) · scheduled", "Arrives \(time), scheduled time")
        }
    }

    private func countdown(_ ride: TransitRide, _ board: TripTiming.Board, reaching: Date, now: Date) -> some View {
        // At accessibility sizes the Live or Scheduled mark goes on its own line instead of splitting words.
        let large = typeSize.isAccessibilitySize
        let row = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return VStack(alignment: .leading, spacing: 6) {
            row {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    LineBadge(ride: ride, size: 24)
                    Text(Self.departures(board, ride: ride, now: now) ?? "No times known").font(.headline).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !large { Spacer(minLength: 0) }
                SourceMark(source: board.mark(now: now))
            }
            if board.departures.count > 1 {
                Text("Then " + board.departures.dropFirst().map { $0.departs.formatted(date: .omitted, time: .shortened) }.formatted(.list(type: .and)))
                    .font(.footnote).monospacedDigit().foregroundStyle(Color.quiet)
            }
            Text("You’ll reach the \(ride.bus ? "stop" : "platform") about \(reaching.formatted(date: .omitted, time: .shortened)).")
                .font(.footnote).foregroundStyle(Color.quiet)
        }
        .padding(12).background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.spokenCountdown(board, ride: ride, reaching: reaching, now: now))
        .accessibilityIdentifier("tripCountdown")
    }

    /// One tap to Apple Maps for the rest of the trip, the same handoff as any leg's. Guidance stays here, "Follow in
    /// Coast" brings the turns back, and a recording ride keeps going. With a next run within 30 min, it says when.
    private func missedConnection(_ ride: TransitRide, now: Date) -> some View {
        let text = Self.missedText(ride, aim: guide.missedRun, next: guide.nextRun, now: now)
        return VStack(alignment: .leading, spacing: 8) {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await trips.recoverMissed(opener: SystemMapsOpener()) }
            } label: {
                Label("Rest of trip in Apple Maps", systemImage: "map.fill").font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(PressStyle()).accessibilityIdentifier("tripRecover")
            .accessibilityHint("Shows routes from \(ride.from.name) to \(guide.destination) in Apple Maps")
            if let problem = trips.problem { Text(problem).font(.footnote).foregroundStyle(Color.quiet) }
        }
        .accessibilityIdentifier("tripMissed")
        // It appears mid-trip, so VoiceOver hears it without having to find it.
        .onAppear { AccessibilityNotification.Announcement(text).post() }
    }

    /// "The 3:05 PM L has left. Next L 3:17 PM · scheduled."
    static func missedText(_ ride: TransitRide, aim: TripGuide.Aim?, next: RideDeparture? = nil, now: Date = .now) -> String {
        let time = aim.map { " " + $0.departs.formatted(date: .omitted, time: .shortened) } ?? ""
        let then = next.map { " Next \(ride.line) \(TripTiming.line($0, now: now))." } ?? ""
        return "The\(time) \(ride.line) has left." + then
    }

    /// Before boarding, Apple Maps' transit time from here beats Coast's by 5 min or more: one tap, never automatic.
    private func appleFaster(_ minutes: Int) -> some View {
        Button {
            Task { await trips.openAppleTransit(opener: SystemMapsOpener()) }
        } label: {
            Label(Self.appleText(minutes), systemImage: "map.fill").font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).padding(.horizontal, 12)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(PressStyle()).accessibilityIdentifier("tripAppleFaster")
        .accessibilityHint("Opens Apple Maps with transit directions from here. Coast keeps the trip.")
    }

    /// Another way as VoiceOver reads it, in one element: "Walk, L train. L. Leaves 1:45 AM, live time, in 12 minutes.
    /// 32 minutes".
    static func otherWayLabel(_ option: TripOption, first: (ride: TransitRide, board: TripTiming.Board, leaveBy: Date?)?, now: Date) -> String {
        let lines = option.rides.map { $0.bus ? "\($0.line) bus" : "\($0.line) train" }
        let way = ([option.skateMiles > 0 ? "Skate" : "Walk"] + (lines.isEmpty ? [] : [lines.formatted(.list(type: .and))])).joined(separator: ", ")
        let times = first.map { spokenDepartures($0.board, ride: $0.ride, now: now) }
        return [way, times, "\(Int(option.minutes.rounded())) minutes"].compactMap { $0 }.joined(separator: ". ")
    }

    static func appleText(_ minutes: Int) -> String { "Apple Maps now \(minutes) min faster · Open in Maps" }

    /// A failed handoff to Maps, in the step card when neither the turn banner nor the missed-connection card says it.
    static func stepProblem(_ trips: TripSession, follows: Bool, missed: Bool) -> String? {
        follows || missed ? nil : trips.problem
    }

    /// The step list's share of the screen while the map shows: 42%, at least 260 pt; 55% at accessibility sizes.
    static func stepsHeight(_ height: CGFloat, large: Bool) -> CGFloat {
        large ? height * 0.55 : max(260, height * 0.42)
    }

    /// On a ride, the stop to get off at is said too: with the phone in a pocket, the title alone leaves it out.
    static func stepAnnouncement(_ guide: TripGuide) -> String {
        let step = "Step \(guide.index + 1) of \(guide.legs.count). \(guide.leg.title)"
        guard let ride = guide.leg.ride else { return step }
        return step + ". Get off at \(ride.to.name)" + (ride.stopCount.map { ", \($0)" } ?? "") + "."
    }

    /// "1:45 AM · live, in 6 min", or "1:45 AM · scheduled" from the timetable. Nil with neither: no frequency is made
    /// up from one wait.
    static func departures(_ board: TripTiming.Board, ride: TransitRide, now: Date) -> String? {
        board.departures.first.map { TripTiming.line($0, now: now) }
    }

    static func spokenDepartures(_ board: TripTiming.Board, ride: TransitRide, now: Date) -> String {
        guard let first = board.departures.first else { return "\(ride.line), no times known" }
        return "\(ride.line). " + TripTiming.spoken(first, now: now)
    }

    /// Everything the countdown card shows, for VoiceOver: the first time, the later runs and the platform time.
    static func spokenCountdown(_ board: TripTiming.Board, ride: TransitRide, reaching: Date, now: Date) -> String {
        let later = board.departures.dropFirst().map { $0.departs.formatted(date: .omitted, time: .shortened) }
        return [spokenDepartures(board, ride: ride, now: now),
                later.isEmpty ? nil : "Then " + later.formatted(.list(type: .and)),
                "You’ll reach the \(ride.bus ? "stop" : "platform") about \(reaching.formatted(date: .omitted, time: .shortened))."]
            .compactMap { $0 }.joined(separator: ". ")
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
                let first = TripTiming.plan(other, live: guide.live, now: now)
                // At accessibility sizes the lines, the first time with its source and the minutes stack, so none is cut
                // off.
                let large = typeSize.isAccessibilitySize
                let row = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 8))
                Button { trips.choose(other, routes: other.followRoutes) } label: {
                    row {
                        WrappingRow(spacing: 8) {
                            // Two ways can share lines and differ only in skating or walking to them.
                            Image(systemName: other.skateMiles > 0 ? "skateboard.fill" : "figure.walk").font(.footnote.weight(.bold))
                                .foregroundStyle(other.skateMiles > 0 ? Color.ember : .white)
                            ForEach(Array(other.rides.enumerated()), id: \.offset) { _, ride in LineBadge(ride: ride, size: 22) }
                        }
                        .fixedSize(horizontal: !large, vertical: true)
                        if let first, let times = Self.departures(first.board, ride: first.ride, now: now) {
                            Text(times).font(.footnote).foregroundStyle(Color.quiet).monospacedDigit()
                                .lineLimit(large ? nil : 1).fixedSize(horizontal: false, vertical: large)
                        }
                        if !large { Spacer(minLength: 4) }
                        Text("\(Int(other.minutes.rounded())) min").font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).frame(minHeight: 48)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressStyle())
                // One element: the way, its lines, the first time with its source and the minutes.
                .accessibilityLabel(Self.otherWayLabel(other, first: first, now: now))
                .accessibilityHint("Switches the trip to this way")
                .accessibilityIdentifier("tripOtherWay")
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

/// Live or Scheduled beside a time, from that time's own source. Nothing beside no time.
struct SourceMark: View {
    let source: TimeSource?

    var body: some View {
        switch source {
        case .live?, .liveBoarding?: LiveMark()
        case .scheduled?: ScheduledMark()
        case nil: EmptyView()
        }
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
                        Text(Self.text(first, now: now)).font(.subheadline.weight(.semibold)).monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    SourceMark(source: first.board.mark(now: now))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("tripDepartures")
            }
        }
    }

    /// "Leave by 1:38 AM (scheduled). 1:45 AM · scheduled", or "L from Bedford Av" with no runs.
    static func text(_ first: (ride: TransitRide, board: TripTiming.Board, leaveBy: Date?), now: Date) -> String {
        let times = TripGuideView.departures(first.board, ride: first.ride, now: now)
        guard let leave = first.leaveBy else {
            return times.map { "\($0) from \(first.ride.from.name)" } ?? "\(first.ride.line) from \(first.ride.from.name)"
        }
        return [TripTiming.leaveText(leave, for: first.board.departures.first, now: now), times].compactMap { $0 }.joined(separator: ". ")
    }
}
