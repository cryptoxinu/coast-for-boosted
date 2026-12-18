import XCTest
@testable import Coast

/// The plan's promise for a guided trip, through the real `PlanModel`, the chooser's start and `TripSession`, wired as
/// the app wires them: the session tells the model about rides, switches and the end, whatever tab is showing.
@MainActor
final class TripPromiseTests: XCTestCase {
    private let setup = Setup(parts: Parts(mm: 105, teeth: 68))
    // Outside New York, so no subway search, street data or terrain: one skate option.
    private let home = Spot(lat: 41.30, lon: -72.92), away = Spot(lat: 41.31, lon: -72.93)
    private var folder: URL!

    private struct Fixed: RouteSource {
        let miles: Double
        func routes(from: Spot, to: Spot, walking: Bool) async throws -> [PlannedRoute] {
            [PlannedRoute(path: [from, to], miles: miles, notices: [])]
        }
        func transitMinutes(from: Spot, to: Spot) async throws -> Double { throw PlanFailure.noRoute }
    }

    private struct NoWeather: ForecastSource {
        func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
            throw URLError(.notConnectedToInternet)
        }
    }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "promise-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func store() throws -> UserDefaults {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { store.removePersistentDomain(forName: suite) }
        return store
    }

    private func model(_ store: UserDefaults) -> PlanModel {
        PlanModel(planner: TripPlanner(routes: Fixed(miles: 1.5), forecast: NoWeather(), live: NoLiveTimes()), defaults: store)
    }

    /// What PlanView does: adopt the rider, set the ends, and plan when the phase becomes `.planning`.
    private func plan(_ model: PlanModel) async throws {
        model.update(PlanRider(charge: ChargeReading(percent: 90, date: .now), reserve: 15, mode: 2,
                               energy: RangeModel(history: [], source: "board/pack", setup: setup, modes: 5, current: 2, model: .miniX),
                               pace: SkatePace(factor: setup.factor), setup: setup))
        model.start(from: PlanPlace(name: "Home", spot: home))
        model.go(to: PlanPlace(name: "Away", spot: away))
        if model.phase == .planning { model.replan(model.rider) }
        let deadline = Date.now.addingTimeInterval(20)
        while model.phase != .ready, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.phase, .ready)
    }

    /// A saved ride of `miles` at 10 mph, using `spent` points of battery.
    private func ride(_ id: UUID, miles: Double, spent: Int, mode: Int, trip: UUID) throws -> Ride {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [UInt8(mode)])
        board.ingest(.battery, [90])
        let start = Date.now.addingTimeInterval(-1800)
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: setup, at: start))
        ride.id = id
        ride.ticks += UInt32(setup.ticks(miles: miles).rounded())
        ride.remaining = 90 - spent
        ride.end = start.addingTimeInterval(miles / 10 * 3600)
        ride.tripID = trip
        return ride
    }

    /// The app's trip session, with the store a relaunch reads, and `model` as its promise keeper.
    private func session(_ store: UserDefaults, promises model: PlanModel) -> TripSession {
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: store),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: FakeWatch(),
                                store: TripStore(url: folder.appending(path: "trip.json")), defaults: store)
        trips.promises = model
        return trips
    }

    // MARK: Release20-Plan M1

    /// A ride already recording when the guided trip starts is the first skate leg's ride, bound to its leg.
    func testARideAlreadyRecordingIsBoundWhenAGuidedTripStarts() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides()
        let recording = UUID()
        rides.recording = (recording, nil)
        let trips = session(store, promises: model)

        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)
        XCTAssertEqual(model.promise?.trip, trip)
        XCTAssertEqual(model.promise?.bound, [recording: 0], "The ride is bound to the first skate leg")

        trips.next()
        XCTAssertEqual(rides.boundaries, [.finish], "Arrival finishes it")
        let saved = try ride(recording, miles: option.skateMiles, spent: 16, mode: mode, trip: trip)
        model.follow(nil, rides: [saved], board: "board", guiding: trips.guide?.state == .active)
        XCTAssertEqual(model.timing(for: "board").count, 1, "The leg's time is learned")
        XCTAssertEqual(model.checks(for: "board").count, 1)
    }

    /// Coast reroutes the skate leg halfway onto a way that makes it 40% longer. The ride is
    /// compared with the leg as rerouted, noted, instead of falling outside the old leg's 15% and being dropped.
    func testARerouteIsComparedWithTheWayItTook() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides()
        let recording = UUID()
        rides.recording = (recording, nil)
        let trips = session(store, promises: model)
        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)
        let planned = try XCTUnwrap(model.promise?.legs?.first)

        let half = planned.miles / 2 * 1609.344
        model.rerouted(trip: trip, skating: (0, LegReroute(left: half, meters: half * 1.8, base: 300, exposure: 0, predicted: 330)))
        XCTAssertEqual(model.promise?.rerouted, true)
        XCTAssertEqual(try XCTUnwrap(model.promise?.legs?.first).miles, planned.miles * 1.4, accuracy: 1e-9)

        trips.next()
        let saved = try ride(recording, miles: planned.miles * 1.4, spent: 20, mode: mode, trip: trip)
        model.follow(nil, rides: [saved], board: "board", guiding: trips.guide?.state == .active)
        let timing = model.timing(for: "board")
        XCTAssertEqual(timing.count, 1, "The rerouted leg's time is learned")
        XCTAssertEqual(timing.first?.rerouted, true)
        XCTAssertEqual(timing.first?.predicted ?? 0, planned.predicted / 2 + 330, accuracy: 1e-6)
    }

    // MARK: Release20-Plan M5

    /// Skate's Start is a guided trip. While its leg records, the step card shows the Plan's arrival, the same
    /// figure the Plan's riding view shows for a plain ride, updated from this ride's own use.
    func testAGuidedRideShowsThePlansArrivalWhileItRecords() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides()
        let recording = UUID()
        rides.recording = (recording, nil)
        let trips = session(store, promises: model)
        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)

        let halfway = try ride(recording, miles: option.skateMiles / 2, spent: 8, mode: mode, trip: trip)
        let shown = try XCTUnwrap(trips.arrival(riding: halfway), "The step card has an arrival")
        XCTAssertEqual(shown, model.arrival(option, riding: halfway), "One arrival number: the Plan card's")
        var plain = try XCTUnwrap(model.promise)
        plain.ride = recording
        XCTAssertEqual(shown, plain.arrival(halfway, reserve: 15), "Updated from the ride's own use, as for a plain ride")
        XCTAssertNil(trips.arrival(riding: try ride(UUID(), miles: 1, spent: 4, mode: mode, trip: UUID())), "Another ride has none")
    }

    /// On the second of two skate legs, only that leg's rest is still to go, not the whole trip's miles.
    func testTheSecondSkateLegCountsOnlyWhatIsLeft() throws {
        func leg(_ miles: Double) -> LegPrediction {
            LegPrediction(miles: miles, base: 600, exposure: 0, predicted: 600, mode: 2, setup: setup)
        }
        var promise = TripPromise(start: .now, miles: 3, mode: 2, usage: TripUsage(percent: 30, spread: 0.1), minutes: 30,
                                  legs: [leg(2), leg(1)])
        let second = UUID()
        promise.bind(ride: second, leg: 1)
        // Halfway along the last mile, at the planned 10 points a mile: about 5 more from the 85 it has now.
        let middle = promise.arrival(try ride(second, miles: 0.5, spent: 5, mode: 2, trip: UUID()), reserve: 15).middle
        XCTAssertTrue((79...80).contains(middle), "\(middle)%")
    }

    // MARK: Release20-Lifecycle M4 and Release20-Plan LOW 4

    /// Coast is killed mid-trip and relaunched on the Board tab. The rider resumes and arrives; the Plan tab is never
    /// shown. The promise still binds the new leg's ride and is checked.
    func testAResumedTripClosesItsPromiseWithoutThePlanTab() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides()
        let trips = session(store, promises: model)
        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)

        // Killed: the ride was saved as interrupted. The app's model reads the saved promise at launch.
        rides.recording = nil
        let relaunched = self.model(store)
        let reopened = session(store, promises: relaunched)
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable)
        reopened.resume(control: rides, source: NoLiveTimes())
        reopened.startSkating()
        let second = try XCTUnwrap(rides.recording?.id)
        XCTAssertEqual(relaunched.promise?.bound?[second], 0, "The resumed leg's ride is bound")

        reopened.next()
        XCTAssertEqual(relaunched.promise?.arrived, true, "Arrival closes the promise with no Plan tab")
        let saved = try ride(second, miles: option.skateMiles, spent: 16, mode: mode, trip: trip)
        relaunched.follow(nil, rides: [saved], board: "board", guiding: false)
        XCTAssertEqual(relaunched.checks(for: "board").count, 1)
        XCTAssertEqual(relaunched.timing(for: "board").count, 1)
    }

    // MARK: Release20-Plan LOW 1

    /// Switching ways mid-trip: the old way's miles and battery no longer describe the ride, so nothing is learned.
    func testSwitchingWaysMidTripFilesNoCheckAgainstTheOldWay() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let other = TripOption(id: "skate/other", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: home, to: away, toward: "", miles: option.skateMiles * 1.2, minutes: 9))
        ], extraFares: 0))
        let rides = FollowRides()
        let trips = session(store, promises: model)
        let guide = TripGuide(option: option, alternatives: [other], destination: "Away", live: LiveTransit(), control: rides,
                              source: NoLiveTimes(), clock: model.clock)
        let start = TripStart(guide: guide, routes: [:]) { model.guided(guide.id, board: "board", started: option) }
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let recording = try XCTUnwrap(rides.recording?.id)

        trips.choose(other, routes: [:])
        XCTAssertEqual(guide.option.id, other.id)
        trips.next()
        XCTAssertEqual(guide.state, .arrived)
        let saved = try ride(recording, miles: option.skateMiles, spent: 16, mode: mode, trip: guide.id)
        model.follow(nil, rides: [saved], board: "board", guiding: false)
        XCTAssertTrue(model.checks(for: "board").isEmpty, "No battery check against the old way")
        XCTAssertTrue(model.timing(for: "board").isEmpty, "No leg time either")
        XCTAssertNil(model.promise)
    }

    // MARK: Learning without Plan

    /// The board session's rides, as the app's keeper reads them: observable like `BoardSession`.
    @MainActor @Observable final class AppRides {
        var active: Ride?
        var saved: [Ride] = []
    }

    /// The keeper the app starts after `loadResumable()`. Plan is never shown and `follow` is never called here.
    private func keeper(_ model: PlanModel, _ app: AppRides, _ trips: TripSession) -> PromiseKeeper {
        let keeper = PromiseKeeper(plan: model, trips: trips) { [app] in (app.active, app.saved, "board") }
        keeper.start()
        return keeper
    }

    /// Waits for the keeper to settle after a change: it settles on the main actor's next turn.
    private func settled(_ keeper: PromiseKeeper, after count: Int, _ line: UInt = #line) async {
        for _ in 0..<200 where keeper.settles == count { await Task.yield() }
        XCTAssertGreaterThan(keeper.settles, count, "The keeper saw the change", line: line)
    }

    /// A plain recorded ride: Coast is killed after the ride saved, and the relaunched app files its check at launch.
    func testAPlainRidesCheckIsFiledAtLaunchWithoutPlan() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let app = AppRides(), trips = session(store, promises: model)
        let keeper = keeper(model, app, trips)
        model.expectRide()
        let id = UUID()
        var count = keeper.settles
        app.active = try ride(id, miles: 0.1, spent: 1, mode: mode, trip: UUID())
        app.active?.tripID = nil
        await settled(keeper, after: count)
        XCTAssertEqual(model.promise?.ride, id, "The ride got its promise with Plan never shown")

        // Killed with the ride saved. The relaunched app reads the promise and settles it before any tab shows.
        let relaunched = self.model(store)
        let saved = AppRides()
        var finished = try ride(id, miles: option.skateMiles, spent: 16, mode: mode, trip: UUID())
        finished.tripID = nil
        saved.saved = [finished]
        count = 0
        let again = self.keeper(relaunched, saved, session(store, promises: relaunched))
        XCTAssertGreaterThan(again.settles, count)
        XCTAssertNil(relaunched.promise, "Settled once")
        XCTAssertEqual(relaunched.checks(for: "board").count, 1)
        XCTAssertEqual(relaunched.timing(for: "board").count, 1)
        // Idempotent: later changes file nothing twice.
        count = again.settles
        saved.saved = [try ride(UUID(), miles: 1, spent: 5, mode: mode, trip: UUID())] + saved.saved
        await settled(again, after: count)
        XCTAssertEqual(relaunched.checks(for: "board").count, 1)
    }

    /// A guided trip's ride saves and the trip closes, in either order. Each order files one check.
    func testAGuidedTripSettlesWhetherTheRideSavesOrTheTripClosesFirst() async throws {
        for saveFirst in [true, false] {
            let store = try store()
            let model = model(store)
            try await plan(model)
            let option = try XCTUnwrap(model.option)
            let mode = try XCTUnwrap(option.battery?.mode)
            let rides = FollowRides(), app = AppRides()
            let trips = session(store, promises: model)
            let keeper = keeper(model, app, trips)
            let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
            await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
            let trip = try XCTUnwrap(trips.guide?.id)
            trips.startSkating()
            let id = try XCTUnwrap(rides.recording?.id)
            var count = keeper.settles
            app.active = try ride(id, miles: 0.1, spent: 1, mode: mode, trip: trip)
            await settled(keeper, after: count)
            trips.next()
            XCTAssertEqual(model.promise?.arrived, true)
            let saved = try ride(id, miles: option.skateMiles, spent: 16, mode: mode, trip: trip)
            if saveFirst {
                count = keeper.settles
                app.active = nil
                app.saved = [saved]
                await settled(keeper, after: count)
                XCTAssertNotNil(model.promise, "Saved before close (save first): still waits for the guide")
                count = keeper.settles
                trips.close()
            } else {
                count = keeper.settles
                trips.close()
                await settled(keeper, after: count)
                XCTAssertNotNil(model.promise, "Closed while the ride records (close first): waits for the save")
                count = keeper.settles
                app.active = nil
                app.saved = [saved]
            }
            await settled(keeper, after: count)
            XCTAssertNil(model.promise, "Settled (save first: \(saveFirst))")
            XCTAssertEqual(model.checks(for: "board").count, 1, "save first: \(saveFirst)")
            XCTAssertEqual(model.timing(for: "board").count, 1, "save first: \(saveFirst)")
        }
    }

    /// The first trip arrives with its ride still recording, the rider closes it and starts a
    /// second guided trip. The first trip's comparison is kept, and filed once its ride saves, with the second open.
    func testASecondGuidedStartKeepsTheFirstTripsPendingComparison() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides(), app = AppRides()
        let trips = session(store, promises: model)
        let keeper = keeper(model, app, trips)
        let first = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await first.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)
        trips.startSkating()
        let id = try XCTUnwrap(rides.recording?.id)
        var count = keeper.settles
        app.active = try ride(id, miles: 0.1, spent: 1, mode: mode, trip: trip)
        await settled(keeper, after: count)
        trips.next()
        XCTAssertEqual(model.promise?.arrived, true)
        count = keeper.settles
        trips.close()
        await settled(keeper, after: count)
        XCTAssertEqual(model.promise?.trip, trip, "Waiting for its ride")

        let second = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await second.begin(in: trips, choosing: .coast, opener: FakeOpener())
        XCTAssertNotNil(trips.guide)
        XCTAssertNotEqual(trips.guide?.id, trip)
        XCTAssertEqual(model.promise?.trip, trip, "The first trip's comparison is kept")
        count = keeper.settles
        app.active = nil
        app.saved = [try ride(id, miles: option.skateMiles, spent: 16, mode: mode, trip: trip)]
        await settled(keeper, after: count)
        XCTAssertNil(model.promise, "Filed with the second trip still open")
        XCTAssertEqual(model.checks(for: "board").count, 1)
        XCTAssertEqual(model.timing(for: "board").count, 1)
        trips.close()
    }

    /// Killed mid-trip: at launch the trip waits to resume, so its promise is kept, and a new ride doesn't overwrite
    /// it. Resumed and arrived, the killed first stretch is saved as interrupted and kept out of the check; the clean
    /// second ride is learned from.
    func testAResumableTripsPromiseIsKeptAndItsInterruptedRideIsLeftOut() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let mode = try XCTUnwrap(option.battery?.mode)
        let rides = FollowRides()
        let trips = session(store, promises: model)
        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())
        let trip = try XCTUnwrap(trips.guide?.id)
        trips.startSkating()
        let first = try XCTUnwrap(rides.recording?.id)

        // Killed. The relaunched board session saved the recording ride as interrupted.
        rides.recording = nil
        let relaunched = self.model(store)
        let reopened = session(store, promises: relaunched)
        var killed = try ride(first, miles: 0.05, spent: 1, mode: mode, trip: trip)
        killed.interrupted = true
        let app = AppRides()
        app.saved = [killed]
        reopened.loadResumable()
        XCTAssertNotNil(reopened.resumable)
        let keeper = keeper(relaunched, app, reopened)
        XCTAssertEqual(relaunched.promise?.trip, trip, "Kept while the trip can resume")

        // A ride started from Plan's record button meanwhile gets no promise of its own over the pending one.
        relaunched.expectRide()
        var count = keeper.settles
        app.active = try ride(UUID(), miles: 0.1, spent: 1, mode: mode, trip: UUID())
        app.active?.tripID = nil
        await settled(keeper, after: count)
        XCTAssertEqual(relaunched.promise?.trip, trip, "A pending promise is never overwritten")
        count = keeper.settles
        app.active = nil
        await settled(keeper, after: count)

        reopened.resume(control: rides, source: NoLiveTimes())
        reopened.startSkating()
        let second = try XCTUnwrap(rides.recording?.id)
        count = keeper.settles
        app.active = try ride(second, miles: 0.1, spent: 1, mode: mode, trip: trip)
        await settled(keeper, after: count)
        reopened.next()
        XCTAssertEqual(relaunched.promise?.arrived, true)
        count = keeper.settles
        reopened.close()
        await settled(keeper, after: count)
        count = keeper.settles
        app.active = nil
        app.saved = [try ride(second, miles: option.skateMiles, spent: 16, mode: mode, trip: trip), killed]
        await settled(keeper, after: count)
        XCTAssertNil(relaunched.promise)
        XCTAssertEqual(relaunched.checks(for: "board").count, 1, "The interrupted stretch is left out, not the trip")
        XCTAssertEqual(relaunched.timing(for: "board").count, 1)
    }

    /// Settings are written often during a ride. The app's keeper watches the rides, the board and the trip, so a
    /// settings write settles nothing; a ride starting and one saving still do (delta audit N5).
    func testSettingsWritesDoNotSettleThePromiseAgain() async throws {
        let store = try store()
        let board = BoardSession(defaults: store)
        board.preview()
        let model = model(store)
        let keeper = PromiseKeeper(plan: model, trips: session(store, promises: model), session: board)
        keeper.start()
        var count = keeper.settles
        for reserve in 10..<30 {
            board.prefs.reserve = reserve
            board.prefs.metric.toggle()
            await Task.yield()
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(keeper.settles, count, "Twenty settings writes, no settle")

        board.requestBoundary(.start)
        await settled(keeper, after: count)
        count = keeper.settles
        board.prefs.reserve = 40
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(keeper.settles, count, "Nor while the ride records")
        board.endRide()
        await settled(keeper, after: count)
    }

    /// The trip waiting to resume is ended instead: its promise is dropped unchecked.
    func testAnEndedResumableTripIsDroppedUnchecked() async throws {
        let store = try store()
        let model = model(store)
        try await plan(model)
        let option = try XCTUnwrap(model.option)
        let rides = FollowRides()
        let trips = session(store, promises: model)
        let start = try XCTUnwrap(PlanView.tripStart(option, model: model, control: rides, board: "board"))
        await start.begin(in: trips, choosing: .coast, opener: FakeOpener())

        let relaunched = self.model(store)
        let reopened = session(store, promises: relaunched)
        reopened.loadResumable()
        let keeper = keeper(relaunched, AppRides(), reopened)
        XCTAssertNotNil(relaunched.promise)
        let count = keeper.settles
        reopened.dropResumable()
        await settled(keeper, after: count)
        XCTAssertNil(relaunched.promise)
        XCTAssertTrue(relaunched.checks(for: "board").isEmpty)
    }
}
