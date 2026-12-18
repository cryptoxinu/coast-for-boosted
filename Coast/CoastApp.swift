import SwiftUI

extension Color {
    static let ember = Color(red: 1, green: 0.404, blue: 0.114)
    static let road = Color(red: 0.048, green: 0.05, blue: 0.06)
    static let surface = Color(white: 0.108)
    static let quiet = Color(white: 0.7)
}

@main
struct CoastApp: App {
    @State private var session: BoardSession
    @State private var tab = 0
    @State private var watch: WatchSender
    @State private var link: CoastRoute?
    @State private var trips: TripSession
    /// Plan's model lives as long as the app, so a guided trip's promise is kept even when Plan was never opened.
    @State private var plan: PlanModel
    /// Settles Plan's promise from the rides and the trip, whatever tab shows.
    @State private var promises: PromiseKeeper

    /// WatchConnectivity is activated at launch, before any scene, because a watch request can
    /// launch Coast in the background. A request never writes a board setting.
    init() {
        let session = BoardSession()
        session.weather = StartWeather.Source()
        let watch = WatchSender()
        var autoStart = WatchAutoStart()
        /// Set below: it marks the trip's ride with the trip's workout choice.
        weak var guided: TripSession?
        session.onWatchPacket = { [weak session, weak watch] packet in
            guard let session, !session.demo else { return }
            // The trip's workout choice for its ride rides along, to both gates.
            var packet = packet
            guided?.stampRide(&packet)
            watch?.publish(packet)
            WidgetBridge.shared.update(session, packet)
            // Connecting can take longer than the watch's own request window.
            if session.rideRequest != nil { autoStart.watchRequestedStart(at: .now) }
            if autoStart.launches(for: packet, at: .now) { WatchWorkoutLauncher.launch() }
        }
        watch.onCommand = { [weak session] command in
            guard let session else { return .refused("Open Coast on iPhone") }
            // Launched by the watch, Coast has no scene to report that it's in the background.
            if UIApplication.shared.applicationState == .background { session.enteredBackground() }
            let reply = session.handleWatch(command)
            if command.kind == .startRide, reply.outcome == .starting { autoStart.watchRequestedStart(at: .now) }
            return reply
        }
        watch.onHeartRate = { [weak session] payload in session?.receiveHeartRate(payload) }
        session.migrateHeartRate()
        watch.start()
        let trips = Self.trips(watch: watch, session: session)
        trips.metric = { [weak session] in session?.prefs.metric ?? false }
        let plan = PlanModel(planner: .forLaunch)
        session.forgetsPlanLearning(in: plan)
        // Forget board also takes the trip out of the Watch's application context.
        let forgetPlan = session.onForget
        session.onForget = { [weak watch] board in
            forgetPlan?(board)
            watch?.forgetTrip()
        }
        trips.promises = plan
        trips.ranking = { [plan] in RerouteRanking(plan: plan) }
        trips.workouts = WatchTripWorkout()
        // Before boarding, Apple Maps' transit time is checked again (S21); only a tap opens it.
        trips.apple = TripAppleCheck.forLaunch
        trips.tracksTrips = session.tripWorkoutSetting
        // The Watch says whether the trip's workout runs or couldn't start.
        watch.onWorkoutAck = { [weak trips] ack in trips?.watchWorkout(ack) }
        guided = trips
        _plan = State(initialValue: plan)
        _promises = State(initialValue: PromiseKeeper(plan: plan, trips: trips, session: session))
        _session = State(initialValue: session)
        _watch = State(initialValue: watch)
        _trips = State(initialValue: trips)
    }

    @MainActor private static func trips(watch: WatchSender, session: BoardSession) -> TripSession {
        #if DEBUG
        if let sample = TripSample.session(ProcessInfo.processInfo.arguments, watch: watch) { return sample }
        #endif
        let location = TripLocation()
        location.lend(to: session.gps)
        location.onRunning = { [weak session] in session?.tripLocation(running: $0) }
        return TripSession(location: location, voice: TurnVoice(output: SystemSpeech()), activity: TripActivity(),
                           watch: watch, store: .shared)
    }

    /// The trip shows over every tab, so the Live Activity and a resumed trip open it wherever Coast was.
    private var tripCover: Binding<Bool> {
        Binding(get: { trips.guide != nil }, set: { if !$0 { trips.close() } })
    }

    private func publishWatch(_ packet: WatchPacket? = nil) {
        guard !session.demo else { return }
        session.onWatchPacket?(packet ?? session.watchPacket(at: .now))
    }
    @Environment(\.scenePhase) private var scene

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                NavigationStack { Dashboard(session: session, link: $link) }
                    .tabItem { Label("Board", systemImage: "gauge.with.dots.needle.50percent") }.tag(0)
                NavigationStack { RideList(session: session) }
                    .tabItem { Label("Rides", systemImage: "point.bottomleft.forward.to.point.topright.scurvepath") }.tag(1)
                NavigationStack { PlanView(session: session, model: plan) }
                    .tabItem { Label("Plan", systemImage: "map") }.tag(3)
                NavigationStack { Garage(session: session) }
                    .tabItem { Label("Garage", systemImage: "slider.horizontal.3") }.tag(2)
            }
            .preferredColorScheme(.dark)
            .tint(.ember)
            .environment(trips)
            .fullScreenCover(isPresented: tripCover) {
                if let guide = trips.guide {
                    TripGuideView(guide: guide, session: session) { trips.close() }.environment(trips)
                }
            }
            .alert(trips.resumable.map { "Resume your trip to \($0.destination)?" } ?? "",
                   isPresented: Binding(get: { trips.resumable != nil && trips.guide == nil }, set: { _ in })) {
                Button("Resume") { trips.resume(control: session, source: TripPlanner.forLaunch.live) }
                Button("End trip", role: .destructive) { trips.dropResumable() }
            }
            .task {
                publishWatch()
                trips.loadResumable()
                promises.start()
                #if DEBUG
                let args = ProcessInfo.processInfo.arguments
                #if targetEnvironment(simulator)
                if args.contains("-read-only-board"), session.state == .offline {
                    var board = Snapshot.demo
                    board.ingest(.modeCount, [5])
                    session.simulateConnection(board: board, id: UUID())
                }
                if args.contains("-changed-board"), session.state == .offline {
                    let id = UUID()
                    session.prefs.controllerRecords[id.uuidString] = ControllerRecord(.demo)
                    var board = Snapshot.demo
                    board.ingest(.modeCount, [5])
                    session.simulateConnection(board: board, id: id)
                }
                if args.contains("-charging-board"), session.state == .offline {
                    let id = UUID()
                    session.prefs.controllerRecords[id.uuidString] = ControllerRecord(.demo)
                    var board = Snapshot.demo
                    board.ingest(.charging, [1])
                    session.simulateConnection(board: board, id: id)
                }
                if args.contains("-lost-pairing") { session.simulateSavedBoard(UUID(), lostPairing: true) }
                if args.contains("-remembered-board") { session.simulateLooking() }
                if args.contains("-expired-board") { session.simulateFoundBoard() }
                #endif
                // `-demo-model 5` previews a Mini S, and so on for each model code.
                if let flag = args.firstIndex(of: "-demo-model"), args.indices.contains(flag + 1),
                   let model = Int(args[flag + 1]).flatMap(BoardModel.init(rawValue:)) {
                    session.preview(model: model)
                } else if args.contains("-demo") { session.preview() }
                if args.contains("-garage") { tab = 2 }
                if args.contains("-rides") { tab = 1 }
                if args.contains("-plan") { tab = 3 }
                if args.contains("-trip-sample") { TripSample.start(trips, control: session) }
                #endif
            }
            .onChange(of: scene, initial: true) { _, phase in
                switch phase {
                case .active:
                    session.becameActive()
                    trips.becameActive()
                    Task {
                        #if DEBUG
                        // Shows the warning without waiting for a schedule to get old.
                        if ProcessInfo.processInfo.arguments.contains("-schedule-late") {
                            await ScheduleStatus.shared.check(now: ScheduleWarning.day("20261230")!)
                            return
                        }
                        #endif
                        await ScheduleStatus.shared.check()
                    }
                    watch.start()
                    session.receiveHeartRate(nil)
                case .background:
                    session.enteredBackground()
                    trips.resignedActive()
                default:
                    session.resignedActive()
                    trips.resignedActive()
                }
            }
            .onChange(of: session.prefs.useGPS) { publishWatch() }
            .onChange(of: session.state) { publishWatch() }
            .onChange(of: session.needsClock) { publishWatch() }
            .onChange(of: session.prefs.watchLayout) { publishWatch() }
            .onChange(of: session.prefs.setup) { publishWatch() }
            .onChange(of: session.prefs.metric) { publishWatch() }
            // Offline edits reach the widget too: a deleted ride, the reserve or the board's title.
            .onChange(of: session.prefs.rides.map(\.id)) {
                publishWatch()
                // Heart rate that arrived before its ride was saved.
                session.receiveHeartRate(nil)
            }
            .onChange(of: session.prefs.reserve) { publishWatch() }
            .onChange(of: session.prefs.watchLayout.showsHeartRate) { _, shown in
                if !shown { session.forgetHeartRate() }
            }
            .onChange(of: session.prefs.boardName) { publishWatch() }
            .onOpenURL { url in
                guard let route = CoastRoute(url) else { return }
                // The trip activity opens the trip, which shows over any tab.
                guard route != .trip else { return }
                link = route
                tab = route == .rides ? 1 : 0
            }
            .sessionAlerts(session)
        }
    }
}

extension View {
    /// Alerts are kept for lost data and unconfirmed board changes. Notices appear inline, so
    /// VoiceOver hears them through an announcement.
    func sessionAlerts(_ session: BoardSession) -> some View {
        alert(session.message?.title ?? "", isPresented: Binding(get: { session.message != nil }, set: {
            if !$0 { session.message = nil }
        }), presenting: session.message) { _ in
            Button("OK") { session.message = nil }
        } message: { alert in
            if let text = alert.text { Text(text) }
        }
        .onChange(of: session.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }

    func panel() -> some View {
        self.padding(16).background(Color.surface, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.055)))
    }

    func primaryAction() -> some View {
        self.font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 56)
            .background(Color.ember, in: RoundedRectangle(cornerRadius: 18))
    }

    func eyebrow() -> some View {
        self.font(.caption2.bold()).tracking(1.7).textCase(.uppercase).foregroundStyle(Color.quiet)
    }
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 8) {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                var path = Path()
                for r in [0.42, 0.225] {
                    path.move(to: CGPoint(x: center.x + size.width * r * 0.7071, y: center.y + size.width * r * 0.7071))
                    path.addArc(center: center, radius: size.width * r, startAngle: .degrees(45),
                                endAngle: .degrees(315), clockwise: false)
                }
                path.move(to: center)
                path.addLine(to: CGPoint(x: size.width * 0.97, y: center.y))
                context.stroke(path, with: .color(.ember), style: StrokeStyle(lineWidth: 3.1, lineCap: .round))
            }.frame(width: 25, height: 25)
            Text("COAST").font(.system(size: 18, weight: .black, design: .rounded)).italic().tracking(2)
        }.accessibilityElement(children: .combine)
    }
}

struct Deck: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let setup: Setup
    @State private var underside: Bool

    init(setup: Setup, startUnderneath: Bool = false) {
        self.setup = setup
        #if DEBUG
        _underside = State(initialValue: startUnderneath || ProcessInfo.processInfo.arguments.contains("-underside"))
        #else
        _underside = State(initialValue: startUnderneath)
        #endif
    }

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { underside.toggle() }
        } label: {
            BoardArtwork(setup: setup, underside: underside)
                .id(underside).transition(.opacity)
                .shadow(color: .black.opacity(0.65), radius: 12, y: 13)
                .background(Ellipse().fill(Color.ember.opacity(0.18)).padding(20).blur(radius: 42))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption.bold()).frame(width: 34, height: 34)
                        .background(.white.opacity(0.09), in: Capsule())
                }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue("\(underside ? "Underside" : "Top"), \(setup.title)")
        .accessibilityLabel("Flip board")
    }
}

struct Metric: View {
    let title: String
    let amount: String
    let unit: String
    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(Color.quiet)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(amount).font(.system(.title2, design: .rounded).weight(.bold)).monospacedDigit()
                Text(unit).font(.caption2.weight(.medium)).foregroundStyle(Color.quiet)
            }.lineLimit(1).minimumScaleFactor(0.55)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }
}
