import MapKit
import SwiftUI

struct PlanView: View {
    let session: BoardSession
    /// Owned by the app, so a guided trip's promise is bound and closed whichever tab shows.
    let model: PlanModel
    @Environment(TripSession.self) private var trips
    @State private var starting: TripStart?
    @State private var query = ""
    @State private var choosingStart = false
    @State private var editingBattery = false
    @State private var showStreets = true
    @State private var showLegend = false
    @State private var searchProblem: String?
    @State private var expanded = false
    @State private var visible = false
    @State private var recenter = 0
    @State private var handoff = PlanHandoff(opener: PlanMaps.forLaunch)
    @GestureState private var drag: CGFloat = 0
    @FocusState private var searching: Bool
    @Namespace private var modeSpace
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var prefs: Preferences { session.prefs }
    private var boardKey: String? { session.demo ? "demo" : session.savedID?.uuidString }
    /// Trip checks belong to one real board. Demo rides never become checks.
    private var checkBoard: String? { PlanModel.checkBoard(session) }
    /// Without a saved board, a typed battery level still works.
    private var current: PlanRider {
        PlanRider(session, saved: model.savedCharge(boardKey ?? "none"), timing: model.timing(for: checkBoard))
    }
    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84) }
    private var isSearching: Bool { searching || !query.isEmpty }
    private var refreshing: Bool { Self.refreshes(visible: visible, active: scene == .active, plan: model.plan != nil, guiding: trips.guide != nil) }

    /// Plan fetches live times only while it is on screen with a plan, the app is in front, and no trip runs: a trip
    /// refreshes its own (S23).
    static func refreshes(visible: Bool, active: Bool, plan: Bool, guiding: Bool) -> Bool { visible && active && plan && !guiding }
    /// A Coast transit card's Maps button, door to door like Apple's card.
    static let transitHint = PlanMaps.footnote(TripOption(id: "apple", kind: .apple))

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .bottom) {
                PlanMap(streets: model.data?.streets, showStreets: showStreets, option: model.option,
                        origin: model.origin, destination: model.destination, bottom: restingHeight(space.size.height),
                        recenter: recenter)
                    .ignoresSafeArea()
                // Pinned to the screen, so nothing in the panel can widen the overlay and push the search field's
                // and the map's buttons off the trailing edge.
                panel(space.size.height).frame(width: space.size.width)
                // Suggestions sit below the search field, however tall larger text makes it.
                VStack(spacing: 0) {
                    searchBar
                    if isSearching {
                        suggestions.transition(.opacity)
                    } else {
                        if !(expanded && model.plan != nil) { streetsButton.transition(.opacity) }
                        Spacer(minLength: 0)
                    }
                }
                .background { if isSearching { Color.road.ignoresSafeArea().transition(.opacity) } }
            }
            .animation(motion, value: isSearching)
        }
        .background(Color.road.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            await model.load()
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            // A fixed battery for UI tests, so one test's typed level never carries into the next.
            if let flag = arguments.firstIndex(of: "-plan-battery"), arguments.indices.contains(flag + 1), let percent = Int(arguments[flag + 1]) {
                model.save(ChargeReading(percent: percent, date: .now, manual: true), board: boardKey ?? "none")
                model.update(current)
            }
            if arguments.contains("-plan-sample"), model.destination == nil {
                model.start(from: PlanPlace(name: "Domino Park", spot: Spot(lat: 40.7146, lon: -73.9681)))
                if arguments.contains("-plan-short") {
                    model.go(to: PlanPlace(name: "McCarren Park", spot: Spot(lat: 40.7190, lon: -73.9560)))
                } else {
                    model.go(to: PlanPlace(name: "Bryant Park", spot: Spot(lat: 40.7536, lon: -73.9832)))
                }
            }
            #endif
        }
        .task(id: refreshing) {
            while refreshing, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(model.refreshDelay))
                guard !Task.isCancelled else { return }
                await model.refreshTimes()
            }
        }
        .onChange(of: model.locator.state) { model.locationChanged() }
        // A timetable activated by the foreground check reaches a plan already open.
        .onChange(of: ScheduleStatus.shared.updates) { Task { await model.load() } }
        .onChange(of: model.phase) { _, phase in if phase == .planning { model.replan(current) } }
        .onChange(of: current, initial: true) { _, rider in withAnimation(motion) { model.update(rider) } }
        .onChange(of: session.board.byte(.battery), initial: true) { rememberCharge() }
        .onChange(of: scene) { _, phase in
            if phase == .background { model.close() }
            // Back in front: live times and Apple's time now, not at the next tick (S23).
            if Self.refreshes(visible: visible, active: phase == .active, plan: model.plan != nil, guiding: trips.guide != nil) {
                Task { await model.reappeared() }
            }
        }
        .onAppear {
            // The first appearance has no plan yet, so this only refreshes a plan coming back into view.
            if !visible, Self.refreshes(visible: true, active: scene == .active, plan: model.plan != nil, guiding: trips.guide != nil) {
                Task { await model.reappeared() }
            }
            visible = true
        }
        .onDisappear { visible = false; model.close() }
        .sensoryFeedback(.selection, trigger: model.selected)
        .sensoryFeedback(.selection, trigger: model.preview)
        .sensoryFeedback(.error, trigger: handoff.failures)
        .onChange(of: model.selected) { _, id in handoff.selected(id) }
        .sheet(isPresented: $editingBattery) {
            BatteryEntry(percent: model.rider.charge?.percent ?? 80) { percent in
                model.save(ChargeReading(percent: percent, date: .now, manual: true), board: boardKey ?? "none")
                withAnimation(motion) { model.update(current) }
            }
        }
        .sheet(isPresented: $showLegend) { legend }
        .tripChooser($starting)
    }

    private func rememberCharge() {
        guard let percent = session.board.byte(.battery), let date = session.board.dates[.battery] else { return }
        model.save(ChargeReading(percent: percent, date: date), board: boardKey)
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.quiet).accessibilityHidden(true)
                .dynamicTypeSize(...Self.chromeGlyphs)
            TextField("Destination", text: $query, prompt: prompt)
                .focused($searching).submitLabel(.search).autocorrectionDisabled()
                .onSubmit { submit() }
                .onChange(of: query) { _, text in searchProblem = nil; model.search.update(text) }
            if model.resolving { ProgressView() }
            if searching || !query.isEmpty || model.destination != nil {
                Button {
                    model.cancelSearch()
                    if !searching && query.isEmpty { model.clear() }
                    endSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill").dynamicTypeSize(...Self.chromeGlyphs).frame(width: 44, height: 44)
                }
                    .foregroundStyle(Color.quiet).layoutPriority(1).accessibilityShowsLargeContentViewer()
                    .accessibilityLabel(searching || !query.isEmpty ? "Cancel search" : "Clear destination")
            }
        }
        .padding(.leading, 14).frame(minHeight: 50)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var prompt: Text {
        if choosingStart { return Text("Start from") }
        guard let name = model.destination?.name, !searching else { return Text("Where to?") }
        return Text(name).foregroundStyle(.white)
    }

    private func endSearch() {
        query = ""
        searching = false
        choosingStart = false
        searchProblem = nil
    }

    private var suggestions: some View {
        List {
            if choosingStart {
                Button { endSearch(); model.useMyLocation() } label: { Label("My location", systemImage: "location") }
                    .listRowBackground(Color.surface)
            }
            if let searchProblem { Text(searchProblem).foregroundStyle(Color.quiet).listRowBackground(Color.clear) }
            else if model.search.failed { Text("Search isn’t available. Check your connection.").foregroundStyle(Color.quiet).listRowBackground(Color.clear) }
            ForEach(model.search.results, id: \.self) { result in
                Button { pick(MKLocalSearch.Request(completion: result)) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.title)
                        if !result.subtitle.isEmpty { Text(result.subtitle).font(.caption).foregroundStyle(Color.quiet) }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.listRowBackground(Color.surface)
            }
        }
        .buttonStyle(.plain).scrollContentBackground(.hidden).scrollDismissesKeyboard(.immediately)
        .accessibilityIdentifier("planSuggestions")
    }

    private func submit() {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        pick(request)
    }

    private func pick(_ request: MKLocalSearch.Request) {
        guard !model.resolving else { return }
        model.choose(asStart: choosingStart, find: { try await PlanSearch.resolve(request) }) { problem in
            if let problem { searchProblem = problem } else { endSearch() }
        }
    }

    private var streetsButton: some View {
        HStack {
            Spacer()
            VStack(spacing: 10) {
                mapButton("bicycle", "Street colors") { showLegend = true }
                if model.plan != nil { mapButton("scope", "Show whole route") { recenter += 1 } }
            }
        }.padding(.horizontal, 16)
    }

    private func mapButton(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.semibold)).dynamicTypeSize(...Self.chromeGlyphs)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle()).overlay(Circle().stroke(.white.opacity(0.08)))
        }.buttonStyle(PressStyle()).accessibilityLabel(label).accessibilityShowsLargeContentViewer()
    }

    /// Glyphs on Plan's round 44-point buttons (clear, map controls, a card's quick start) stop growing here so
    /// they stay inside their circles and on screen. A long press shows them large instead (Large Content Viewer).
    static let chromeGlyphs = DynamicTypeSize.accessibility1

    private var legend: some View {
        NavigationStack {
            List {
                Toggle("Show streets", isOn: $showStreets).tint(.ember)
                Section {
                    ForEach(StreetKind.allCases, id: \.self) { kind in
                        HStack(spacing: 14) {
                            Canvas { context, size in
                                var path = Path()
                                path.move(to: CGPoint(x: 0, y: size.height / 2))
                                path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                                context.stroke(path, with: .color(Color(kind.uiColor)), style: StrokeStyle(
                                    lineWidth: kind.width + 1, dash: (kind.dash ?? []).map { CGFloat(truncating: $0) }))
                            }.frame(width: 36, height: 12).accessibilityHidden(true)
                            Text(kind.title)
                        }
                    }
                } footer: {
                    Text(Self.legendFooter)
                }
            }
            .navigationTitle("Streets").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showLegend = false } } }
        }.presentationDetents([.medium, .large]).preferredColorScheme(.dark)
    }

    static let legendFooter = "Street data from NYC DOT and USGS. Subway and bus times from the MTA."

    // MARK: Panel

    private func restingHeight(_ height: CGFloat) -> CGFloat { model.plan == nil ? 190 : min(height * 0.6, 470) }

    private func panel(_ height: CGFloat) -> some View {
        let low = restingHeight(height), high = height - 70
        let base = expanded && model.plan != nil ? high : low
        return VStack(spacing: 0) {
            let grip = Capsule().fill(.white.opacity(0.25)).frame(width: 38, height: 5).frame(maxWidth: .infinity, minHeight: 26)
            if model.plan == nil {
                // With no plan it has nothing to show, so it isn't offered as a button.
                grip.accessibilityHidden(true)
            } else {
                grip.contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global)
                        .updating($drag) { value, state, _ in state = value.translation.height }
                        .onEnded { value in
                            withAnimation(motion) { expanded = value.predictedEndTranslation.height < (expanded ? 160 : -60) }
                        })
                    .onTapGesture { withAnimation(motion) { expanded.toggle() } }
                    .accessibilityLabel(expanded ? "Show map" : "Show details").accessibilityAddTraits(.isButton)
                    .accessibilityAction { expanded.toggle() }
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) { content }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.bottom, 24).id("top")
                }
                .scrollIndicators(.hidden)
                .onChange(of: expanded) { _, open in if !open { withAnimation(motion) { scroll.scrollTo("top", anchor: .top) } } }
            }
        }
        .frame(height: model.plan == nil ? base : min(high, max(low * 0.8, base - drag)))
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous).fill(Color.road)
                .overlay(alignment: .top) {
                    UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
                        .stroke(LinearGradient(colors: [.white.opacity(0.14), .clear], startPoint: .top, endPoint: .center))
                }
                .shadow(color: .black.opacity(0.5), radius: 20, y: -4).ignoresSafeArea(edges: .bottom)
        }
        .animation(motion, value: model.plan == nil)
    }

    @ViewBuilder private var content: some View {
        if let ride = session.active, let promise = model.promise, promise.ride == ride.id {
            riding(ride, promise)
            if let plan = model.plan, let option = model.option {
                OptionCard(option: option, selected: true, updated: plan.updated, shortcut: nil, distance: distance,
                           riding: true, progress: model.arrival(option, riding: ride), clock: model.clock)
            }
        } else if case .needsStart(let text) = model.phase {
            Text(text).font(.headline)
            HStack {
                Button("Choose start") { choosingStart = true; searching = true }.buttonStyle(.borderedProminent)
                Button(Self.settingsTitle) { URL(string: UIApplication.openSettingsURLString).map { openURL($0) } }.buttonStyle(.bordered)
            }
        } else if case .failed(let text) = model.phase {
            Text(text).font(.headline)
            Button("Try again") { model.retry() }.buttonStyle(.bordered)
        } else if let plan = model.plan, let option = model.option {
            results(plan, option).transition(.opacity.combined(with: .move(edge: .bottom)))
        } else if model.phase == .empty {
            emptyState
        } else {
            PlanSkeleton(text: model.phase == .locating ? "Finding your location" : "Finding the best way")
        }
    }

    @ViewBuilder private var emptyState: some View {
        let rider = model.rider
        let mode = min(rider.mode ?? 2, max(0, (rider.energy?.modeCount ?? 1) - 1))
        let charge = rider.charge?.percent
        if let range = rider.energy?.range(mode: mode, charge: charge ?? 100, reserve: charge == nil ? 0 : rider.reserve) {
            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(prefs.number(range.miles)).font(.system(size: 44, weight: .bold, design: .rounded)).monospacedDigit()
                            .contentTransition(.numericText(value: range.miles))
                        Text(prefs.unit).font(.title3.weight(.semibold)).foregroundStyle(Color.quiet)
                    }
                    Text(charge == nil ? "Your range in \(Snapshot.modes[mode]), full battery" : "Your range in \(Snapshot.modes[mode])")
                        .font(.subheadline).foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
                Spacer()
                batteryButton
            }
            BatteryTrail(charge: charge ?? 100, arrival: nil, reserve: rider.reserve)
        } else { batteryButton }
    }

    private var batteryButton: some View {
        let charge = model.rider.charge
        return Button { editingBattery = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "battery.100percent", variableValue: Double(charge?.percent ?? 0) / 100)
                if let charge {
                    Text("\(charge.percent)%").monospacedDigit().contentTransition(.numericText(value: Double(charge.percent)))
                    if !charge.isCurrent(at: .now) { Text(charge.date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))).foregroundStyle(Color.quiet) }
                } else { Text("Set battery") }
            }
            .font(.footnote.weight(.semibold)).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(charge == nil ? Color.ember : .white)
        .disabled(session.connected && charge?.isCurrent(at: .now) == true)
        .accessibilityHint("Sets the battery level used for this plan")
        .accessibilityIdentifier("planBattery")
    }

    // MARK: Results

    @ViewBuilder private func results(_ plan: TripPlan, _ option: TripOption) -> some View {
        if let warning = plan.banner(for: option) {
            WeatherBanner(text: warning, icy: plan.context(for: option).weather?.road == .ice)
        }
        hero(plan, option)
        if option.kind == .transit { TripDepartureLine(option: option, live: plan.live, clock: model.clock) }
        if !option.modes.isEmpty { modePicker(option) }
        if let text = conditions(plan, option) {
            Label(text.0, systemImage: text.1).font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet)
                .accessibilityIdentifier("planConditions")
        }
        if option.skateMiles > 0 {
            let hills = Self.hills(option.conditions, prefs: prefs)
            Label(hills.text, systemImage: "mountain.2.fill").font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet)
                .accessibilityElement(children: .ignore).accessibilityLabel(hills.spoken).accessibilityIdentifier("planHills")
        }
        if option.skateMinutes > 0.5, let later = plan.context(for: option).weather?.later {
            Label(Self.wayBack(RideWeather.when(later, now: plan.updated)), systemImage: "cloud.sun.rain.fill")
                .font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet).accessibilityIdentifier("laterRain")
        }
        let smoothest = plan.smoothest
        let transit = plan.options.contains { $0.kind != .skate && $0.running }
        VStack(spacing: 10) {
            ForEach(plan.options) { item in
                let paired = plan.pair != nil && (item.kind == .apple || item.id == plan.pair?.coast)
                HStack(spacing: 8) {
                    Button { withAnimation(motion) { model.selected = item.id } } label: {
                        // The hero already says why for the selected option.
                        OptionCard(option: item, selected: item.id == option.id, updated: plan.updated,
                                   shortcut: item.id == plan.best ? nil : plan.shortcut(item), distance: distance,
                                   smoothest: item.id == smoothest, transit: transit,
                                   tag: item.id == plan.best ? .recommended : item.id == plan.fastest ? .fastest : nil,
                                   note: item.id == option.id ? nil : item.id == plan.best ? plan.headline : plan.notes[item.id],
                                   clock: model.clock, pair: paired ? plan.pair : nil, checking: item.kind == .apple && plan.apple == .checking)
                    }
                    .buttonStyle(PressStyle()).accessibilityAddTraits(item.id == option.id ? .isSelected : [])
                    .accessibilityIdentifier("option-" + item.id)
                    quickStart(item, blocker: plan.verdicts[item.id]?.blocker, now: plan.updated)
                }
                // Under the lower row of the pair, after enough of Apple's wins here.
                if model.appleUsuallyFaster, paired, item.id == (plan.pair?.appleFirst == true ? plan.pair?.coast : "apple") {
                    Label(PlanPair.usuallyFaster, systemImage: "clock.arrow.circlepath").font(.footnote.weight(.medium))
                        .foregroundStyle(Color.quiet).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("appleUsuallyFaster")
                }
            }
        }
        footnotes(plan)
    }

    /// The hero's arrival line. Apple's comes from when it was asked; Coast's ways are timed at `updated`, and a way
    /// whose timetable run is missed or unknown claims none.
    nonisolated static func arrival(_ option: TripOption, at updated: Date) -> String? {
        guard option.kind != .apple else { return PlanMaps.arrival(option, from: updated) }
        guard !option.estimated else { return nil }
        let arrives = updated.addingTimeInterval(option.minutes * 60).formatted(date: .omitted, time: .shortened)
        // A live departure with the ride's own timetable minutes: the arrival is inferred (delta audit R1).
        if option.isLive, !option.liveArrival { return "Arrive about \(arrives)" }
        return "Arrive \(arrives)"
    }

    private func hero(_ plan: TripPlan, _ option: TripOption) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                if option.timeKnown {
                    VStack(alignment: .leading, spacing: 2) {
                        bigNumber(Int(option.minutes.rounded()), unit: "min")
                        if let arrival = Self.arrival(option, at: plan.updated) {
                            Text(arrival).font(.subheadline).foregroundStyle(Color.quiet)
                        }
                    }.accessibilityElement(children: .combine)
                } else {
                    Text(PlanMaps.name(option)).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let battery = option.battery {
                    VStack(alignment: .trailing, spacing: 2) {
                        bigNumber(battery.oneWay.middle, unit: "%", color: battery.oneWay.reach.color)
                        Text(battery.oneWay.caption)
                            .font(.subheadline).foregroundStyle(Color.quiet)
                    }.accessibilityElement(children: .combine)
                }
            }
            if let charge = model.rider.charge, let battery = option.battery {
                BatteryTrail(charge: charge.percent, arrival: battery.oneWay, reserve: model.rider.reserve)
                // At accessibility sizes the rows stack, so a narrow column can't stretch the text into a tower.
                let roundTrip = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
                roundTrip {
                    Text(battery.roundTrip.reach == .short ? "Not enough to skate back" : battery.roundTrip.reach == .tight ? "Skating back is tight" : "\(battery.roundTrip.middle)% after skating back")
                        .font(.footnote).foregroundStyle(Color.quiet)
                    if !stacked { Spacer() }
                    batteryButton
                }.padding(.vertical, stacked ? 0 : -10)
            } else if option.skateMiles > 0 { batteryButton }
            let reasonRow = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 14))
            let reason = why(plan, option)
            reasonRow {
                // A card whose own lines say it all has no line here.
                if !reason.isEmpty {
                    Text(reason).font(.headline).fixedSize(horizontal: false, vertical: true).contentTransition(.opacity)
                }
                if !stacked { Spacer(minLength: 0) }
                actions(option, blocked: plan.isBlocked(option))
            }
            if let problem = handoff.problem, problem == option.id {
                Label(PlanMaps.failure, systemImage: "exclamationmark.triangle.fill").font(.footnote.weight(.semibold))
                    .foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .ignore).accessibilityLabel(PlanMaps.failure).accessibilityIdentifier("mapsProblem")
            }
            if PlanMaps.opens(option, blocked: plan.isBlocked(option)) {
                Text(PlanMaps.footnote(option)).font(.footnote).foregroundStyle(Color.quiet)
            }
        }
    }

    private var stacked: Bool { typeSize.isAccessibilitySize }

    static let settingsTitle = "Open Settings"
    /// Later rain, without assuming where the rider goes next.
    static func wayBack(_ when: String) -> String { "Rain \(when). The way back may be wet." }
    static let paused = "Arrival battery paused after a mode change or signal gap."
    /// Rides L3: the typical miss is in points of battery percent, and only planned trips become checks.
    static func tripAccuracy(_ checks: [TripCheck]) -> String? {
        TripCheck.typicalError(checks).map {
            "Your last \(min(10, checks.count)) planned trips usually arrived within \($0)% battery of the estimate."
        }
    }
    /// MTA terms, clause 2: say the times come through Coast's server and may lag.
    static let liveCredit = "Subway and bus times from the MTA, via Coast. May lag."

    private func bigNumber(_ value: Int, unit: String, color: Color = .white) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: unit == "%" ? 1 : 5) {
            Text("\(value)").font(.system(size: 46, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText(value: Double(value)))
            Text(unit).font(.system(size: 22, weight: .semibold, design: .rounded)).foregroundStyle(unit == "%" ? color : Color.quiet)
        }.foregroundStyle(color).dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// Segments at default sizes. At accessibility sizes, full-width rows whose text keeps growing, since this is
    /// where the rider compares modes.
    private func modePicker(_ option: TripOption) -> some View {
        let selected = option.battery?.mode
        return VStack(alignment: .leading, spacing: 10) {
            Group {
                if stacked {
                    VStack(spacing: 2) { ForEach(option.modes) { mode in modeButton(mode, isOn: mode.mode == selected, row: true) } }
                } else {
                    HStack(spacing: 2) { ForEach(option.modes) { mode in modeButton(mode, isOn: mode.mode == selected, row: false) } }
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                }
            }
            .padding(4).background(Color.surface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            if let advice = modeAdvice(option) { Text(advice).font(.footnote).foregroundStyle(Color.quiet).contentTransition(.opacity) }
        }
    }

    private func modeButton(_ mode: ModePlan, isOn: Bool, row: Bool) -> some View {
        let arrival = Text(row && mode.oneWay.reach != .short ? "Arrive with \(mode.oneWay.label)" : mode.oneWay.label)
            .monospacedDigit().foregroundStyle(isOn ? .black : mode.oneWay.reach.color)
        return Button { withAnimation(motion) { model.preview(mode.mode) } } label: {
            Group {
                if row {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mode.name).font(.body.weight(.semibold))
                        arrival.font(.subheadline.weight(.bold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
                } else {
                    VStack(spacing: 3) {
                        Text(mode.name).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                        arrival.font(.caption2.weight(.bold)).lineLimit(2).minimumScaleFactor(0.7)
                    }
                }
            }
            .foregroundStyle(isOn ? .black : .white)
            .frame(maxWidth: .infinity, minHeight: row ? 44 : 48)
            .background { if isOn { RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.ember).matchedGeometryEffect(id: "mode", in: modeSpace) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.name + (mode.mode == model.rider.mode ? ", current mode" : ""))
        .accessibilityValue(spoken(mode)).accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("mode-\(mode.mode)")
    }

    private func modeAdvice(_ option: TripOption) -> String? {
        if let preview = model.preview, let current = model.rider.mode {
            return "Your board is in \(Snapshot.modes[current]). Switch to \(Snapshot.modes[preview]) before you go."
        }
        // The round trip is already shown above.
        if option.battery?.oneWay.reach == .ok, option.modes.allSatisfy({ $0.roundTrip.reach != .ok }) { return nil }
        return ModePlan.advice(option.modes, current: model.rider.mode)
    }

    private func spoken(_ mode: ModePlan) -> String {
        "\(mode.oneWay.spoken). Round trip: \(mode.roundTrip.spoken)"
    }

    /// The selected option's own weather, from now until it arrives.
    private func conditions(_ plan: TripPlan, _ option: TripOption) -> (String, String)? {
        let context = plan.context(for: option), weather = context.weather
        // The banner already says rain or ice.
        let banner = plan.banner(for: option) != nil
        var parts: [String] = []
        if let celsius = weather?.celsius {
            parts.append(Measurement(value: celsius, unit: UnitTemperature.celsius)
                .formatted(.measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0)))))
        }
        var icon = context.dark ? "moon.stars.fill" : "sun.max.fill"
        switch weather?.road {
        case .ice where !banner: parts.append("Ice risk"); icon = "snowflake"
        case .rain(let date) where !banner:
            parts.append("Rain " + RideWeather.when(date, now: plan.updated))
            icon = "cloud.rain.fill"
        case .ice, .rain: break
        case .wet: parts.append("Wet streets"); icon = "drop.fill"
        case .dry:
            parts.append("Dry")
            // A skate shows later rain on its own line, with the way back.
            if let later = weather?.later, option.skateMinutes <= 0.5 {
                parts.append("Rain " + RideWeather.when(later, now: plan.updated))
                icon = "cloud.sun.rain.fill"
            }
        case nil: parts.append("No forecast")
        }
        if let celsius = weather?.celsius, celsius <= 0, option.skateMinutes > 0.5 { parts.append("Freezing") }
        if let wind = weather?.windMPH, wind >= 15 { parts.append("Wind \(prefs.number(wind, digits: 0)) \(prefs.speedUnit)") }
        if context.dark { parts.append("Dark, use Beams") }
        return parts.isEmpty ? nil : (parts.joined(separator: " · "), icon)
    }

    /// "↑46 m ↓52 m" for the skating, or "Hills unknown" where elevation data doesn't reach.
    static func hills(_ conditions: TripConditions, prefs: Preferences) -> (text: String, spoken: String) {
        guard conditions.hillsKnown else { return ("Hills unknown", "Hills unknown") }
        let unit = prefs.metric ? "m" : "ft", word = prefs.metric ? "meters" : "feet"
        func height(_ meters: Double) -> Int { Int((prefs.metric ? meters : meters * 3.28084).rounded()) }
        return ("↑\(height(conditions.climb)) \(unit) ↓\(height(conditions.descent)) \(unit)",
                "Climbs \(height(conditions.climb)) \(word), descends \(height(conditions.descent)) \(word)")
    }

    private func distance(_ miles: Double) -> String { "\(prefs.number(miles)) \(prefs.unit)" }

    @ViewBuilder private func footnotes(_ plan: TripPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let warning = ScheduleStatus.shared.warning {
                Text(warning.text).foregroundStyle(Color.ember).accessibilityIdentifier("scheduleWarning")
            } else {
                if plan.subwayExpired { Text("Subway schedule is out of date.") }
                if plan.busExpired { Text("Bus schedule is out of date.") }
            }
            // What the timetable leaves out, such as a closure it can't route around.
            ForEach(plan.dataNotes, id: \.self) { Text($0) }
            if plan.mapsBusy { Text("Apple Maps is busy, so some street routes are missing. Try again in a few minutes.") }
            // MTA terms, clause 2: say the times come through Coast's server and may lag.
            if plan.options.contains(where: \.isLive) { Text(Self.liveCredit) }
            let checks = model.checks(for: checkBoard)
            if let accuracy = Self.tripAccuracy(checks) { Text(accuracy) }
            if let accuracy = TimingCheck.accuracy(model.timing(for: checkBoard)) {
                Text(accuracy).accessibilityLabel(accuracy.replacingOccurrences(of: " min ", with: " minutes "))
            }
            if let credit = plan.credit {
                // The forecast gets the trip's start, rounded to about half a mile. Name who gets it.
                SwiftUI.Link(destination: credit.page) {
                    Text("Weather from the \(credit.name), using your approximate start.").underline().frame(minHeight: 44)
                }.accessibilityHint("Opens \(credit.name) in Safari.")
            }
        }.font(.caption).foregroundStyle(Color.quiet)
    }

    // MARK: Ride

    /// The same arrival as the route card under it, from `PlanModel.arrival`.
    private func riding(_ ride: Ride, _ promise: TripPromise) -> some View {
        let arrival = model.progress(ride)
        let left = max(0, promise.miles - ride.miles)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                if let arrival {
                    VStack(alignment: .leading, spacing: 2) {
                        bigNumber(arrival.middle, unit: "%", color: arrival.reach.color)
                        Text(arrival.caption).font(.subheadline).foregroundStyle(Color.quiet)
                    }.accessibilityElement(children: .combine)
                } else {
                    Text(Self.paused).font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(distance(left)).font(.title2.bold().monospacedDigit()).contentTransition(.numericText(value: -left))
                    Text("to go").font(.subheadline).foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
            }
            if let arrival {
                BatteryTrail(charge: ride.remaining, arrival: arrival, reserve: prefs.reserve)
                if arrival.reach != .ok {
                    Text(arrival.reach == .short ? "Won’t make it above your reserve at this rate." : "Getting tight. A slower mode helps.").font(.headline)
                }
            }
        }.animation(motion, value: arrival)
    }

    /// A blocked option keeps its main action, toned down, so nothing is hidden, but it doesn't offer to start a ride:
    /// a blocked skate opens Maps, as Apple's transit option does. Every other way starts the trip, which asks who
    /// navigates.
    private func actions(_ option: TripOption, blocked: Bool) -> some View {
        HStack(spacing: 8) {
            if option.kind == .transit {
                // Apple Maps has the full transit directions; Coast guides the whole trip and records the skating.
                Button {
                    guard let origin = model.origin, let destination = model.destination else { return }
                    handoff.openTransit(option, from: origin, to: destination)
                } label: {
                    Image(systemName: Self.actionIcon(maps: true)).font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48).background(Color.surface, in: Circle())
                }.buttonStyle(PressStyle()).accessibilityLabel("Open Apple Maps")
                .accessibilityHint(Self.transitHint)
            } else if option.kind != .apple, session.connected, session.active == nil, option.skateMiles > 0, !blocked {
                Button { model.expectRide(); session.requestBoundary(.start) } label: {
                    Image(systemName: session.awaitingMileage ? "hourglass" : "record.circle").font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48).background(Color.surface, in: Circle())
                }
                .buttonStyle(PressStyle()).accessibilityLabel(session.awaitingMileage ? "Starting…" : "Start ride")
                .disabled(session.awaitingMileage || session.limited)
            }
            if PlanMaps.opens(option, blocked: blocked) {
                Button { openMaps(option) } label: {
                    Label(PlanMaps.button, systemImage: Self.actionIcon(maps: true)).font(.headline).foregroundStyle(blocked ? .white : .black)
                        .padding(.horizontal, 20).frame(minHeight: 48).background(blocked ? Color.surface : Color.ember, in: Capsule())
                }.buttonStyle(PressStyle()).accessibilityLabel(PlanMaps.label(option)).accessibilityIdentifier("openMaps")
            } else {
                Button { startTrip(option) } label: {
                    Label("Start", systemImage: Self.actionIcon(maps: false)).font(.headline).foregroundStyle(blocked ? .white : .black)
                        .padding(.horizontal, 20).frame(minHeight: 48).background(blocked ? Color.surface : Color.ember, in: Capsule())
                }
                .buttonStyle(PressStyle()).accessibilityLabel("Start trip").accessibilityIdentifier("startTrip")
                .accessibilityHint(Self.startHint(option, recording: session.connected || session.active != nil))
            }
        }.fixedSize()
    }

    /// One symbol per meaning: every Coast trip starts with the arrow, every handoff to Apple Maps shows the map.
    static func actionIcon(maps: Bool) -> String { maps ? "map.fill" : "location.north.fill" }

    /// "Start trip, Skating 21 min" or "Start trip, Subway L then M from Bedford Av, 34 min". Transit cards name their lines and first station,
    /// because the timetable often finds two ways of the same length and VoiceOver must tell them apart.
    static func startLabel(_ option: TripOption) -> String {
        var way = TripScore.mode(option)
        if option.kind == .transit, let first = option.rides.first {
            way += " " + option.rides.map(\.route).joined(separator: " then ") + " from " + first.from.name + ","
        }
        return "Start trip, \(way) \(Int(option.minutes.rounded())) min"
    }

    /// Promises turns only when every street stretch has a route, and recording only when the board can record. A
    /// trip with straight-line guesses is an overview, and says how many (delta audit R1).
    nonisolated static func startHint(_ option: TripOption, recording: Bool) -> String {
        let moves = option.draft.moves, guessed = moves.filter(\.straightGuess).count
        var hint = guessed == 1 ? "Opens a trip overview. One stretch is estimated, without turns."
            : guessed > 1 ? "Opens a trip overview. \(guessed) stretches are estimated, without turns."
            : option.kind != .transit ? "Shows each turn."
            : moves.contains { $0.route != nil } ? "Shows each step, with turns on the streets." : "Shows each step."
        if option.skateMiles > 0 { hint += recording ? " Records the skating." : " The board isn’t connected, so the skating won’t record." }
        return hint
    }

    /// The hero's line for the selected option. When the weather banner already names the recommended way, it says why.
    private func why(_ plan: TripPlan, _ option: TripOption) -> String {
        guard plan.best != nil else { return plan.reason }
        guard option.id == plan.best else { return plan.shortcut(option) ?? plan.notes[option.id] ?? "" }
        return plan.headline == plan.banner(for: option) ? plan.reason : plan.headline
    }

    /// One tap from any card: the trip, which starts a skate leg's ride the usual way, or Apple Maps for Apple's
    /// own option. Named like the hero's actions, with the way and its minutes, so VoiceOver tells cards apart.
    private func quickStart(_ option: TripOption, blocker: TripScore.Cause?, now: Date) -> some View {
        let blocked = blocker != nil
        let maps = PlanMaps.opens(option, blocked: blocked)
        return Button {
            model.selected = option.id
            if maps { openMaps(option) } else { startTrip(option) }
        } label: {
            Image(systemName: Self.actionIcon(maps: maps))
                .font(.body.weight(.semibold)).foregroundStyle(blocked ? .white : .black).dynamicTypeSize(...Self.chromeGlyphs)
                .frame(width: 44, height: 44).background(blocked ? Color.surface : Color.ember, in: Circle())
        }
        .buttonStyle(PressStyle()).accessibilityShowsLargeContentViewer()
        .accessibilityLabel(maps ? PlanMaps.label(option) : Self.startLabel(option))
        .accessibilityValue(blocker.map { TripScore.phrase($0, option, now: now) } ?? "")
        .accessibilityHint(maps ? PlanMaps.hint(option) : Self.startHint(option, recording: session.connected || session.active != nil))
        .accessibilityIdentifier("quick-" + option.id)
    }

    /// Asks who navigates, then opens the step-by-step trip. A skate leg first starts a ride through the usual ride boundary.
    private func startTrip(_ option: TripOption) {
        guard trips.guide == nil else { return }
        // Go asks Apple again, within its 2 minute limit, so the pair is current for the trip's own check.
        model.checkApple()
        starting = Self.tripStart(option, model: model, control: session, board: checkBoard)
    }

    /// The trip for `option`, waiting for the chooser. Its promise is made, from the option as it was at Start, just
    /// before the trip begins, so a ride already recording is bound to its leg.
    static func tripStart(_ option: TripOption, model: PlanModel, control: any TripRideControl, board: String?) -> TripStart? {
        guard let plan = model.plan, let destination = model.destination else { return nil }
        let others = plan.options.filter { $0.kind == .transit && $0.running && $0.id != option.id }
        let guide = TripGuide(option: option, alternatives: others, destination: destination.name, live: plan.live,
                              control: control, source: model.liveSource, clock: model.clock)
        return TripStart(guide: guide, routes: option.followRoutes) { [model] in model.guided(guide.id, board: board, started: option) }
    }

    /// Apple's transit option and a ruled-out skate. Every other way starts the trip, whose chooser hands a leg to Maps.
    private func openMaps(_ option: TripOption) {
        guard let origin = model.origin, let destination = model.destination else { return }
        handoff.open(option, from: origin, to: destination)
    }
}

private struct BatteryEntry: View {
    @State var percent: Int
    let save: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("\(percent)%").font(.system(size: 54, weight: .bold, design: .rounded)).monospacedDigit().accessibilityHidden(true)
                Slider(value: Binding(get: { Double(percent) }, set: { percent = Int($0) }), in: 0...100, step: 1)
                    .accessibilityLabel("Battery").accessibilityValue("\(percent) percent")
            }
            .padding(24).navigationTitle("Battery").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { save(percent); dismiss() } }
            }
        }.presentationDetents([.height(260)]).preferredColorScheme(.dark)
    }
}
