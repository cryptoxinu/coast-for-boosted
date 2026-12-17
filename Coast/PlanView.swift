import MapKit
import SwiftUI

struct PlanView: View {
    let session: BoardSession
    @State private var model = PlanModel(planner: .forLaunch)
    @State private var trip: TripGuide?
    @State private var query = ""
    @State private var choosingStart = false
    @State private var editingBattery = false
    @State private var showStreets = true
    @State private var showLegend = false
    @State private var searchProblem: String?
    @State private var expanded = false
    @State private var visible = false
    @State private var recenter = 0
    @GestureState private var drag: CGFloat = 0
    @FocusState private var searching: Bool
    @Namespace private var modeSpace
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var prefs: Preferences { session.prefs }
    private var boardKey: String? { session.demo ? "demo" : session.savedID?.uuidString }
    /// Without a saved board, a typed battery level still works.
    private var current: PlanRider { PlanRider(session, saved: model.savedCharge(boardKey ?? "none"), checks: model.checks) }
    private var motion: Animation? { reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.84) }
    private var isSearching: Bool { searching || !query.isEmpty }
    private var refreshing: Bool { visible && scene == .active && model.plan != nil && trip == nil }

    var body: some View {
        GeometryReader { space in
            ZStack(alignment: .bottom) {
                PlanMap(streets: model.data?.streets, showStreets: showStreets, option: model.option,
                        origin: model.origin, destination: model.destination, bottom: restingHeight(space.size.height),
                        recenter: recenter)
                    .ignoresSafeArea()
                panel(space.size.height)
                if isSearching {
                    suggestions.padding(.top, 66).background(Color.road.ignoresSafeArea()).transition(.opacity)
                }
                VStack(spacing: 0) {
                    searchBar
                    if !isSearching, !(expanded && model.plan != nil) { streetsButton.transition(.opacity) }
                    Spacer(minLength: 0)
                }
            }
            .animation(motion, value: isSearching)
        }
        .background(Color.road.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .task {
            await model.load()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-plan-sample"), model.destination == nil {
                model.start(from: PlanPlace(name: "Domino Park", spot: Spot(lat: 40.7146, lon: -73.9681)))
                model.go(to: PlanPlace(name: "Bryant Park", spot: Spot(lat: 40.7536, lon: -73.9832)))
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
        .onChange(of: model.phase) { _, phase in if phase == .planning { model.replan(current) } }
        .onChange(of: current, initial: true) { _, rider in withAnimation(motion) { model.update(rider) } }
        .onChange(of: session.board.byte(.battery), initial: true) { rememberCharge() }
        .onChange(of: session.active?.id) { old, new in
            if let ride = session.active, new != nil, trip == nil { model.began(ride) } else if old != nil { model.ended(prefs.rides) }
        }
        .onChange(of: scene) { _, phase in if phase == .background { model.close() } }
        .onAppear { visible = true }
        .onDisappear { visible = false; model.close() }
        .sensoryFeedback(.selection, trigger: model.selected)
        .sensoryFeedback(.selection, trigger: model.preview)
        .sheet(isPresented: $editingBattery) {
            BatteryEntry(percent: model.rider.charge?.percent ?? 80) { percent in
                model.save(ChargeReading(percent: percent, date: .now, manual: true), board: boardKey ?? "none")
                withAnimation(motion) { model.update(current) }
            }
        }
        .sheet(isPresented: $showLegend) { legend }
        .fullScreenCover(item: $trip) { guide in TripGuideView(guide: guide, session: session) { trip = nil } }
    }

    private func rememberCharge() {
        guard let percent = session.board.byte(.battery), let date = session.board.dates[.battery] else { return }
        model.save(ChargeReading(percent: percent, date: date), board: boardKey)
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.quiet).accessibilityHidden(true)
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
                } label: { Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44) }
                    .foregroundStyle(Color.quiet)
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
            Image(systemName: icon).font(.body.weight(.semibold)).frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle()).overlay(Circle().stroke(.white.opacity(0.08)))
        }.buttonStyle(PressStyle()).accessibilityLabel(label)
    }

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
                    Text("NYC DOT bike routes and pavement ratings. Elevation from USGS. Subway and bus times from the MTA.")
                }
            }
            .navigationTitle("Streets").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showLegend = false } } }
        }.presentationDetents([.medium, .large]).preferredColorScheme(.dark)
    }

    // MARK: Panel

    private func restingHeight(_ height: CGFloat) -> CGFloat { model.plan == nil ? 190 : min(height * 0.6, 470) }

    private func panel(_ height: CGFloat) -> some View {
        let low = restingHeight(height), high = height - 70
        let base = expanded && model.plan != nil ? high : low
        return VStack(spacing: 0) {
            Capsule().fill(.white.opacity(0.25)).frame(width: 38, height: 5)
                .frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
                .gesture(DragGesture(coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation.height }
                    .onEnded { value in
                        guard model.plan != nil else { return }
                        withAnimation(motion) { expanded = value.predictedEndTranslation.height < (expanded ? 160 : -60) }
                    })
                .onTapGesture { withAnimation(motion) { expanded.toggle() } }
                .accessibilityLabel(expanded ? "Show map" : "Show details").accessibilityAddTraits(.isButton)
                .accessibilityAction { expanded.toggle() }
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
        if let ride = session.active, let promise = model.promise {
            riding(ride, promise)
            if let plan = model.plan, let option = model.option {
                OptionCard(option: option, selected: true, updated: plan.updated, shortcut: nil, distance: distance)
            }
        } else if case .needsStart(let text) = model.phase {
            Text(text).font(.headline)
            HStack {
                Button("Choose start") { choosingStart = true; searching = true }.buttonStyle(.borderedProminent)
                Button("Settings") { URL(string: UIApplication.openSettingsURLString).map { openURL($0) } }.buttonStyle(.bordered)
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
        if let weather = plan.context.weather, let warning = weather.warning(at: plan.updated) {
            WeatherBanner(text: warning, icy: weather.road == .ice)
        }
        hero(plan, option)
        if option.kind == .transit { TripDepartureLine(option: option, live: plan.live, clock: model.clock) }
        if !option.modes.isEmpty { modePicker(option) }
        if let text = conditions(plan) {
            Label(text.0, systemImage: text.1).font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet)
        }
        let smoothest = TripScore.smoothest(plan.options, plan.context)
        let transit = plan.options.contains { $0.kind != .skate && $0.running }
        VStack(spacing: 10) {
            ForEach(plan.options) { item in
                Button { withAnimation(motion) { model.selected = item.id } } label: {
                    OptionCard(option: item, selected: item.id == option.id, updated: plan.updated,
                               shortcut: item.id == plan.best ? nil : plan.shortcut(item), distance: distance,
                               smoothest: item.id == smoothest, transit: transit)
                }
                .buttonStyle(PressStyle()).accessibilityAddTraits(item.id == option.id ? .isSelected : [])
            }
        }
        footnotes(plan)
    }

    private func hero(_ plan: TripPlan, _ option: TripOption) -> some View {
        let arrives = plan.updated.addingTimeInterval(option.minutes * 60)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    bigNumber(Int(option.minutes.rounded()), unit: "min")
                    Text("Arrive \(arrives.formatted(date: .omitted, time: .shortened))").font(.subheadline).foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
                Spacer()
                if let battery = option.battery {
                    VStack(alignment: .trailing, spacing: 2) {
                        bigNumber(battery.oneWay.middle, unit: "%", color: battery.oneWay.reach.color)
                        Text(battery.oneWay.reach == .short ? "below your reserve" : "on arrival, ±\(battery.oneWay.margin)")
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
            reasonRow {
                Text(option.id == plan.best ? plan.reason : plan.shortcut(option) ?? slower(option, than: plan))
                    .font(.headline).fixedSize(horizontal: false, vertical: true).contentTransition(.opacity)
                if !stacked { Spacer(minLength: 0) }
                actions(option)
            }
        }
    }

    private var stacked: Bool { typeSize.isAccessibilitySize }

    private func slower(_ option: TripOption, than plan: TripPlan) -> String {
        guard option.battery?.oneWay.reach != .short else { return "Not enough battery for this." }
        guard let best = plan.options.first(where: { $0.id == plan.best }) else { return "" }
        let extra = Int(option.minutes.rounded()) - Int(best.minutes.rounded())
        return extra > 0 ? "\(extra) min slower." : extra < 0 ? "\(-extra) min faster, but more effort." : "Same time."
    }

    private func bigNumber(_ value: Int, unit: String, color: Color = .white) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: unit == "%" ? 1 : 5) {
            Text("\(value)").font(.system(size: 46, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText(value: Double(value)))
            Text(unit).font(.system(size: 22, weight: .semibold, design: .rounded)).foregroundStyle(unit == "%" ? color : Color.quiet)
        }.foregroundStyle(color).dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func modePicker(_ option: TripOption) -> some View {
        let selected = option.battery?.mode
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 2) {
                ForEach(option.modes) { mode in
                    let isOn = mode.mode == selected
                    Button { withAnimation(motion) { model.preview(mode.mode) } } label: {
                        VStack(spacing: 3) {
                            Text(mode.name).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                            Text(mode.oneWay.reach == .short ? "✕" : "\(mode.oneWay.middle)%").font(.caption2.weight(.bold)).monospacedDigit()
                                .foregroundStyle(isOn ? .black : mode.oneWay.reach.color)
                        }
                        .foregroundStyle(isOn ? .black : .white)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background { if isOn { RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.ember).matchedGeometryEffect(id: "mode", in: modeSpace) } }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(mode.name + (mode.mode == model.rider.mode ? ", current mode" : ""))
                    .accessibilityValue(spoken(mode)).accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            .padding(4).background(Color.surface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            if let advice = modeAdvice(option) { Text(advice).font(.footnote).foregroundStyle(Color.quiet).contentTransition(.opacity) }
        }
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
        func text(_ arrival: Arrival) -> String {
            switch arrival.reach {
            case .ok: "arrive with \(arrival.middle) percent"
            case .tight: "tight, \(arrival.middle) percent"
            case .short: "not enough battery"
            }
        }
        return "\(text(mode.oneWay)). Round trip: \(text(mode.roundTrip))"
    }

    private func conditions(_ plan: TripPlan) -> (String, String)? {
        let weather = plan.context.weather
        var parts: [String] = []
        if let celsius = weather?.celsius {
            parts.append(Measurement(value: celsius, unit: UnitTemperature.celsius)
                .formatted(.measurement(width: .narrow, numberFormatStyle: .number.precision(.fractionLength(0)))))
        }
        var icon = plan.context.dark ? "moon.stars.fill" : "sun.max.fill"
        switch weather?.road {
        case .ice: parts.append("Ice risk"); icon = "snowflake"
        case .rain(let date):
            parts.append(date <= plan.updated.addingTimeInterval(300) ? "Rain now" : "Rain at " + date.formatted(.dateTime.hour()))
            icon = "cloud.rain.fill"
        case .wet: parts.append("Wet streets"); icon = "drop.fill"
        case .dry:
            if let later = weather?.later { parts.append("Rain at " + later.formatted(.dateTime.hour())); icon = "cloud.sun.rain.fill" }
            else { parts.append("Dry") }
        case nil: parts.append("No forecast")
        }
        if let wind = weather?.windMPH, wind >= 15 { parts.append("Wind \(prefs.number(wind, digits: 0)) \(prefs.speedUnit)") }
        if plan.context.dark { parts.append("Dark, use Beams") }
        return parts.isEmpty ? nil : (parts.joined(separator: " · "), icon)
    }

    private func distance(_ miles: Double) -> String { "\(prefs.number(miles)) \(prefs.unit)" }

    @ViewBuilder private func footnotes(_ plan: TripPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if plan.subwayExpired { Text("Subway schedule is out of date.") }
            if plan.busExpired { Text("Bus schedule is out of date.") }
            if let error = TripCheck.typicalError(model.checks) { Text("Your last \(min(10, model.checks.count)) trips landed within about \(error)%.") }
            if let credit = plan.credit {
                // The forecast gets the trip's start, rounded to about half a mile. Name who gets it.
                SwiftUI.Link(destination: credit.page) {
                    Text("Weather from the \(credit.name), using your approximate start.").underline().frame(minHeight: 44)
                }.accessibilityHint("Opens \(credit.name) in Safari.")
            }
        }.font(.caption).foregroundStyle(Color.quiet)
    }

    // MARK: Ride

    private func riding(_ ride: Ride, _ promise: TripPromise) -> some View {
        let arrival = promise.arrival(ride, reserve: prefs.reserve)
        let left = max(0, promise.miles - ride.miles)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    bigNumber(arrival.middle, unit: "%", color: arrival.reach.color)
                    Text("on arrival, ±\(arrival.margin)").font(.subheadline).foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(distance(left)).font(.title2.bold().monospacedDigit()).contentTransition(.numericText(value: -left))
                    Text("to go").font(.subheadline).foregroundStyle(Color.quiet)
                }.accessibilityElement(children: .combine)
            }
            BatteryTrail(charge: ride.remaining, arrival: arrival, reserve: prefs.reserve)
            if arrival.reach != .ok {
                Text(arrival.reach == .short ? "Won’t make it above your reserve at this rate." : "Getting tight. A slower mode helps.").font(.headline)
            }
        }.animation(motion, value: arrival)
    }

    private func actions(_ option: TripOption) -> some View {
        HStack(spacing: 8) {
            if option.kind == .transit {
                // Apple Maps has the full transit directions; Coast guides the whole trip and records the skating.
                Button { TripMaps.openTransit(option) } label: {
                    Image(systemName: "tram.fill").font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48).background(Color.surface, in: Circle())
                }.buttonStyle(PressStyle()).accessibilityLabel("Transit directions in Apple Maps")
                Button { startTrip(option) } label: {
                    Label("Start", systemImage: "location.north.fill").font(.headline).foregroundStyle(.black)
                        .padding(.horizontal, 20).frame(minHeight: 48).background(Color.ember, in: Capsule())
                }
                .buttonStyle(PressStyle()).accessibilityLabel("Start trip").accessibilityIdentifier("startTrip")
                .accessibilityHint(option.skateMiles > 0 ? "Shows each step and records the skating" : "Shows each step")
            } else {
                if session.connected, session.active == nil, option.skateMiles > 0 {
                    Button { session.requestBoundary(.start) } label: {
                        Image(systemName: session.awaitingMileage ? "hourglass" : "record.circle").font(.title3.weight(.semibold))
                            .frame(width: 48, height: 48).background(Color.surface, in: Circle())
                    }
                    .buttonStyle(PressStyle()).accessibilityLabel(session.awaitingMileage ? "Starting…" : "Start ride")
                    .disabled(session.awaitingMileage || session.limited)
                }
                Button { openMaps() } label: {
                    Label("Go", systemImage: "arrow.triangle.turn.up.right.diamond.fill").font(.headline).foregroundStyle(.black)
                        .padding(.horizontal, 20).frame(minHeight: 48).background(Color.ember, in: Capsule())
                }.buttonStyle(PressStyle()).accessibilityLabel("Directions in Apple Maps")
            }
        }.fixedSize()
    }

    /// Opens the step-by-step trip. A skate leg first starts a ride through the usual ride boundary.
    private func startTrip(_ option: TripOption) {
        guard let plan = model.plan, let destination = model.destination, trip == nil else { return }
        let others = plan.options.filter { $0.kind == .transit && $0.running && $0.id != option.id }
        let guide = TripGuide(option: option, alternatives: others, destination: destination.name, live: plan.live,
                              control: session, source: model.liveSource, clock: model.clock)
        guide.begin()
        trip = guide
    }

    /// Skate-only and Apple's transit option. Mixed trips use `startTrip`, with `TripMaps` for the transit part.
    private func openMaps() {
        guard let origin = model.origin, let destination = model.destination, let option = model.option else { return }
        let start = origin.isHere ? MKMapItem.forCurrentLocation() : TripMaps.item(origin.name, origin.spot)
        let mode = option.kind == .skate ? MKLaunchOptionsDirectionsModeCycling : MKLaunchOptionsDirectionsModeTransit
        MKMapItem.openMaps(with: [start, TripMaps.item(destination.name, destination.spot)], launchOptions: [MKLaunchOptionsDirectionsModeKey: mode])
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
