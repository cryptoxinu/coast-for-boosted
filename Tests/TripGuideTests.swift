import SwiftUI
import XCTest
@testable import Coast

/// Stands in for the board session. Records what trip guidance asked for; never touches a radio. Observable, as
/// `BoardSession` is, so a trip session follows it without a view.
@MainActor @Observable
private final class FakeRides: TripRideControl {
    enum Start { case atOnce, waits, fails }
    var connected = true
    var recording: (id: UUID, trip: UUID?)?
    var awaitingMileage = false
    var start = Start.atOnce
    var link: UUID? = UUID()
    /// Like the real session, a finish can wait for its mileage reading.
    var finishWaits = false
    private(set) var boundaries: [MileageBoundary] = []
    private(set) var tagged: [UUID] = []
    private(set) var saved: [TripRecord] = []

    func requestBoundary(_ purpose: MileageBoundary) {
        boundaries.append(purpose)
        switch purpose {
        case .start:
            switch start {
            case .atOnce: recording = (UUID(), nil)
            case .waits: awaitingMileage = true
            case .fails: break
            }
        case .finish:
            if finishWaits { awaitingMileage = true } else { recording = nil }
        case .restartTrip: break
        }
    }

    /// A start that was waiting for its mileage reading.
    func finishStarting() {
        awaitingMileage = false
        recording = (UUID(), nil)
    }

    /// The board dropped and came back: a new link.
    func reconnect() { link = UUID() }

    /// A start that was waiting and then failed, for example an odometer read that timed out.
    func failStarting() { awaitingMileage = false }

    func finishFinishing() {
        awaitingMileage = false
        recording = nil
    }

    func tagActiveRide(trip: UUID) {
        guard let ride = recording, ride.trip == nil else { return }
        recording = (ride.id, trip)
        tagged.append(ride.id)
    }

    func saveTrip(_ record: TripRecord) { saved.append(record) }
}

/// Returns the same times every time, like a relay that answers but has nothing new.
private struct FixedLive: LiveSource {
    let live: LiveTransit
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit { live }
}

/// Hands back each feed in turn, then the last one again.
private final class SteppedLive: LiveSource, @unchecked Sendable {
    private var feeds: [LiveTransit]
    init(feeds: [LiveTransit]) { self.feeds = feeds }
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        feeds.count > 1 ? feeds.removeFirst() : feeds[0]
    }
}

/// The relay as the test sets it: answers `answer` and counts each fetch.
private final class LiveAnswers: LiveSource, @unchecked Sendable {
    var answer: LiveTransit
    private(set) var asked = 0
    init(_ answer: LiveTransit) { self.answer = answer }
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        asked += 1
        return answer
    }
}

/// The relay's answer, held until the test lets it go, so a fetch stays in flight.
@MainActor
private final class HeldAnswers: LiveSource {
    let answer: LiveTransit
    private(set) var held = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ answer: LiveTransit) { self.answer = answer }
    func update(_ current: LiveTransit, for rides: [TransitRide], at now: Date) async -> LiveTransit {
        held += 1
        await withCheckedContinuation { waiting.append($0) }
        return answer
    }
    func release() {
        waiting.forEach { $0.resume() }
        waiting = []
    }
    func waitUntilHeld(_ count: Int) async {
        for _ in 0..<200 where held < count { await Task.yield() }
    }
}

/// Apple Maps' transit time for the re-check, counting each question.
@MainActor
private final class FakeApple: AppleTransitChecking {
    var arrival: Date?
    private(set) var asked: [Date] = []
    func transitArrival(to: Spot, leaving: Date) async -> Date? {
        asked.append(leaving)
        return arrival
    }
    func handoff(to: Spot, name: String) -> DirectionsHandoff {
        DirectionsHandoff(rest: TransitStop(index: 0, id: "here", name: "Here", spot: to, accessible: true, bus: false), to: to, name: name)
    }
}

/// Apple Maps' transit time, held until the test lets it go, so a check stays in flight.
@MainActor
private final class HeldApple: AppleTransitChecking {
    let arrival: Date
    private(set) var asked = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(_ arrival: Date) { self.arrival = arrival }
    func transitArrival(to: Spot, leaving: Date) async -> Date? {
        asked += 1
        await withCheckedContinuation { waiting.append($0) }
        return arrival
    }
    func handoff(to: Spot, name: String) -> DirectionsHandoff {
        DirectionsHandoff(rest: TransitStop(index: 0, id: "here", name: "Here", spot: to, accessible: true, bus: false), to: to, name: name)
    }
    func release() {
        waiting.forEach { $0.resume() }
        waiting = []
    }
    func waitUntilAsked() async {
        for _ in 0..<200 where waiting.isEmpty { await Task.yield() }
    }
}

/// Answers relay requests from memory and remembers which paths were asked for.
private final class RelayStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var paths: [String] = []
    private static let lock = NSLock()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.withLock { Self.paths.append(request.url?.path() ?? "") }
        let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class TripGuideTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)
    private var origin: Spot { Spot(lat: bedford.lat - 0.0045, lon: bedford.lon) }
    private let bedford = Spot(lat: 40.717304, lon: -73.956872)
    private let union = Spot(lat: 40.734673, lon: -73.989951)
    private let park = Spot(lat: 40.7536, lon: -73.9832)
    private let rider = PlanRider(mode: 2)

    private func stop(_ id: String, _ name: String, _ spot: Spot, bus: Bool = false) -> TransitStop {
        TransitStop(index: 0, id: id, name: name, spot: spot, accessible: true, bus: bus)
    }
    private var lRide: TransitRide {
        TransitRide(route: "L", toward: "8 Av", from: stop("L08", "Bedford Av", bedford), to: stop("L03", "14 St-Union Sq", union),
                    path: [bedford, union], scheduledWait: 4, scheduled: 9, wait: 4, minutes: 9)
    }
    /// Skate to Bedford Av, L to Union Sq, skate to Bryant Park.
    private func mixed(_ live: LiveTransit = LiveTransit(), id: String = "skate/L", ride: TransitRide? = nil) -> TripOption {
        TripOption(id: id, kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2)),
            .ride(ride ?? lRide),
            .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0, station: 2))
        ], extraFares: 0)).timed(rider, mode: nil, live: live, at: now)
    }
    private func train(_ route: String, _ calls: [(String, Double)]) -> LiveTrain {
        LiveTrain(route: route, calls: calls.map { .init(stop: $0.0, arrives: now + $0.1 * 60, departs: now + $0.1 * 60) })
    }
    private func live(_ trains: [LiveTrain], feed: String = "gtfs-l", age: Double = 10) -> LiveTransit {
        var live = LiveTransit()
        live.set(SubwayFeed(updated: now - age, trains: trains), for: feed)
        return live
    }
    private func fix(_ spot: Spot, accuracy: Double = 10, age: Double = 0) -> TripFix { TripFix(spot: spot, accuracy: accuracy, time: now - age) }
    private func guide(_ option: TripOption? = nil, rides: FakeRides, alternatives: [TripOption] = [],
                       source: any LiveSource = NoLiveTimes(), clock: (() -> Date)? = nil) -> TripGuide {
        TripGuide(option: option ?? mixed(), alternatives: alternatives, destination: "Bryant Park", live: LiveTransit(),
                  control: rides, source: source, clock: clock ?? { [now] in now })
    }
    private var walking: TripOption {
        TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
            .ride(lRide),
            .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0, station: 2, walking: true))
        ], extraFares: 0)).timed(rider, mode: nil, live: LiveTransit(), at: now)
    }

    // MARK: Feeds

    func testOnlyTheFeedsForTheShownRidesAreRequested() async throws {
        XCTAssertEqual(LiveTransit.feed("L"), "gtfs-l")
        XCTAssertEqual(LiveTransit.feed("Q"), "gtfs-nqrw")
        XCTAssertEqual(LiveTransit.feed("6X"), "gtfs")
        XCTAssertNil(LiveTransit.feed("B61"), "Buses aren't in the subway feeds")
        RelayStub.paths = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RelayStub.self]
        let relay = RelayTransit(base: try XCTUnwrap(URL(string: "https://relay.example")), session: URLSession(configuration: configuration))
        let q = TransitRide(route: "Q", toward: "Coney Island", from: stop("R20", "A", union), to: stop("R11", "B", park),
                            path: [union, park], scheduledWait: 3, scheduled: 6, wait: 3, minutes: 6)
        let result = await relay.update(LiveTransit(), for: [lRide, lRide, q], at: now)
        XCTAssertEqual(Set(RelayStub.paths), ["/v1/subway/gtfs-l", "/v1/subway/gtfs-nqrw", "/v1/alerts"])
        XCTAssertTrue(result.feeds.isEmpty, "A failed request leaves schedule times")
    }

    // MARK: Departures

    func testNextDeparturesAreCatchableTrainsInOrder() {
        let feed = live([
            train("L", [("L08", 1), ("L03", 10)]),   // Gone before the rider is ready
            train("L", [("L08", 9), ("L03", 18)]),
            train("L", [("L08", 3), ("L03", 12)]),
            train("L", [("L08", 15), ("L03", 24)]),
            train("L", [("L08", 15.5), ("L03", 24)]), // The same train twice in a feed
            train("L", [("L03", 6), ("L08", 14)]),   // The other direction
            train("L", [("L08", 21), ("L03", 30)]),
            train("L", [("L08", 27), ("L03", 36)]),
            train("L", [("L08", 5), ("L03", 5)])     // Arrives no later than it leaves: bad data
        ])
        let ready = now + 60
        XCTAssertEqual(feed.departures(for: lRide, after: ready, now: now), [now + 180, now + 540, now + 900])
        XCTAssertEqual(feed.departures(for: lRide, after: ready, now: now, limit: 5).count, 5)
        XCTAssertEqual(live([train("L", [("L08", 9), ("L03", 18)])], age: 900).departures(for: lRide, after: ready, now: now), [],
                       "An old feed falls back to the schedule")
        XCTAssertEqual(LiveTransit().departures(for: lRide, after: ready, now: now), [])
        var buses = LiveTransit()
        let bus = TransitRide(route: "B62", toward: "LIC", from: stop("301", "Bedford", bedford, bus: true), to: stop("302", "X", union, bus: true),
                              path: [bedford, union], scheduledWait: 6, scheduled: 12, wait: 6, minutes: 12)
        // Each B62 lists the exit among its onward calls, so it vouches for the trip (delta audit R1).
        let exit: [LiveBus.Onward] = [.init(stop: "302")]
        buses.set([LiveBus(line: "B62", to: "LIC", at: (now + 600).timeIntervalSince1970, onward: exit),
                   LiveBus(line: "B32", to: "X", at: (now + 300).timeIntervalSince1970),
                   LiveBus(line: "B62", to: "LIC", at: (now + 240).timeIntervalSince1970, onward: exit)], stop: "301", fetched: now)
        XCTAssertEqual(buses.departures(for: bus, after: now, now: now), [now + 240, now + 600])
    }

    func testLeaveByGetsTheRiderToThePlatformInTime() throws {
        let feed = live([train("L", [("L08", 4), ("L03", 13)]), train("L", [("L08", 12), ("L03", 21)]), train("L", [("L08", 18), ("L03", 27)])])
        let option = mixed(feed)
        let skate = try XCTUnwrap(TripLeg.build(option, destination: "Bryant Park").first)
        XCTAssertEqual(skate.minutes, rider.pace.minutes(miles: 0.4, quality: nil, mode: 2), accuracy: 0.001, "SkatePace")
        XCTAssertEqual(skate.stairs, 2, "Stairs kept apart")
        XCTAssertEqual(skate.planned, skate.minutes + 2, accuracy: 0.001)
        let first = try XCTUnwrap(TripTiming.plan(option, live: feed, now: now))
        XCTAssertTrue(first.board.live)
        // The 4-minute train can't be caught after a skate of more than 4 minutes.
        XCTAssertEqual(first.board.departures.first?.departs, now + 720)
        let leave = try XCTUnwrap(first.leaveBy)
        XCTAssertEqual(leave.timeIntervalSince(now), 720 - (skate.planned + TripTiming.platformBuffer) * 60 - LiveTransit.margin, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(leave, now)

        let scheduled = try XCTUnwrap(TripTiming.plan(mixed(), live: LiveTransit(), now: now))
        XCTAssertFalse(scheduled.board.live)
        XCTAssertNil(scheduled.leaveBy, "No made-up departure without live times")
        XCTAssertNil(TripGuideView.departures(scheduled.board, ride: lRide, now: now), "No frequency made up from one wait (delta audit R1)")
        let soon = RideDeparture(departs: now + 120, arrives: now + 660, source: .live, route: "L", toward: "8 Av", run: nil, calls: [], fetched: now)
        XCTAssertEqual(TripGuideView.departures(TripTiming.Board(departures: [soon]), ride: lRide, now: now),
                       "\((now + 120).formatted(date: .omitted, time: .shortened)) · live, in 2 min")
        XCTAssertNil(TripTiming.plan(TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: park, toward: "", miles: 3, minutes: 0))
        ], extraFares: 0)), live: feed, now: now), "Nothing to catch on a skate")
    }

    func testLegsFollowTheItinerary() {
        let change = TransitRide(route: "6", toward: "Pelham Bay", from: stop("635", "14 St-Union Sq", union), to: stop("631", "Grand Central", park),
                                 path: [union, park], scheduledWait: 3, scheduled: 7, wait: 3, minutes: 7)
        let option = TripOption(id: "x", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 3, station: 2)),
            .ride(lRide),
            .move(TransitMove(from: union, to: union, toward: "14 St-Union Sq", miles: 0, minutes: 0, station: 3, inStation: true)),
            .ride(change),
            .move(TransitMove(from: park, to: park, toward: "", miles: 0.1, minutes: 1, station: 2, walking: true))
        ], extraFares: 0))
        let legs = TripLeg.build(option, destination: "Grand Central")
        XCTAssertEqual(legs.map(\.kind), [.skate, .ride, .ride, .walk])
        XCTAssertEqual(legs.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(legs[0].title, "Skate to Bedford Av")
        XCTAssertEqual(legs[1].title, "Board the L toward 8 Av at Bedford Av")
        XCTAssertEqual(legs[2].change, "14 St-Union Sq")
        XCTAssertEqual(legs[3].title, "Walk to Grand Central")
    }

    // MARK: Steps from location

    func testStepsAdvanceFromLocation() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertEqual(trip.index, 0)
        trip.ingest(fix(origin))
        XCTAssertEqual(trip.index, 0, "Still at origin")
        trip.ingest(fix(bedford, accuracy: 300))
        XCTAssertEqual(trip.index, 0, "A fix that could be blocks away says nothing")
        trip.ingest(fix(bedford, age: 120))
        XCTAssertEqual(trip.index, 0, "A late, queued fix is ignored")
        trip.ingest(fix(Spot(lat: bedford.lat + 0.0005, lon: bedford.lon)))
        XCTAssertEqual(trip.index, 1, "About 55 m from the station is there")
        trip.ingest(fix(bedford))
        XCTAssertEqual(trip.index, 1, "Still at the boarding station")
        trip.ingest(fix(Spot(lat: union.lat + 0.001, lon: union.lon)))
        XCTAssertEqual(trip.index, 2, "Out near the stop to get off at")
        XCTAssertTrue(trip.offersSkate, "A guess, so the ride waits for a tap")
        trip.ingest(fix(Spot(lat: park.lat - 0.0003, lon: park.lon)))
        XCTAssertEqual(trip.state, .active, "The destination is the trip monitor's one rule, not this radius")
        trip.reachedDestination()
        XCTAssertEqual(trip.state, .arrived)
        trip.ingest(fix(origin))
        XCTAssertEqual(trip.state, .arrived, "Nothing moves after arrival")
    }

    func testDeniedLocationStillWorksStepByStep() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        trip.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        trip.next()
        XCTAssertTrue(trip.leg.skates)
        XCTAssertFalse(trip.offersSkate, "A tap is certain, so the ride starts")
        XCTAssertTrue(trip.recording)
        trip.next()
        XCTAssertEqual(trip.state, .arrived)
        let first = trip.legs[0]
        XCTAssertEqual(TripTiming.minutesLeft(on: first, fix: nil, started: now - 120, now: now), first.minutes + first.stairs - 2, accuracy: 0.001)
        XCTAssertEqual(TripTiming.minutesLeft(on: first, fix: fix(bedford), started: now, now: now), first.stairs, accuracy: 0.001,
                       "At the entrance, the stairs are still ahead")
        XCTAssertEqual(TripTiming.minutesLeft(on: first, fix: fix(bedford, age: 600), started: now, now: now), first.minutes + first.stairs,
                       accuracy: 0.001, "A fix from ten minutes ago says nothing about now")
    }

    // MARK: Release20-Bluetooth M1 and L5

    /// Walk to the board, then skate: two moves, no train.
    private var walkThenSkate: TripOption {
        TripOption(id: "walk/skate", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 8, walking: true)),
            .move(TransitMove(from: bedford, to: park, toward: "", miles: 2.5, minutes: 14))
        ], extraFares: 0))
    }

    /// L5: location alone never starts a ride. Reaching the skate leg offers Start skating; the tap starts it.
    func testLocationOffersTheRideAndOnlyATapStartsIt() {
        let rides = FakeRides()
        let trip = guide(walkThenSkate, rides: rides)
        trip.begin()
        trip.ingest(fix(bedford))
        XCTAssertEqual(trip.index, 1)
        XCTAssertTrue(rides.boundaries.isEmpty, "No ride from a location fix")
        XCTAssertTrue(trip.offersSkate)
        trip.startSkating()
        XCTAssertEqual(rides.boundaries, [.start])
    }

    /// L5: a start held for a finish still waiting is dropped if the link changes, so a reconnection never starts a ride.
    func testAHeldStartIsDroppedAfterAReconnection() {
        let rides = FakeRides()
        rides.finishWaits = true
        let trip = guide(rides: rides)
        trip.begin()
        trip.next()
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Held while the finish waits")
        rides.reconnect()
        rides.finishFinishing()
        trip.sync()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "A new link: no start without a tap")
        XCTAssertTrue(trip.offersSkate, "One tap away")
    }

    /// L5: and it expires. A finish that lands minutes later doesn't start a ride either.
    func testAHeldStartExpires() {
        let rides = FakeRides()
        rides.finishWaits = true
        var time = now
        let trip = guide(rides: rides, clock: { time })
        trip.begin()
        trip.next()
        trip.next()
        time += 11
        rides.finishFinishing()
        trip.sync()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Too late to count as the tap")
        XCTAssertTrue(trip.offersSkate)
    }

    /// M1: with the phone locked, the wide station radius doesn't end the recording. The step moves on and the trip
    /// offers End ride instead. In the foreground, as before, it ends.
    func testAStationRadiusInTheBackgroundOffersToEndTheRide() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        trip.foreground = false
        trip.ingest(fix(Spot(lat: bedford.lat + 0.0005, lon: bedford.lon)))
        XCTAssertEqual(trip.index, 1, "Guidance moves on")
        XCTAssertEqual(rides.boundaries, [.start], "The ride keeps recording")
        XCTAssertTrue(trip.offersFinish)
        trip.endRide()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Ended by the tap")
        XCTAssertFalse(trip.offersFinish)

        let shown = FakeRides()
        let front = guide(rides: shown)
        front.begin()
        front.ingest(fix(Spot(lat: bedford.lat + 0.0005, lon: bedford.lon)))
        XCTAssertEqual(shown.boundaries, [.start, .finish], "On screen, boarding ends the skate")
    }

    /// M1 through the real board session on its demo link: the recording outlives a background station radius and
    /// ends only on End ride.
    func testTheBoardSessionKeepsRecordingThroughABackgroundStationRadius() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let session = BoardSession(defaults: store)
        session.preview()
        // The demo ride starts an hour back, so its miles pass the speed check.
        session.clock = { .now.addingTimeInterval(-3600) }
        let trip = TripGuide(option: mixed(), alternatives: [], destination: "Bryant Park", live: LiveTransit(),
                             control: session, source: NoLiveTimes(), clock: { [now] in now })
        trip.begin()
        session.clock = { .now }
        let ride = try XCTUnwrap(session.active, "The skate leg records")
        XCTAssertEqual(session.active?.tripID, trip.id)

        trip.foreground = false
        trip.ingest(fix(Spot(lat: bedford.lat + 0.0005, lon: bedford.lon)))
        XCTAssertEqual(trip.index, 1)
        XCTAssertEqual(session.active?.id, ride.id, "Still recording")
        XCTAssertTrue(trip.offersFinish)
        trip.endRide()
        XCTAssertNil(session.active)
        XCTAssertFalse(trip.offersFinish)
    }

    func testArrivingOnItsOwnInTheBackgroundLeavesTheRideToTheRider() {
        let rides = FakeRides()
        let trip = guide(walkThenSkate, rides: rides)
        trip.begin()
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start], "A tap starts the skate")
        trip.foreground = false
        trip.reachedDestination()
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertEqual(rides.boundaries, [.start], "Not ended from the background")
        XCTAssertTrue(trip.offersFinish)
        XCTAssertTrue(trip.recording)
    }

    // MARK: Tracking

    func testLegsRecordAsRidesOfOneTrip() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertEqual(rides.boundaries, [.start])
        XCTAssertEqual(rides.recording?.trip, trip.id)
        XCTAssertEqual(rides.saved.first?.destination, "Bryant Park")
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Boarding ends the skate")
        XCTAssertNil(rides.recording)
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish, .start])
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish, .start, .finish], "Arriving ends the last skate")
        XCTAssertEqual(trip.rides.count, 2)
        XCTAssertEqual(rides.tagged, trip.rides)
        XCTAssertNotNil(rides.saved.last?.end)
    }

    func testBoardNotConnectedStillGuides() {
        let rides = FakeRides()
        rides.connected = false
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertEqual(trip.notice, TripGuide.notConnected)
        XCTAssertTrue(rides.boundaries.isEmpty)
        trip.next()
        trip.next()
        XCTAssertTrue(rides.boundaries.isEmpty)
        // The board comes back during the last skate: offered, not started unasked.
        rides.connected = true
        trip.sync()
        XCTAssertTrue(trip.offersSkate)
        XCTAssertNil(trip.notice)
        trip.startSkating()
        XCTAssertEqual(rides.boundaries, [.start])
        XCTAssertTrue(trip.recording)
    }

    func testAStartThatWaitsOrFailsIsHandled() {
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertFalse(trip.recording)
        rides.finishStarting()
        trip.sync()
        XCTAssertTrue(trip.recording, "Tagged when the mileage reading lands")

        let failing = FakeRides()
        failing.start = .fails
        let other = guide(rides: failing)
        other.begin()
        XCTAssertEqual(other.notice, TripGuide.didNotStart)
        XCTAssertTrue(other.offersSkate)

        // A start that lands after the rider has boarded is ended at once.
        let late = FakeRides()
        late.start = .waits
        let third = guide(rides: late)
        third.begin()
        third.next()
        late.finishStarting()
        third.sync()
        XCTAssertEqual(late.boundaries, [.start, .finish])
        XCTAssertNil(late.recording)
    }

    func testARideAlreadyRecordingBecomesTheFirstLeg() {
        let rides = FakeRides()
        let ride = UUID()
        rides.recording = (ride, nil)
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertTrue(rides.boundaries.isEmpty)
        XCTAssertEqual(trip.rides, [ride])
        let other = UUID()
        rides.recording = (UUID(), other)
        let second = guide(rides: rides)
        second.begin()
        XCTAssertEqual(rides.recording?.trip, other, "Another trip's ride keeps its trip")
    }

    func testEndingTheTripKeepsTheRideRecording() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        trip.end()
        XCTAssertEqual(trip.state, .ended)
        XCTAssertEqual(rides.boundaries, [.start], "Ending guidance doesn't end the ride")
        XCTAssertNotNil(rides.recording)
        XCTAssertNotNil(rides.saved.last?.end)
        trip.next()
        trip.ingest(fix(bedford))
        XCTAssertEqual(trip.index, 0)
    }

    func testAnotherWayCanBeChosenBeforeBoarding() {
        let rides = FakeRides()
        let walk = TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
            .ride(lRide),
            .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0, station: 2, walking: true))
        ], extraFares: 0)).timed(rider, mode: nil, live: LiveTransit(), at: now)
        let trip = guide(rides: rides, alternatives: [walk])
        trip.begin()
        XCTAssertTrue(trip.canSwitch)
        trip.choose(walk)
        XCTAssertEqual(trip.option.id, "walk/L")
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Walking instead ends the skate")
        trip.next()
        XCTAssertFalse(trip.canSwitch, "Not after boarding")
        trip.choose(walk)
        XCTAssertEqual(trip.index, 1)
    }

    func testAQuickGetOffWaitsForTheLastFinish() {
        let rides = FakeRides()
        rides.finishWaits = true
        let trip = guide(rides: rides)
        trip.begin()
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish])
        XCTAssertTrue(rides.awaitingMileage, "The finish waits for its reading")
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "No start while the last ride is still finishing")
        rides.finishFinishing()
        trip.sync()
        XCTAssertEqual(rides.boundaries, [.start, .finish, .start], "The next skate starts once the finish lands")
        XCTAssertTrue(trip.recording)
    }

    func testEndWaitsForAStartInFlight() {
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertTrue(trip.starting, "The view keeps End disabled now")
        rides.finishStarting()
        trip.sync()
        XCTAssertFalse(trip.starting)

        // Arriving while the last leg's start is in flight finishes that ride when it lands.
        let late = FakeRides()
        late.connected = false
        let other = guide(rides: late)
        other.begin()
        other.next()
        other.next()
        late.connected = true
        late.start = .waits
        other.startSkating()
        other.arrive()
        XCTAssertTrue(other.starting)
        late.finishStarting()
        other.sync()
        XCTAssertEqual(late.boundaries, [.start, .finish])
        XCTAssertFalse(other.starting)
    }

    func testAWalkingTripKeepsNoRecord() {
        let rides = FakeRides()
        let walk = TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
            .ride(lRide),
            .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0, station: 2, walking: true))
        ], extraFares: 0)).timed(rider, mode: nil, live: LiveTransit(), at: now)
        let trip = guide(walk, rides: rides)
        trip.begin()
        trip.next(); trip.next(); trip.next()
        XCTAssertEqual(trip.state, .arrived)
        XCTAssertTrue(rides.boundaries.isEmpty)
        XCTAssertTrue(rides.saved.isEmpty, "No ride, so no destination is stored")
    }

    // MARK: Departures

    func testTheCountdownListsOnlyTheChosenTrainsRoute() {
        // Audit M10: from the same two stops, the local leaves sooner but the express arrives first.
        let local = TransitRide(route: "6", toward: "Brooklyn Bridge", from: stop("L08", "Bedford Av", bedford),
                                to: stop("L03", "14 St-Union Sq", union), path: [bedford, union], scheduledWait: 4, scheduled: 12, wait: 4, minutes: 12)
        let feed = live([train("6", [("L08", 8), ("L03", 24)]), train("6X", [("L08", 12), ("L03", 20)])], feed: "gtfs")
        let option = mixed(feed, ride: local)
        XCTAssertEqual(option.rides.first?.route, "6X", "The itinerary takes the earliest arrival")
        let board = TripTiming.board(for: option.rides[0], live: feed, reaching: now, now: now)
        XCTAssertEqual(board.departures.map(\.departs), [now + 720], "The local's 8 min isn't shown for the express")
        XCTAssertEqual(option.leaveBy(from: now), TripTiming.plan(option, live: feed, now: now)?.leaveBy,
                       "The plan card and the departure line give the same leave-by")
    }

    func testOnlyANewerFeedCountsAsNew() {
        let old = live([train("L", [("L08", 12), ("L03", 21)])], age: 30)
        XCTAssertFalse(old.isNewer(than: old), "A failed fetch hands back the feed already held")
        XCTAssertTrue(live([], age: 5).isNewer(than: old))
        XCTAssertFalse(old.isNewer(than: live([], age: 5)), "An older copy from another cache isn't new")
        XCTAssertTrue(old.isNewer(than: LiveTransit()))
    }

    func testThePlanCardAndDepartureLineLeaveAtTheSameTime() {
        let feed = live([train("L", [("L08", 30), ("L03", 39)])])
        let option = mixed(feed)
        let line = TripTiming.plan(option, live: feed, now: now)?.leaveBy
        XCTAssertNotNil(line)
        XCTAssertEqual(option.leaveBy(from: now), line)
        XCTAssertNil(option.leaveBy(from: line! - 30), "Under a minute to go, the card names the departure instead")
    }

    // MARK: Live refresh

    func testRefreshBacksOffWhenTimesDontArrive() async {
        let rides = FakeRides()
        let offline = guide(rides: rides)
        XCTAssertFalse(offline.hasLiveSource)
        let refreshed = await offline.refresh()
        XCTAssertFalse(refreshed, "Schedule only: nothing is fetched")

        let stale = guide(rides: rides, source: FixedLive(live: live([], age: 900)))
        XCTAssertEqual(stale.refreshDelay, 30)
        for _ in 0..<6 { await stale.refresh() }
        XCTAssertEqual(stale.failures, 6)
        XCTAssertEqual(stale.refreshDelay, 300)

        let current = guide(rides: rides, source: FixedLive(live: live([train("L", [("L08", 12), ("L03", 21)])])))
        let fresh = await current.refresh()
        XCTAssertTrue(fresh)
        XCTAssertEqual(current.failures, 0)
        XCTAssertEqual(current.board(for: 1, now: now)?.departures.map(\.departs), [now + 720])
        current.end()
        let afterEnd = await current.refresh()
        XCTAssertFalse(afterEnd, "Nothing is fetched once the trip ends")
    }

    func testARefreshThatBringsNothingNewBacksOff() async {
        let rides = FakeRides()
        let feed = live([train("L", [("L08", 12), ("L03", 21)])])
        let trip = guide(rides: rides, source: FixedLive(live: feed))
        trip.begin()
        let first = await trip.refresh()
        XCTAssertTrue(first)
        // The relay failed: the update hands back the feed already held, which still looks current.
        let repeated = await trip.refresh()
        XCTAssertFalse(repeated, "An old feed that is still current isn't a successful refresh")
        XCTAssertEqual(trip.failures, 1)
        XCTAssertEqual(trip.board(for: 1, now: now)?.departures.map(\.departs), [now + 720], "The cached times stay on screen")

        let newer = guide(rides: rides, source: SteppedLive(feeds: [feed, live([train("L", [("L08", 14), ("L03", 23)])], age: 5)]))
        newer.begin()
        _ = await newer.refresh()
        let changed = await newer.refresh()
        XCTAssertTrue(changed, "A feed with a newer timestamp counts")
        XCTAssertEqual(newer.failures, 0)
    }

    // MARK: Steps and times (S21 §3.7.3 items 1 and 2)

    /// "Board the L toward 8 Av at Bedford Av", "Get off at 14 St–Union Sq · 3 stops", then the exit by its entrance.
    /// Buses use the same words; the step's buttons say stop and bus.
    func testRideStepsReadBoardGetOffExit() {
        let names = ["Bedford Av", "1 Av", "3 Av", "14 St–Union Sq"]
        var ride = TransitRide(route: "L", toward: "8 Av", from: stop("L08", "Bedford Av", bedford), to: stop("L03", "14 St–Union Sq", union),
                               path: (0...200).map { Spot(lat: bedford.lat + (union.lat - bedford.lat) * Double($0) / 200,
                                                         lon: bedford.lon + (union.lon - bedford.lon) * Double($0) / 200) },
                               scheduledWait: 4, scheduled: 9, wait: 4, minutes: 9)
        ride.calls = names.enumerated().map { index, name in
            let share = Double(index) / 3
            return StopCall(stop: "L0\(8 - index)", name: name, spot: Spot(lat: bedford.lat + (union.lat - bedford.lat) * share,
                                                                         lon: bedford.lon + (union.lon - bedford.lon) * share),
                            arrives: now + Double(index) * 180, departs: now + Double(index) * 180)
        }
        // The stairs 40 m north-east of the platform's middle.
        let stairs = Entrance(spot: Spot(lat: union.lat + 0.00025, lon: union.lon + 0.00033), kind: .stairs, entry: true, exit: true)
        var out = TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0, station: 2)
        out.entrance = stairs
        let option = TripOption(id: "steps", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2)), .ride(ride), .move(out)
        ], extraFares: 0))
        let legs = TripLeg.build(option, destination: "Bryant Park")
        XCTAssertEqual(legs.map(\.title), ["Skate to Bedford Av", "Board the L toward 8 Av at Bedford Av", "Exit by the stairs, northeast side"])
        XCTAssertEqual(legs[1].getOff, "Get off at 14 St–Union Sq · 3 stops", "Three stops from four calls, not the 200-point line")
        XCTAssertNil(legs[0].getOff)

        out.entrance = nil
        let plain = TripLeg.build(TripOption(id: "plain", kind: .transit, draft: Itinerary(steps: [.ride(ride), .move(out)], extraFares: 0)),
                                  destination: "Bryant Park")
        XCTAssertEqual(plain[1].title, "Skate to Bryant Park", "No known exit")
        XCTAssertEqual(TripLeg.exitWords(Entrance(spot: union, kind: .elevator, entry: true, exit: true), station: union), "Exit by the elevator",
                       "At the platform's middle, no side")
        XCTAssertNil(TripLeg.exitWords(Entrance(spot: union, kind: .stairs, entry: true, exit: false), station: union), "Entry only")

        let utica = Spot(lat: 40.6689, lon: -73.9311), kings = Spot(lat: 40.6195, lon: -73.9213)
        let bus = TransitRide(route: "B46", toward: "Kings Plaza", from: stop("303", "Utica Av", utica, bus: true),
                              to: stop("304", "Kings Plaza", kings, bus: true), path: [utica, kings], scheduledWait: 6, scheduled: 18,
                              wait: 6, minutes: 18)
        let busLegs = TripLeg.build(TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [.ride(bus)], extraFares: 0)),
                                    destination: "Kings Plaza")
        XCTAssertEqual(busLegs[0].title, "Board the B46 toward Kings Plaza at Utica Av")
        XCTAssertEqual(busLegs[0].getOff, "Get off at Kings Plaza", "No calls, so no stop count is guessed")
    }

    /// Live, live boarding and scheduled each read differently, in words, in the line and to VoiceOver.
    func testScheduledAndLiveTimesAreLabeledDifferently() {
        let at = clockTime(6)
        /// Fetched 20 s before `at`.
        func run(_ source: TimeSource, at: Date? = nil) -> RideDeparture {
            RideDeparture(departs: now + 360, arrives: now + 900, source: source, route: "L", toward: "8 Av", run: nil, calls: [],
                          fetched: source == .scheduled ? nil : (at ?? now) - 20)
        }
        XCTAssertEqual(TripTiming.line(run(.live), now: now), "\(at) · live, in 6 min")
        XCTAssertEqual(TripTiming.line(run(.liveBoarding), now: now), "\(at) · live · arrival scheduled")
        XCTAssertEqual(TripTiming.line(run(.scheduled), now: now), "\(at) · scheduled")
        XCTAssertEqual(TripTiming.line(run(.live, at: now + 330), now: now + 330), "\(at) · live, due now")
        XCTAssertEqual(TripTiming.spoken(run(.live), now: now), "Leaves \(at), live time, in 6 minutes")
        XCTAssertEqual(TripTiming.spoken(run(.liveBoarding), now: now), "Leaves \(at), live departure, scheduled arrival")
        XCTAssertEqual(TripTiming.spoken(run(.scheduled), now: now), "Leaves \(at), scheduled time")

        let scheduled = TripTiming.Board(departures: [run(.scheduled)])
        XCTAssertFalse(scheduled.live)
        XCTAssertTrue(TripTiming.Board(departures: [run(.liveBoarding)]).live)
        XCTAssertEqual(TripGuideView.departures(scheduled, ride: lRide, now: now), "\(at) · scheduled")
        XCTAssertEqual(TripGuideView.spokenDepartures(scheduled, ride: lRide, now: now), "L. Leaves \(at), scheduled time")
        XCTAssertNil(TripGuideView.departures(TripTiming.Board(departures: []), ride: lRide, now: now), "No frequency made up")
        XCTAssertEqual(TripGuideView.spokenDepartures(TripTiming.Board(departures: []), ride: lRide, now: now), "L, no times known")
        XCTAssertEqual(TripGuideView.rideTimes(run(.live, at: now + 400), now: now + 400).text, "Arrive \(clockTime(15)) · live")
        XCTAssertEqual(TripGuideView.rideTimes(run(.scheduled), now: now + 400).spoken, "Arrives \(clockTime(15)), scheduled time")
        XCTAssertEqual(TripGuideView.rideTimes(run(.liveBoarding, at: now + 400), now: now + 400).text,
                       "Arrive \(clockTime(15)) · arrival scheduled")

        // The mark beside the time is the first time's own source: never Live beside a scheduled
        // time, never Scheduled beside no time at all. Stale live data is an estimate with its age, never relabelled
        // scheduled.
        XCTAssertEqual(TripTiming.Board(departures: [run(.scheduled), run(.live)]).mark(now: now), .scheduled)
        XCTAssertEqual(TripTiming.Board(departures: [run(.live), run(.scheduled)]).mark(now: now), .live)
        XCTAssertEqual(TripTiming.Board(departures: [run(.liveBoarding)]).mark(now: now), .liveBoarding)
        XCTAssertNil(TripTiming.Board(departures: [run(.live)]).mark(now: now + LiveTransit.staleAfter))
        XCTAssertNil(TripTiming.Board(departures: []).mark(now: now), "No times, no source")
        // VoiceOver hears the whole card, the later runs and the platform time included.
        let two = TripTiming.Board(departures: [run(.scheduled), RideDeparture(departs: now + 600, arrives: now + 1140, source: .scheduled,
                                                                                route: "L", toward: "8 Av", run: nil, calls: [], fetched: nil)])
        XCTAssertEqual(TripGuideView.spokenCountdown(two, ride: lRide, reaching: now + 240, now: now),
                       "L. Leaves \(at), scheduled time. Then \(clockTime(10)). You’ll reach the platform about \(clockTime(4)).")
        // The age is said as it is shown.
        XCTAssertEqual(TripGuideView.rideTimes(run(.live, at: now + 400), now: now + 580).text, "Arrive \(clockTime(15)) · live · 3 min ago")
        XCTAssertEqual(TripGuideView.rideTimes(run(.live, at: now + 400), now: now + 580).spoken,
                       "Arrives \(clockTime(15)), live time from 3 minutes ago")
        XCTAssertEqual(TripTiming.spoken(run(.liveBoarding), now: now + 180),
                       "Leaves \(at), live departure from 3 minutes ago, scheduled arrival")
    }

    // MARK: Live through the ride (S23)

    private struct Rig {
        let trip: TripGuide
        let trips: TripSession
        let source: LiveAnswers
        let clock: TestClock
        let alerts: FakeAlerts
        let speech: FakeSpeech
        let host: FakeTripHost
        let watch: FakeWatch
        let location: FakeLocation
    }

    /// A guided trip whose L at Bedford Av (trip T1) leaves 9 min after the start and reaches Union Sq at 18, on a
    /// clock the test moves. Nothing is fetched until the trip's own timer or the foreground asks.
    private func rig(_ option: TripOption? = nil, first: LiveTransit? = nil, voice: Bool = true,
                     held: (any LiveSource)? = nil, alternatives: [TripOption] = []) throws -> Rig {
        let suite = "live-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock()
        clock.now = now
        let start = first ?? live([t1(late: 0)])
        let source = LiveAnswers(start)
        let trip = TripGuide(option: option ?? mixed(), alternatives: alternatives, destination: "Bryant Park", live: start,
                             control: FakeRides(), source: held ?? source, clock: { clock.now })
        let speech = FakeSpeech(), host = FakeTripHost(), watch = FakeWatch(), alerts = FakeAlerts(), location = FakeLocation()
        let turns = TurnVoice(output: speech, defaults: defaults)
        turns.set(on: voice)
        let trips = TripSession(location: location, voice: turns, activity: TripActivity(host: host, ride: nil), watch: watch,
                                store: TripStore(url: nil), defaults: defaults, alerts: alerts, clock: { clock.now })
        trips.loadSchedule = { nil }
        trips.start(trip, routes: [:], navigator: .coast)
        return Rig(trip: trip, trips: trips, source: source, clock: clock, alerts: alerts, speech: speech, host: host, watch: watch,
                   location: location)
    }

    /// T1, `late` minutes late into Union Sq.
    private func t1(late: Double, leaves: Double = 9) -> LiveTrain {
        train("L", [("L08", leaves), ("L03", 18 + late)], trip: "T1")
    }

    /// The L feed as fetched `minutes` after the start.
    private func feed(at minutes: Double, _ trains: [LiveTrain]) -> LiveTransit { live(trains, age: 5 - minutes * 60) }

    /// Moves the clock to `minutes` after the start, with `feed` as the relay's next answer, and lets the trip's timer
    /// run, as it would on its own.
    private func pass(_ rig: Rig, to minutes: Double, feed: LiveTransit? = nil) async {
        if let feed { rig.source.answer = feed }
        rig.clock.now = now + minutes * 60
        rig.trips.wakeUp()
        await rig.trips.fetching?.value
        await rig.trips.checking?.value
    }

    private func clockTime(_ minutes: Double) -> String { (now + minutes * 60).formatted(date: .omitted, time: .shortened) }

    /// The rider reaches the platform 8 min in and boards T1, the trip's last train.
    private func board(_ rig: Rig) async {
        rig.clock.now = now + 480
        rig.trips.next()
        XCTAssertEqual(rig.trip.leg.kind, .ride)
        XCTAssertNil(rig.trip.nextRide, "The trip's last train")
        await pass(rig, to: 8, feed: feed(at: 8, [t1(late: 0)]))
    }

    /// S23: on board the last train, live times keep coming. A later feed with T1 6 min late moves the arrival and the
    /// S22 end deadline by 6 min. Off the train, nothing more is fetched.
    func testLiveKeepsRefreshingAfterBoardingUntilExit() async throws {
        let rig = try rig()
        await board(rig)
        XCTAssertEqual(rig.source.asked, 1, "On board, the times are still fetched")
        XCTAssertEqual(rig.trip.rideArrival(now: rig.clock.now), now + 18 * 60)
        let before = try XCTUnwrap(rig.trips.deadline)

        await pass(rig, to: 10, feed: feed(at: 10, [t1(late: 6)]))
        XCTAssertEqual(rig.source.asked, 2)
        XCTAssertEqual(rig.trip.rideArrival(now: rig.clock.now), now + 24 * 60, "Six minutes late")
        let after = try XCTUnwrap(rig.trips.deadline)
        XCTAssertEqual(after.timeIntervalSince(before), 360, accuracy: 1, "The S22 end deadline moves with the arrival")
        XCTAssertEqual(rig.watch.sent.last?.transit?.source, "live")

        rig.clock.now = now + 24 * 60
        rig.trips.next()
        XCTAssertEqual(rig.trip.leg.kind, .skate)
        XCTAssertNil(rig.trips.refreshAt, "Off the last train")
        await pass(rig, to: 30)
        XCTAssertEqual(rig.source.asked, 2, "Nothing more is fetched")
    }

    /// S23: coming back to the screen fetches at once, without waiting for the 30 s timer.
    func testForegroundRefreshesImmediately() async throws {
        let rig = try rig()
        XCTAssertEqual(rig.trips.refreshAt, now + 30, "The plan's times are fresh at the start")
        rig.trips.resignedActive()
        rig.source.answer = feed(at: 0.15, [t1(late: 0)])
        rig.clock.now = now + 10
        rig.trips.becameActive()
        await rig.trips.fetching?.value
        XCTAssertEqual(rig.source.asked, 1, "Fetched on return, 20 s before the timer")
        XCTAssertEqual(rig.trips.refreshAt, now + 40, "The timer starts again from that fetch")
    }

    /// An ended trip leaves no fetch, no Apple check and no wake behind, and the fetch it
    /// cancelled doesn't clear a later one's.
    func testAnEndedTripLeavesNoRefreshBehind() async throws {
        let rig = try rig()
        await pass(rig, to: 1, feed: feed(at: 1, [t1(late: 0)]))
        rig.clock.now = now + 120
        rig.trips.wakeUp()
        let old = try XCTUnwrap(rig.trips.fetching, "A fetch in flight")
        rig.trips.end()
        XCTAssertNil(rig.trips.fetching, "The ended trip's fetch is cancelled")
        XCTAssertNil(rig.trips.checking)
        XCTAssertNil(rig.trips.refreshAt)
        XCTAssertNil(rig.trips.wakeAt, "Nothing wakes for a trip ended by hand")
        await old.value
        XCTAssertNil(rig.trips.wakeAt, "The cancelled fetch arms nothing when it returns")
    }

    /// With live times, the Watch says Exit a minute before the train's live arrival. A train the
    /// feed shows running late stays Ride: the late train never leads to getting off early.
    func testOnlyALiveArrivalSaysExit() async throws {
        let late = try rig()
        await board(late)
        await pass(late, to: 17.2, feed: feed(at: 17.2, [t1(late: 4)]))
        XCTAssertEqual(late.watch.sent.last?.transit?.source, "live")
        XCTAssertEqual(late.watch.sent.last?.transit?.action, "Ride", "Four minutes late: not yet")
        let onTime = try rig()
        await board(onTime)
        await pass(onTime, to: 17.2, feed: feed(at: 17.2, [t1(late: 0)]))
        XCTAssertEqual(onTime.watch.sent.last?.transit?.source, "live")
        XCTAssertEqual(onTime.watch.sent.last?.transit?.action, "Exit")
    }

    /// The L calls at 1 Av at 12 and 3 Av at 14 between Bedford Av at 9 and Union Sq at 18. The
    /// rider boards on those scheduled times; before it leaves, the feed has T1 four minutes late from 1 Av on. A fresh
    /// exit time alone never names a stop between: only the train's own current calls do, and then the one still ahead
    /// (1 Av at 16), never the one the old times put next (3 Av). A later feed with only the exit leaves it "about".
    func testALiveExitTimeAloneNeverNamesTheNextStop() async throws {
        func call(_ stop: String, _ name: String, _ share: Double, _ minutes: Double) -> StopCall {
            StopCall(stop: stop, name: name, spot: Spot(lat: bedford.lat + (union.lat - bedford.lat) * share,
                                                        lon: bedford.lon + (union.lon - bedford.lon) * share),
                     arrives: now + minutes * 60, departs: now + minutes * 60)
        }
        var ride = lRide
        ride.scheduledDeparts = now + 9 * 60
        ride.scheduledArrives = now + 18 * 60
        ride.calls = [call("L08", "Bedford Av", 0, 9), call("L06", "1 Av", 0.3, 12), call("L05", "3 Av", 0.6, 14),
                      call("L03", "14 St-Union Sq", 1, 18)]
        let rig = try rig(mixed(ride: ride), first: live([]))
        rig.clock.now = now + 480
        rig.trips.next()
        XCTAssertEqual(rig.trip.leg.kind, .ride)
        await pass(rig, to: 8, feed: feed(at: 8, []))
        XCTAssertEqual(rig.watch.sent.last?.transit?.source, "scheduled")

        let late = train("L", [("L08", 9), ("L06", 16), ("L05", 18), ("L03", 22)], trip: "T1")
        await pass(rig, to: 8.5, feed: feed(at: 8.5, [late]))
        XCTAssertEqual(rig.trip.boardedRun?.arrives, now + 22 * 60, "The delay reached the ride")
        await pass(rig, to: 13, feed: feed(at: 13, [late]))
        var sent = try XCTUnwrap(rig.watch.sent.last?.transit)
        XCTAssertEqual(sent.source, "live")
        XCTAssertEqual(sent.next, "1 Av", "Its own current call: 1 Av is still ahead")
        XCTAssertNil(sent.nextAbout)
        XCTAssertEqual(sent.action, "Ride")

        // The next feed has T1 only at the stop to get off.
        await pass(rig, to: 14, feed: feed(at: 14, [train("L", [("L03", 22)], trip: "T1")]))
        sent = try XCTUnwrap(rig.watch.sent.last?.transit)
        XCTAssertEqual(sent.source, "live")
        XCTAssertEqual(sent.arrives, now + 22 * 60)
        XCTAssertNil(sent.next, "The exit's time alone doesn't place the train")
        XCTAssertEqual(sent.nextAbout, "1 Av", "By the run's last known calls, as an estimate")
        XCTAssertEqual(sent.action, "Ride")
    }

    /// A fetch cancelled by the trip's end that returns after the next trip began leaves
    /// that trip's own fetch in flight, so no second one starts beside it.
    func testACancelledFetchLeavesTheNextTripsFetchAlone() async throws {
        let first = HeldAnswers(live([t1(late: 0)]))
        let rig = try rig(held: first)
        rig.trips.becameActive()
        let old = try XCTUnwrap(rig.trips.fetching)
        await first.waitUntilHeld(1)
        XCTAssertEqual(first.held, 1)
        rig.trips.end()
        rig.trips.close()

        let second = HeldAnswers(live([t1(late: 0)]))
        let next = TripGuide(option: mixed(), alternatives: [], destination: "Bryant Park", live: live([t1(late: 0)]),
                             control: FakeRides(), source: second, clock: { [clock = rig.clock] in clock.now })
        rig.trips.start(next, routes: [:], navigator: .coast)
        rig.trips.becameActive()
        let current = try XCTUnwrap(rig.trips.fetching)
        await second.waitUntilHeld(1)
        XCTAssertEqual(second.held, 1)

        first.release()
        await old.value
        XCTAssertNotNil(rig.trips.fetching, "The new trip's fetch is still in flight")
        second.release()
        await current.value
        XCTAssertNil(rig.trips.fetching)
    }

    /// S23: in a pocket, with the scene in the background and location keeping Coast running, the trip's own timer
    /// keeps fetching, and the Lock Screen and Watch get the new time.
    func testBackgroundTripStillRefreshes() async throws {
        let rig = try rig()
        rig.trips.resignedActive()
        XCTAssertTrue(rig.location.running, "Location updates keep Coast running")
        XCTAssertEqual(rig.trips.wakeAt, now + 30, "The refresh rides on the trip's one timer")
        await pass(rig, to: 0.5, feed: feed(at: 0.5, [t1(late: 1, leaves: 10)]))
        XCTAssertEqual(rig.source.asked, 1)
        XCTAssertEqual(rig.trip.aim?.departs, now + 600, "The aimed run follows its train")
        XCTAssertEqual(rig.host.updates.last?.note, "L \(clockTime(10)) · live")
        XCTAssertEqual(rig.trips.wakeAt, now + 60, "And the next fetch is armed")
        await pass(rig, to: 1, feed: feed(at: 1, [t1(late: 1, leaves: 10)]))
        XCTAssertEqual(rig.source.asked, 2)
    }

    /// S23: a 6 min slip on board is said once, by voice, one haptic, the Lock Screen and the Watch. A 1 min slip,
    /// the same 6 min again and one more minute are not.
    func testBigDelayAnnouncedOnceSmallJitterNot() async throws {
        let rig = try rig()
        await board(rig)
        let alerted = rig.host.alerts.count
        await pass(rig, to: 9, feed: feed(at: 9, [t1(late: 1)]))
        XCTAssertTrue(rig.alerts.haptics.isEmpty, "A minute is jitter")
        XCTAssertEqual(rig.host.alerts.count, alerted)
        let said = rig.speech.said.count, taps = rig.watch.taps.count

        await pass(rig, to: 10, feed: feed(at: 10, [t1(late: 6)]))
        let text = "L running 6 min late · arrive \(clockTime(24))"
        XCTAssertEqual(Array(rig.speech.said.dropFirst(said)), ["L running 6 min late, arrive \(clockTime(24))"])
        XCTAssertEqual(rig.alerts.haptics, [false], "One warning haptic")
        XCTAssertEqual(rig.host.alerts.count, alerted + 1, "One Lock Screen alert")
        XCTAssertEqual(rig.host.updates.last?.note, text)
        XCTAssertEqual(rig.trips.rerouteNote, text)
        XCTAssertEqual(rig.watch.taps.dropFirst(taps).map(\.kind), [.alert], "One tap on the Watch")

        await pass(rig, to: 11, feed: feed(at: 11, [t1(late: 6)]))
        await pass(rig, to: 12, feed: feed(at: 12, [t1(late: 7)]))
        XCTAssertEqual(rig.speech.said.count, said + 1, "Said once")
        XCTAssertEqual(rig.alerts.haptics.count, 1)
        XCTAssertEqual(rig.host.alerts.count, alerted + 1)
        XCTAssertEqual(rig.watch.taps.count, taps + 1)
    }

    /// S23: before boarding, the train aimed for slipping 4 min is said once too. With turn voice off it isn't spoken
    /// and the Lock Screen doesn't alert, as for muted turns, but the haptic, the note and the Watch tap still come.
    func testAnAimedTrainsSlipIsSaidOnceEvenWithVoiceOff() async throws {
        let rig = try rig(voice: false)
        let taps = rig.watch.taps.count
        await pass(rig, to: 1, feed: feed(at: 1, [train("L", [("L08", 13), ("L03", 22)], trip: "T1")]))
        let text = "L running 4 min late · leaves \(clockTime(13))"
        XCTAssertEqual(rig.trip.aim?.departs, now + 13 * 60)
        XCTAssertEqual(rig.host.updates.last?.note, text)
        XCTAssertEqual(rig.alerts.haptics, [false])
        XCTAssertTrue(rig.speech.said.isEmpty, "Voice off")
        // Voice off mutes the voice only: the alert reaches the Lock Screen and the Watch.
        XCTAssertEqual(rig.host.alerts.count, 1, "The Lock Screen alert, with voice off")
        XCTAssertEqual(rig.watch.taps.dropFirst(taps).map(\.kind), [.alert])
        await pass(rig, to: 2, feed: feed(at: 2, [train("L", [("L08", 13.5), ("L03", 22)], trip: "T1")]))
        XCTAssertEqual(rig.alerts.haptics.count, 1, "Half a minute more is jitter")
    }

    /// On board in a pocket in Low Power Mode, live times come every 2 min, not 30 s, as Apple asks
    /// apps to reduce activity then. Turning it on mid-ride re-times the next fetch at once, from the last one. Back on
    /// screen, or with it off, 30 s as before.
    func testLowPowerSlowsTheRidesRefreshInAPocket() async throws {
        let rig = try rig()
        var low = false
        rig.trips.lowPower = { low }
        await board(rig)
        XCTAssertEqual(rig.trips.refreshAt, now + 8 * 60 + 30)
        let asked = rig.source.asked
        rig.trips.resignedActive()
        XCTAssertEqual(rig.trips.refreshAt, now + 8 * 60 + 30, "Low Power is off")
        low = true
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        let slowed = now + 8 * 60 + TripSession.lowPowerEvery
        for _ in 0..<50 where rig.trips.refreshAt != slowed { await Task.yield() }
        XCTAssertEqual(rig.trips.refreshAt, slowed, "Re-timed from the last fetch when Low Power turns on")
        await pass(rig, to: 9.5, feed: feed(at: 9.5, [t1(late: 0)]))
        XCTAssertEqual(rig.source.asked, asked, "Not fetched at 30 s")
        await pass(rig, to: 10, feed: feed(at: 10, [t1(late: 0)]))
        XCTAssertEqual(rig.source.asked, asked + 1)
        XCTAssertEqual(rig.trips.refreshAt, now + 10 * 60 + TripSession.lowPowerEvery)
        // Back on screen half a minute later: fetched at once, with a newer feed, then every 30 s.
        rig.source.answer = feed(at: 10.5, [t1(late: 0)])
        rig.clock.now = now + 10.5 * 60
        rig.trips.becameActive()
        await rig.trips.fetching?.value
        XCTAssertEqual(rig.source.asked, asked + 2)
        XCTAssertEqual(rig.trips.refreshAt, now + 10.5 * 60 + 30, "On screen, 30 s")
    }

    /// In Low Power Mode with Coast already off screen, the walk to the platform keeps 30 s,
    /// and stepping onto the train re-times the next fetch to 2 min from the last one at once, not after the walk's
    /// short timer has fired.
    func testEnteringARideInAPocketInLowPowerSlowsAtOnce() async throws {
        let rig = try rig()
        rig.trips.lowPower = { true }
        rig.trips.resignedActive()
        XCTAssertEqual(rig.trips.refreshAt, now + 30, "On the way, not yet a ride")
        await pass(rig, to: 1, feed: feed(at: 1, [t1(late: 0)]))
        XCTAssertEqual(rig.trips.refreshAt, now + 90)
        rig.clock.now = now + 72
        rig.trips.next()
        XCTAssertEqual(rig.trip.leg.kind, .ride)
        XCTAssertEqual(rig.trips.refreshAt, now + 60 + TripSession.lowPowerEvery, "Two minutes from the last fetch")
        let asked = rig.source.asked
        await pass(rig, to: 2.9, feed: feed(at: 2.9, [t1(late: 0)]))
        XCTAssertEqual(rig.source.asked, asked, "Not at the walk's 30 s")
    }

    /// Once the rider hands the rest of the trip to Apple Maps, Coast stops fetching its own runs and
    /// says nothing of them, no voice, haptic, Lock Screen alert or Watch tap, as the rider follows Apple's lines. Back
    /// in Coast, it fetches at once and speaks of its own train again.
    func testAHandoffToAppleSilencesCoastsOwnRuns() async throws {
        let rig = try rig()
        let apple = FakeApple()
        rig.trips.apple = apple
        apple.arrival = rig.trip.doorArrival(now: now + 30) - 6 * 60
        await pass(rig, to: 0.5, feed: feed(at: 0.5, [t1(late: 0)]))
        XCTAssertEqual(rig.trips.appleFaster, 6)
        await rig.trips.openAppleTransit(opener: FakeOpener())
        XCTAssertEqual(rig.trips.navigator, .apple)
        XCTAssertNil(rig.trips.appleFaster, "The offer was taken")
        let asked = rig.source.asked, taps = rig.watch.taps.count, alerts = rig.host.alerts.count, said = rig.speech.said
        await pass(rig, to: 1, feed: feed(at: 1, [train("L", [("L08", 13), ("L03", 22)], trip: "T1")]))
        await pass(rig, to: 3, feed: feed(at: 3, [train("L", [("L08", 13), ("L03", 22)], trip: "T1")]))
        XCTAssertEqual(rig.source.asked, asked, "No polling while Apple guides the rest of the trip")
        XCTAssertNil(rig.trips.refreshAt)
        XCTAssertEqual(rig.speech.said, said, "Nothing said")
        XCTAssertTrue(rig.alerts.haptics.isEmpty)
        XCTAssertEqual(rig.host.alerts.count, alerts)
        XCTAssertEqual(rig.watch.taps.count, taps)
        XCTAssertNil(rig.trips.rerouteNote)

        // Apple's way changes at Bedford Av too. A fix there moves the trip to the train, but
        // the rider never chose Coast's train: Apple keeps the trip, nothing is said or fetched, and the Watch shows no
        // Coast action for it.
        rig.location.onFixes?([TripFix(spot: bedford, accuracy: 10, time: rig.clock.now)])
        XCTAssertEqual(rig.trip.leg.kind, .ride)
        XCTAssertEqual(rig.trips.navigator, .apple, "Still Apple's")
        XCTAssertTrue(rig.trips.restInMaps, "The phone's step card shows Maps has the rest, with no step haptic or announcement")
        XCTAssertEqual(rig.speech.said, said, "Coast's boarding words aren't said")
        XCTAssertNil(rig.trips.refreshAt)
        await pass(rig, to: 4, feed: feed(at: 4, [train("L", [("L08", 13), ("L03", 22)], trip: "T1")]))
        XCTAssertEqual(rig.source.asked, asked, "Still no polling")
        let shown = try XCTUnwrap(rig.watch.sent.last)
        XCTAssertNil(shown.transit, "No Coast transit card or action")
        XCTAssertEqual(shown.text, "Rest of trip in Apple Maps")
        XCTAssertEqual(rig.trips.state.text, "Rest of trip in Apple Maps")
        XCTAssertTrue(rig.alerts.haptics.isEmpty)

        rig.trips.followInCoast()
        await rig.trips.fetching?.value
        XCTAssertEqual(rig.trips.navigator, .coast)
        XCTAssertFalse(rig.trips.restInMaps)
        XCTAssertEqual(rig.source.asked, asked + 1, "Back in Coast: fetched at once")
        XCTAssertEqual(rig.alerts.haptics, [false], "and its own train's slip is said again")
        XCTAssertNotNil(rig.trips.refreshAt)
        XCTAssertNotNil(rig.watch.sent.last?.transit?.action, "Coast's card again")
    }

    /// A check of Apple's time already out when the rider hands the rest of the trip to Apple Maps never
    /// brings the "faster" offer back, and a fetch already out then starts no new check.
    func testAHandoffToAppleDropsTheChecksAlreadyOut() async throws {
        let checked = try rig()
        let apple = HeldApple(checked.trip.doorArrival(now: now + 30) - 6 * 60)
        checked.trips.apple = apple
        // As `pass` does, without waiting on the check this test holds.
        checked.source.answer = feed(at: 0.5, [t1(late: 0)])
        checked.clock.now = now + 30
        checked.trips.wakeUp()
        await checked.trips.fetching?.value
        let check = try XCTUnwrap(checked.trips.checking)
        await apple.waitUntilAsked()
        await checked.trips.openAppleTransit(opener: FakeOpener())
        XCTAssertEqual(checked.trips.navigator, .apple)
        apple.release()
        await check.value
        XCTAssertNil(checked.trips.appleFaster, "Apple already has the trip")

        let first = HeldAnswers(live([t1(late: 0)]))
        let fetching = try rig(held: first)
        let quiet = FakeApple()
        quiet.arrival = fetching.trip.doorArrival(now: now + 30) - 6 * 60
        fetching.trips.apple = quiet
        fetching.trips.becameActive()
        let fetch = try XCTUnwrap(fetching.trips.fetching)
        await first.waitUntilHeld(1)
        await fetching.trips.openAppleTransit(opener: FakeOpener())
        first.release()
        await fetch.value
        await fetching.trips.checking?.value
        XCTAssertTrue(quiet.asked.isEmpty, "No check once Apple guides the rest")
        XCTAssertNil(fetching.trips.appleFaster)
    }

    /// Off screen the haptic can't play, so in a pocket the Lock Screen alert carries a live
    /// notice even with turn voice off. On screen it goes too, as muted turns' alerts do.
    func testADelayInAPocketAlertsTheLockScreenEvenWithVoiceOff() async throws {
        let rig = try rig(voice: false)
        rig.trips.resignedActive()
        await pass(rig, to: 1, feed: feed(at: 1, [train("L", [("L08", 13), ("L03", 22)], trip: "T1")]))
        XCTAssertEqual(rig.host.alerts.count, 1, "The Live Activity alert is what the rider feels")
        XCTAssertTrue(rig.speech.said.isEmpty, "Still no voice")
        rig.trips.becameActive()
        await rig.trips.fetching?.value
        await pass(rig, to: 2, feed: feed(at: 2, [train("L", [("L08", 17), ("L03", 26)], trip: "T1")]))
        XCTAssertEqual(rig.alerts.haptics.count, 2, "On screen, the haptic")
        XCTAssertEqual(rig.host.alerts.count, 2, "and the Lock Screen alert, as for muted turns")
    }

    /// S23: underground the last live data stays, with its age. At 4 min it says "live · 4 min ago".
    /// past 5 min it is never relabelled scheduled. A run the timetable doesn't have, like T1 here, says "about" with
    /// the time last seen, on the phone and the Lock Screen, and the Watch gets no source word. The Lock Screen's stale
    /// date is the feed's expiry, and the trip's timer wakes for that moment with no fix and no fetch needed.
    func testStaleLiveBecomesAnAgedEstimateNeverScheduled() async throws {
        let at = clockTime(6)
        func run(age: Double) -> RideDeparture {
            RideDeparture(departs: now + 360, arrives: now + 900, source: .live, route: "L", toward: "8 Av", run: nil, calls: [],
                          fetched: now - age)
        }
        XCTAssertEqual(TripTiming.line(run(age: 30), now: now), "\(at) · live, in 6 min")
        XCTAssertEqual(TripTiming.line(run(age: 240), now: now), "\(at) · live · 4 min ago")
        XCTAssertEqual(TripTiming.line(run(age: 360), now: now), "about \(at) · last seen 6 min ago")
        XCTAssertEqual(TripTiming.spoken(run(age: 240), now: now), "Leaves \(at), live time from 4 minutes ago")
        XCTAssertEqual(TripTiming.spoken(run(age: 360), now: now), "Leaves about \(at), estimate last seen 6 minutes ago")
        XCTAssertNil(TripTiming.shownSource(run(age: 360), now: now), "Neither live nor scheduled")
        XCTAssertEqual(TripTiming.leaveText(now + 120, for: run(age: 360), now: now),
                       "Leave by \(clockTime(2)) (estimate)")

        let rig = try rig()
        await board(rig)
        let fetched = now + 8 * 60 - 5
        let stale = fetched + LiveTransit.staleAfter
        // No signal: the relay can't be reached and the last feed comes back.
        await pass(rig, to: 12)
        XCTAssertEqual(rig.source.asked, 2)
        XCTAssertEqual(rig.host.staleDates.last ?? nil, stale, "The Lock Screen's live time goes stale with the feed")
        let boarded = try XCTUnwrap(rig.trip.boardedRun)
        XCTAssertEqual(TripGuideView.rideTimes(boarded, now: rig.clock.now).text, "Arrive \(clockTime(18)) · live · 4 min ago")
        XCTAssertEqual(rig.host.updates.last?.note, "Arrive \(clockTime(18)) · live")
        XCTAssertEqual(rig.watch.sent.last?.transit?.source, "live")
        // The Watch learns when the live time was fetched, so it ages it on its own if the phone
        // goes quiet.
        XCTAssertEqual(rig.watch.sent.last?.transit?.fetched, fetched)
        XCTAssertEqual(rig.trips.wakeAt, stale, "The timer wakes when the time stops being live")

        rig.clock.now = stale
        rig.trips.wakeUp()
        XCTAssertEqual(rig.source.asked, 2, "Before the backed-off fetch")
        let shown = try XCTUnwrap(rig.trip.shownArrival(now: rig.clock.now))
        XCTAssertEqual(TripGuideView.rideTimes(shown, now: rig.clock.now).text, "Arrive about \(clockTime(18)) · last seen 5 min ago")
        XCTAssertEqual(TripGuideView.rideTimes(shown, now: rig.clock.now).spoken,
                       "Arrives about \(clockTime(18)), estimate last seen 5 minutes ago")
        let seen = fetched.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(rig.host.updates.last?.note, "Arrive about \(clockTime(18)) · last seen \(seen)", "Never scheduled, never live")
        XCTAssertNil(rig.watch.sent.last?.transit?.source, "No word rather than a wrong one")
        XCTAssertEqual(rig.watch.sent.last?.transit?.arrives, now + 18 * 60)
        XCTAssertEqual(rig.watch.sent.last?.transit?.fetched, fetched, "The Watch says when it was last seen")
        XCTAssertEqual(rig.trip.rideArrival(now: rig.clock.now), now + 18 * 60, "The deadline keeps the last live arrival")
    }

    // MARK: Apple re-check (S21 §3.7.1 item 5)

    /// Before boarding, at a re-time and at most once per 2 min, Apple's transit time from here is asked. 5 min or more
    /// sooner is offered; only a tap opens Maps; aboard, the offer goes and Apple isn't asked again.
    func testAppleFasterIsOfferedBeforeBoardingAndOnlyATapOpensIt() async throws {
        let rig = try rig()
        let apple = FakeApple()
        rig.trips.apple = apple
        let door = rig.trip.doorArrival(now: now + 30)
        apple.arrival = door - 4 * 60
        await pass(rig, to: 0.5, feed: feed(at: 0.5, [t1(late: 0)]))
        XCTAssertEqual(apple.asked.count, 1)
        XCTAssertNil(rig.trips.appleFaster, "4 min sooner isn't enough")

        apple.arrival = door - 6 * 60
        await pass(rig, to: 1, feed: feed(at: 1, [t1(late: 0)]))
        XCTAssertEqual(apple.asked.count, 1, "Not again within 2 min")
        await pass(rig, to: 2.6, feed: feed(at: 2.6, [t1(late: 0)]))
        XCTAssertEqual(apple.asked.count, 2)
        XCTAssertEqual(rig.trips.appleFaster, 6)
        XCTAssertEqual(TripGuideView.appleText(6), "Apple Maps now 6 min faster · Open in Maps")
        XCTAssertEqual(rig.trips.navigator, .coast, "Never switched on its own")

        let opener = FakeOpener()
        await rig.trips.openAppleTransit(opener: opener)
        XCTAssertEqual(opener.opened.count, 1)
        XCTAssertEqual(opener.opened.last?.mode, .transit)
        XCTAssertEqual(rig.trips.navigator, .apple)
        rig.trips.followInCoast()

        await board(rig)
        XCTAssertNil(rig.trips.appleFaster, "Aboard, the offer goes")
        await pass(rig, to: 12, feed: feed(at: 12, [t1(late: 0)]))
        XCTAssertEqual(apple.asked.count, 2, "Apple isn't asked once aboard")
    }

    /// VoiceOver reads another way as one element: how it starts, its lines, the first time with
    /// its source, and its minutes.
    func testAnotherWayIsReadWhole() throws {
        let feed = live([train("L", [("L08", 12), ("L03", 21)])])
        let way = walking
        let first = TripTiming.plan(way, live: feed, now: now)
        let minutes = Int(way.minutes.rounded())
        XCTAssertEqual(TripGuideView.otherWayLabel(way, first: first, now: now),
                       "Walk, L train. L. Leaves \(clockTime(12)), live time, in 12 minutes. \(minutes) minutes")
        XCTAssertEqual(TripGuideView.otherWayLabel(mixed(), first: TripTiming.plan(mixed(), live: LiveTransit(), now: now), now: now),
                       "Skate, L train. L, no times known. \(Int(mixed().minutes.rounded())) minutes")
    }

    /// "Apple Maps now 6 min faster" compared Apple with the way the rider was on. Switching to
    /// another way drops it until Apple's next answer is compared with the new way.
    func testSwitchingWaysDropsTheAppleOffer() async throws {
        let rig = try rig(alternatives: [walking])
        let apple = FakeApple()
        rig.trips.apple = apple
        apple.arrival = rig.trip.doorArrival(now: now + 30) - 6 * 60
        await pass(rig, to: 0.5, feed: feed(at: 0.5, [t1(late: 0)]))
        XCTAssertEqual(rig.trips.appleFaster, 6)
        rig.trips.choose(walking, routes: [:])
        XCTAssertEqual(rig.trip.option.id, walking.id)
        XCTAssertNil(rig.trips.appleFaster, "The offer was for the other way")
        await pass(rig, to: 1, feed: feed(at: 1, [t1(late: 0)]))
        XCTAssertNil(rig.trips.appleFaster, "Not brought back by a refresh before Apple answers again")
    }

    /// The offer shows only in Coast, so with Coast off screen Apple isn't sent the rider's
    /// place every 2 min. Live times still refresh in the pocket. Back on screen, Apple is asked at once.
    func testAppleIsntAskedWithCoastOffScreen() async throws {
        let rig = try rig()
        let apple = FakeApple()
        rig.trips.apple = apple
        apple.arrival = rig.trip.doorArrival(now: now + 30) - 6 * 60
        rig.trips.resignedActive()
        await pass(rig, to: 0.5, feed: feed(at: 0.5, [t1(late: 0)]))
        await pass(rig, to: 3, feed: feed(at: 3, [t1(late: 0)]))
        XCTAssertGreaterThan(rig.source.asked, 0, "Live times still refresh")
        XCTAssertEqual(apple.asked.count, 0, "Nothing on screen to offer it")
        rig.clock.now = now + 200
        rig.trips.becameActive()
        await rig.trips.fetching?.value
        await rig.trips.checking?.value
        XCTAssertEqual(apple.asked.count, 1)
        XCTAssertEqual(rig.trips.appleFaster, 6)
    }

    /// The app's check: the tap opens Apple Maps by transit from where the rider is, not from the trip's start, and
    /// the app holds the check that `TripSession` keeps weakly.
    @MainActor
    func testTheAppsAppleCheckHandsOffTransitFromHere() throws {
        let end = Spot(lat: 40.7536, lon: -73.9832)
        let handoff = TripAppleCheck.shared.handoff(to: end, name: "Bryant Park")
        XCTAssertEqual(handoff.app, .apple)
        XCTAssertNil(handoff.from, "From where the rider is")
        XCTAssertEqual(handoff.mode, .transit)
        XCTAssertEqual(handoff.toName, "Bryant Park")
        let query = try XCTUnwrap(URLComponents(url: handoff.appleURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertNil(query.first { $0.name == "source" })
        XCTAssertEqual(query.first { $0.name == "mode" }?.value, "transit")
    }

    /// S21 item 8: a trip with Coast's own trains or buses is guided in Coast by default, even after a pick of Maps.
    func testCoastGuidesItsOwnTransitByDefault() throws {
        let suite = "chooser-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Navigator.apple.rawValue, forKey: TripSession.navigatorKey)
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: defaults),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: FakeWatch(), store: TripStore(url: nil),
                                defaults: defaults, clock: { [now] in now })
        let opener = FakeOpener()
        XCTAssertEqual(trips.choices(guide(rides: FakeRides()), routes: [:], opener: opener).preferred, .coast)
        let skate = TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: park, toward: "", miles: 2, minutes: 0))
        ], extraFares: 0))
        XCTAssertEqual(trips.choices(guide(skate, rides: FakeRides()), routes: [:], opener: opener).preferred, .apple,
                       "A street trip keeps the rider's pick")
    }

    // MARK: Missed connection

    /// A trip aimed at the L leaving Bedford Av in 9 minutes (trip T1), checked again 10 minutes later with `later`.
    /// `at` is where the rider is then: by default still skating toward the station.
    private func missedTrip(_ later: LiveTransit, rides: FakeRides, at spot: Spot? = nil, located: Bool = true) async -> TripGuide {
        var time = now
        var first = train("L", [("L08", 9), ("L03", 18)])
        first.trip = "T1"
        let trip = TripGuide(option: mixed(), alternatives: [], destination: "Bryant Park", live: live([first]), control: rides,
                             source: FixedLive(live: later), clock: { time })
        trip.begin()
        XCTAssertEqual(trip.aim, TripGuide.Aim(leg: 1, departs: now + 540, trip: "T1"))
        XCTAssertNil(trip.missed(now: now + 300), "Still on time")
        time = now + 600
        await trip.refresh()
        if located { trip.ingest(fix(spot ?? approaching, age: -590)) }
        return trip
    }
    /// A fifth of the way from origin to Bedford Av, about 400 m short of it.
    private var approaching: Spot { Spot(lat: origin.lat + (bedford.lat - origin.lat) * 0.2, lon: origin.lon + (bedford.lon - origin.lon) * 0.2) }
    private func train(_ route: String, _ calls: [(String, Double)], trip: String) -> LiveTrain {
        var train = train(route, calls)
        train.trip = trip
        return train
    }

    func testAMissedTrainIsReportedWithTheRestOfTheTrip() async throws {
        let rides = FakeRides()
        let trip = await missedTrip(live([train("L", [("L08", 20), ("L03", 29)])], age: -600), rides: rides)
        // The leg took the aimed train's sign, unknown for a train the timetable can't match.
        var aimed = lRide
        aimed.toward = ""
        XCTAssertEqual(trip.missed(now: now + 600), aimed)
        let rest = try XCTUnwrap(trip.recovery)
        XCTAssertEqual(rest.from.id, "L08")
        XCTAssertEqual(rest.to, park)
        XCTAssertEqual(rides.boundaries, [.start], "The skate keeps recording and nothing else is asked of the board")
        XCTAssertTrue(trip.recording)

        trip.next()
        XCTAssertNil(trip.missed(now: now + 600), "On the platform, the warning goes")
        XCTAssertNil(trip.aim)
    }

    func testALateTrainIsNotMissed() async {
        let trip = await missedTrip(live([train("L", [("L08", 11), ("L03", 20)])], age: -600), rides: FakeRides())
        XCTAssertNil(trip.missed(now: now + 600), "A train two minutes after the one aimed for")
    }

    func testATrainRunningFiveMinutesLateIsNotMissed() async {
        let later = live([train("L", [("L08", 14), ("L03", 23)], trip: "T1"), train("L", [("L08", 20), ("L03", 29)], trip: "T2")], age: -600)
        let trip = await missedTrip(later, rides: FakeRides())
        XCTAssertNil(trip.missed(now: now + 600), "T1 is still due at Bedford Av")
        let gone = await missedTrip(live([train("L", [("L08", 20), ("L03", 29)], trip: "T2")], age: -600), rides: FakeRides())
        XCTAssertNotNil(gone.missed(now: now + 600), "T1 has left the feed")
    }

    /// The rider may have caught it without tapping. Only a recent, accurate fix short of the station says otherwise.
    func testARiderWhoMayBeAboardIsNotWarned() async {
        let later = live([train("L", [("L08", 20), ("L03", 29)], trip: "T2")], age: -600)
        let onTheLine = Spot(lat: bedford.lat + (union.lat - bedford.lat) * 0.4, lon: bedford.lon + (union.lon - bedford.lon) * 0.4)
        let aboard = await missedTrip(later, rides: FakeRides(), at: onTheLine)
        XCTAssertNil(aboard.missed(now: now + 600), "Under the river toward Union Sq")
        let platform = await missedTrip(later, rides: FakeRides(), at: bedford)
        XCTAssertNil(platform.missed(now: now + 600), "At the station, the train may be the one the rider is on")
        let approaching = await missedTrip(later, rides: FakeRides())
        XCTAssertNotNil(approaching.missed(now: now + 600))
        XCTAssertNil(approaching.missed(now: now + 780), "Three minutes on, the fix is too old to tell")
    }

    /// The warning alone changes nothing. Only the rider's tap hands the rest of the trip to Maps, by transit from the
    /// missed stop, through the same handoff as any leg; a failed open stays in Coast. The recording carries on.
    func testAMissedTrainOpensTheRestInMapsOnlyWhenAsked() async throws {
        let rides = FakeRides()
        let trip = await missedTrip(live([train("L", [("L08", 20), ("L03", 29)])], age: -600), rides: rides)
        let suite = "missed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: defaults),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: FakeWatch(), store: TripStore(url: nil),
                                defaults: defaults, clock: { [now] in now + 600 })
        trips.start(trip, routes: [:], navigator: .coast)
        // The view asks the guide, as it draws the warning; the tap hands over the rest of the trip.
        XCTAssertNotNil(trip.missed(now: now + 600), "Missed")
        let offer = try XCTUnwrap(RouteRecovery.rest(trip), "The rest of the trip to offer")
        XCTAssertEqual(offer.mode, .transit)
        XCTAssertEqual(offer.from, bedford)
        XCTAssertEqual(offer.fromName, "Bedford Av")
        XCTAssertEqual(offer.to, park)
        XCTAssertEqual(offer.toName, "Bryant Park")

        let opener = FakeOpener()
        opener.succeeds = false
        await trips.recoverMissed(opener: opener)
        XCTAssertEqual(opener.opened, [offer])
        XCTAssertEqual(trips.navigator, .coast)
        XCTAssertEqual(trips.status, "Couldn’t open Apple Maps. Stay in Coast.")

        opener.succeeds = true
        await trips.recoverMissed(opener: opener)
        XCTAssertEqual(trips.navigator, .apple)
        XCTAssertEqual(trips.status, "Using Maps · Coast turns paused")
        XCTAssertEqual(trips.preferred, .coast, "A recovery isn't a new preference")
        XCTAssertEqual(rides.boundaries, [.start], "The skate keeps recording")
        XCTAssertTrue(trip.recording)
        trips.followInCoast()
        XCTAssertEqual(trips.navigator, .coast, "One tap back to Coast")
    }

    func testNoFixNoWarning() async {
        let trip = await missedTrip(live([train("L", [("L08", 20), ("L03", 29)])], age: -600), rides: FakeRides(), located: false)
        XCTAssertNil(trip.missed(now: now + 600), "Without a location there is no telling where the rider is")
    }

    func testStaleFeedNeverClaimsAMiss() async {
        let trip = await missedTrip(live([train("L", [("L08", 20), ("L03", 29)])]), rides: FakeRides())
        XCTAssertNil(trip.missed(now: now + 600), "Ten minutes old")
        XCTAssertNil(trip.noteMissed(now: now + 600))
        XCTAssertNil(trip.missedRun)
        XCTAssertEqual(trip.aim?.departs, now + 540, "Still aimed at T1")
    }

    /// §3.7.3 item 3: a live miss re-aims at the next run of the same ride and says when it leaves; the rest of the trip
    /// in Maps is still one tap. With no run within 30 min, only Maps is offered.
    func testMissedLiveTrainOffersTheNextRunAndMaps() async throws {
        let later = live([train("L", [("L08", 20), ("L03", 29)], trip: "T2")], age: -600)
        let trip = await missedTrip(later, rides: FakeRides())
        let notice = try XCTUnwrap(trip.noteMissed(now: now + 600))
        let next = try XCTUnwrap(trip.nextRun)
        XCTAssertEqual(next.departs, now + 1200)
        XCTAssertEqual(notice, TripGuide.LiveNotice(text: "The \(clockTime(9)) L has left · Next L \(clockTime(20)) · live, in 10 min", good: false))
        XCTAssertEqual(trip.missedRun?.departs, now + 540, "The card keeps the train that left")
        XCTAssertEqual(trip.aim, TripGuide.Aim(leg: 1, departs: now + 1200, trip: "T2"), "Aimed at the next run")
        XCTAssertEqual(TripGuideView.missedText(lRide, aim: trip.missedRun, next: trip.nextRun, now: now + 600),
                       "The \(clockTime(9)) L has left. Next L \(clockTime(20)) · live, in 10 min.")
        XCTAssertEqual(trip.recovery?.from.id, "L08", "Maps from the missed stop")
        XCTAssertNil(trip.noteMissed(now: now + 600), "Said once")

        let none = await missedTrip(live([train("L", [("L08", 50), ("L03", 59)], trip: "T3")], age: -600), rides: FakeRides())
        XCTAssertEqual(none.noteMissed(now: now + 600)?.text, "The \(clockTime(9)) L has left · Rest of trip in Apple Maps")
        XCTAssertNil(none.nextRun, "Forty minutes away is no next run")
        XCTAssertEqual(TripGuideView.missedText(lRide, aim: none.missedRun, next: none.nextRun, now: now + 600), "The \(clockTime(9)) L has left.")
        XCTAssertNotNil(none.recovery)
    }

    /// The ride the guide aims at, or finds again on Resume, may be another bus of the line that
    /// ends somewhere else. Its title, which the Watch and the Lock Screen also show, names that bus's sign.
    func testTheGuideNamesTheSignOfTheRunItTakes() async {
        var bus = TransitRide(route: "B62", toward: "Downtown Brooklyn", from: stop("301", "Bedford", bedford, bus: true),
                              to: stop("302", "Grand St", union, bus: true), path: [bedford, union], scheduledWait: 6, scheduled: 12, wait: 6, minutes: 12)
        bus.scheduledDeparts = now + 540
        bus.scheduledArrives = now + 1260
        var visits = LiveTransit()
        visits.set([LiveBus(line: "B62", to: "Long Island City", at: (now + 540).timeIntervalSince1970, onward: [.init(stop: "302")])],
                   stop: "301", fetched: now)
        let aimed = TripGuide(option: mixed(ride: bus), alternatives: [], destination: "Bryant Park", live: visits,
                              control: FakeRides(), source: FixedLive(live: visits), clock: { [now] in now })
        aimed.begin()
        XCTAssertEqual(aimed.aim?.leg, 1)
        XCTAssertEqual(aimed.legs[1].title, "Board the B62 toward Long Island City at Bedford", "The bus aimed at")

        // Resume: the saved run isn't in the timetable by its key, so the nearest one is taken, with its own sign.
        let resumed = TripGuide(option: mixed(ride: bus), alternatives: [], destination: "Bryant Park", live: LiveTransit(),
                                control: FakeRides(), source: NoLiveTimes(), clock: { [now] in now })
        resumed.adopt(FixedSchedule([RideDeparture(departs: now + 600, arrives: now + 1320, source: .scheduled, route: "B62",
                                                   toward: "Long Island City", run: nil, calls: [], fetched: nil)]))
        XCTAssertEqual(resumed.legs[1].title, "Board the B62 toward Long Island City at Bedford", "The run found again")
    }

    /// The aimed 12-minute L is signed 8 Av, the 20-minute one Lorimer St.
    /// The rider is too slow for the first. Before Next the step's title, its times and the aim all name the second,
    /// with no refresh needed: the rider's own fix moves them.
    func testAMissedScheduledAimHandsTheTitleToTheRunTheStepShows() throws {
        let turn = scheduledL(20, via: ["L05"])
        let short = RideDeparture(departs: turn.departs, arrives: turn.arrives, source: .scheduled, route: "L", toward: "Lorimer St",
                                  run: turn.run, calls: turn.calls, fetched: nil)
        let schedule = FixedSchedule([scheduledL(12), short])
        var time = now
        let trip = TripGuide(option: mixed(LiveTransit(schedule: schedule)), alternatives: [], destination: "Bryant Park",
                             live: LiveTransit(schedule: schedule), control: FakeRides(), source: NoLiveTimes(), clock: { time })
        trip.begin()
        XCTAssertEqual(trip.aim?.departs, now + 720)
        XCTAssertEqual(trip.legs[1].title, "Board the L toward 8 Av at Bedford Av")
        time = now + 900
        trip.ingest(fix(approaching, age: -890))
        XCTAssertEqual(trip.board(for: 1, now: time)?.departures.first?.departs, now + 1200, "The step's times")
        XCTAssertEqual(trip.aim?.departs, now + 1200, "The aim")
        XCTAssertEqual(trip.legs[1].title, "Board the L toward Lorimer St at Bedford Av", "The title")
    }

    /// Next at the change with 3 min still to walk to the platform, and the only run leaves
    /// 2 min in. Nothing is boarded, and a refresh searches from the platform too, not from the tap, so that run never
    /// comes back as a time to board by.
    func testARefreshNeverBoardsARunThatLeftBeforeThePlatform() async throws {
        let only = scheduledL(2, match: 1)
        let schedule = LiveTransit(schedule: FixedSchedule([only]))
        var ride = lRide
        ride.run = only.run
        ride.scheduledDeparts = only.departs
        ride.scheduledArrives = only.arrives
        ride.calls = only.calls
        let walk = TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.2, minutes: 3, walking: true)
        let option = TripOption(id: "walk/L", kind: .transit, draft: Itinerary(steps: [.move(walk), .ride(ride)], extraFares: 0))
        var time = now
        let trip = TripGuide(option: option, alternatives: [], destination: "Union Sq", live: schedule, control: FakeRides(),
                             source: FixedLive(live: schedule), clock: { time })
        trip.begin()
        trip.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertNil(trip.boardedRun)
        time = now + 30
        await trip.refresh()
        XCTAssertNil(trip.boardedRun, "Still out of reach from the platform")
        XCTAssertNil(trip.shownArrival(now: time))
    }

    /// A trip started on the platform, its plan's run leaving in 20 s, inside the 45 s a
    /// rider needs to board. The guide never offers that run as the time to board by, nor waits for its arrival.
    func testAPlannedRunTooSoonToBoardIsNeverShownOnAFirstRide() throws {
        var ride = lRide
        ride.scheduledDeparts = now + 20
        ride.scheduledArrives = now + 560
        let option = TripOption(id: "L", kind: .transit, draft: Itinerary(steps: [
            .ride(ride), .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 10))
        ], extraFares: 0))
        let trip = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: LiveTransit(), control: FakeRides(),
                             source: NoLiveTimes(), clock: { [now] in now })
        trip.begin()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertNotEqual(trip.shownArrival(now: now)?.departs, now + 20)
        XCTAssertNotEqual(trip.scheduledArrival, now + 560)
    }

    /// On a bus, the arrival at the stop to get off comes from Bus Time's list for that stop.
    /// Its age is that list's, never the moment the guide looked it up, so it ages and says so like any live time.
    /// The rider's estimate wobbles at a light, putting the 12-minute run just out of reach,
    /// then just in, then out again. The aim moves to the 20-minute run once, says so once, and doesn't move back for
    /// a run catchable by less than `catchSlack`.
    func testAWobblingEstimateMovesTheAimOnceAndSaysItOnce() throws {
        let schedule = FixedSchedule([scheduledL(12), scheduledL(20, via: ["L05"])])
        let option = mixed(LiveTransit(schedule: schedule))
        // How far the rider's estimate puts the platform, from a fix a fraction of the way from origin to Bedford Av.
        func spot(_ along: Double) -> Spot { Spot(lat: origin.lat + (bedford.lat - origin.lat) * along, lon: origin.lon + (bedford.lon - origin.lon) * along) }
        func ahead(_ along: Double) -> TimeInterval {
            let probe = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: LiveTransit(), control: FakeRides(),
                                  source: NoLiveTimes(), clock: { [now] in now })
            probe.begin()
            probe.ingest(TripFix(spot: spot(along), accuracy: 10, time: now))
            return probe.reaching(1, now: now).timeIntervalSince(now)
        }
        // Two fixes whose estimates are 20 to 50 s apart: one just short of the run, one just in reach.
        let candidates = stride(from: 0.05, through: 0.6, by: 0.01).map { ($0, ahead($0)) }
        let pair = candidates.lazy.compactMap { far in
            candidates.first { near in (20...50).contains(far.1 - near.1) }.map { (far: far, near: $0) }
        }.first
        let (far, near) = try XCTUnwrap(pair, "Fixes 20 to 50 s apart")
        // Times when the far fix misses the 12-minute run by 10 s.
        let at = now + 720 - far.1 - LiveTransit.margin + 10
        var time = now
        let trip = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: LiveTransit(schedule: schedule),
                             control: FakeRides(), source: NoLiveTimes(), clock: { time })
        trip.begin()
        XCTAssertNil(trip.takeNotice(now: time), "The first look only sets what is measured from")
        time = at
        trip.ingest(TripFix(spot: spot(far.0), accuracy: 10, time: time))
        XCTAssertEqual(trip.aim?.departs, now + 1200)
        XCTAssertEqual(trip.takeNotice(now: time)?.text.hasPrefix("Can’t make the \(clockTime(12)) L"), true)
        time = at + 1
        trip.ingest(TripFix(spot: spot(near.0), accuracy: 10, time: time))
        XCTAssertEqual(trip.aim?.departs, now + 1200, "In reach by under a minute: not worth moving back")
        time = at + 2
        trip.ingest(TripFix(spot: spot(far.0), accuracy: 10, time: time))
        XCTAssertEqual(trip.aim?.departs, now + 1200)
        XCTAssertNil(trip.takeNotice(now: time), "Said once")
    }

    /// A fix puts the 12-minute run 10 s out of reach, so Coast moves the aim to the 20-minute run and
    /// queues "Can't make". Before the next refresh a better fix puts the 12-minute run back in reach by over a minute,
    /// and the aim moves back. The queued notice is out of date: the refresh says nothing of it on the voice, the Lock
    /// Screen or the Watch. Without the better fix, the same refresh says it.
    func testAQueuedMissIsNeverSaidOnceTheAimMovesBack() async throws {
        let schedule = FixedSchedule([scheduledL(12), scheduledL(20, via: ["L05"])])
        let option = mixed(LiveTransit(schedule: schedule))
        func spot(_ along: Double) -> Spot { Spot(lat: origin.lat + (bedford.lat - origin.lat) * along, lon: origin.lon + (bedford.lon - origin.lon) * along) }
        func ahead(_ along: Double) -> TimeInterval {
            let probe = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: LiveTransit(), control: FakeRides(),
                                  source: NoLiveTimes(), clock: { [now] in now })
            probe.begin()
            probe.ingest(TripFix(spot: spot(along), accuracy: 10, time: now))
            return probe.reaching(1, now: now).timeIntervalSince(now)
        }
        // Two fixes whose estimates are 80 to 200 s apart: one just short of the run, one in reach by over `catchSlack`.
        let candidates = stride(from: 0.05, through: 0.9, by: 0.01).map { ($0, ahead($0)) }
        let pair = candidates.lazy.compactMap { far in
            candidates.first { near in (80...200).contains(far.1 - near.1) }.map { (far: far, near: $0) }
        }.first
        let (far, near) = try XCTUnwrap(pair, "Fixes 80 to 200 s apart")
        let at = now + 720 - far.1 - LiveTransit.margin + 10
        func said(_ rig: Rig) -> String {
            ([rig.trips.note?.text ?? ""] + rig.speech.said + rig.host.alerts + [String(describing: rig.host.updates), String(describing: rig.watch.sent)])
                .joined(separator: "\n")
        }

        for recovers in [true, false] {
            let rig = try rig(option, first: LiveTransit(schedule: schedule))
            // The first look marks the 12-minute run catchable.
            await pass(rig, to: 2)
            rig.clock.now = at
            rig.location.onFixes?([TripFix(spot: spot(far.0), accuracy: 10, time: at)])
            XCTAssertEqual(rig.trip.aim?.departs, now + 1200, "Out of reach by 10 s")
            if recovers {
                rig.clock.now = at + 1
                rig.location.onFixes?([TripFix(spot: spot(near.0), accuracy: 10, time: at + 1)])
                XCTAssertEqual(rig.trip.aim?.departs, now + 720, "Back in reach by over a minute")
            }
            await pass(rig, to: (at + 2).timeIntervalSince(now) / 60)
            if recovers {
                XCTAssertEqual(rig.trip.aim?.departs, now + 720)
                XCTAssertFalse(said(rig).contains("Can’t make"), "Nothing out of date on any surface")
                XCTAssertFalse(rig.watch.taps.contains { $0.kind == .alert }, "No alert tap on the Watch")
            } else {
                XCTAssertTrue(rig.speech.said.contains { $0.hasPrefix("Can’t make the \(clockTime(12)) L") }, "Said when still true")
            }
        }
    }

    /// A fix puts the only run, the 12-minute one, 10 s out of reach, so Coast queues "Can't
    /// make" with no next run. The next refresh brings a live train 25 minutes in, and the aim takes it. The miss is still
    /// true, so it is said, and the new train is never called late against the missed one's time.
    func testAMissWithNoRunLeftIsStillSaidWhenALaterTrainTurnsUp() async throws {
        let schedule = FixedSchedule([scheduledL(12)])
        let option = mixed(LiveTransit(schedule: schedule))
        let fix = Spot(lat: origin.lat + (bedford.lat - origin.lat) * 0.05, lon: origin.lon + (bedford.lon - origin.lon) * 0.05)
        let probe = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: LiveTransit(), control: FakeRides(),
                              source: NoLiveTimes(), clock: { [now] in now })
        probe.begin()
        probe.ingest(TripFix(spot: fix, accuracy: 10, time: now))
        let at = now + 720 - probe.reaching(1, now: now).timeIntervalSince(now) - LiveTransit.margin + 10
        let rig = try rig(option, first: LiveTransit(schedule: schedule))
        await pass(rig, to: 2)
        rig.clock.now = at
        rig.location.onFixes?([TripFix(spot: fix, accuracy: 10, time: at)])
        XCTAssertNil(rig.trip.aim, "No run left in reach")
        let later = train("L", [("L08", 25), ("L03", 33)])
        await pass(rig, to: (at + 2).timeIntervalSince(now) / 60, feed: feed(at: (at + 2).timeIntervalSince(now) / 60, [later]))
        XCTAssertEqual(rig.trip.aim?.departs, now + 1500, "The later train")
        XCTAssertTrue(rig.speech.said.contains { $0.hasPrefix("Can’t make the \(clockTime(12)) L") }, "Still true, so said")
        await pass(rig, to: (at + 2).timeIntervalSince(now) / 60 + 1, feed: feed(at: (at + 2).timeIntervalSince(now) / 60 + 1, [later]))
        XCTAssertFalse(rig.speech.said.contains { $0.contains("late") }, "The later train isn’t the missed one running late")
    }

    /// The aimed live train leaves 20 s before its predicted time and drops off the feed.
    /// That is no exclusion: whether it was missed is `noteMissed`'s to say, from where the rider is.
    func testATrainLeavingEarlyIsNotCalledNoLongerDue() async throws {
        var time = now
        let first = train("L", [("L08", 9), ("L03", 18)], trip: "T1"), second = train("L", [("L08", 16), ("L03", 24)], trip: "T2")
        let trip = TripGuide(option: mixed(), alternatives: [], destination: "Bryant Park", live: live([first, second], age: -250),
                             control: FakeRides(), source: FixedLive(live: live([second], age: -500)), clock: { time })
        trip.begin()
        XCTAssertEqual(trip.aim?.trip, "T1")
        time = now + 520
        await trip.refresh()
        XCTAssertEqual(trip.aim?.trip, "T1", "Left early, perhaps with the rider: not ruled out")
        XCTAssertNil(trip.takeNotice(now: time).flatMap { $0.text.contains("no longer due") ? $0 : nil })
    }

    /// Resume after an automatic end on board, with no later run. The ride keeps what it
    /// knows of the run the rider is on, rather than being emptied as if the run had been ruled out.
    func testResumingOnBoardWithNoLaterRunKeepsTheRide() throws {
        let schedule = FixedSchedule([scheduledL(12)])
        var time = now
        let trip = TripGuide(option: mixed(LiveTransit(schedule: schedule)), alternatives: [], destination: "Bryant Park",
                             live: LiveTransit(schedule: schedule), control: FakeRides(), source: NoLiveTimes(), clock: { time })
        trip.begin()
        trip.next()
        XCTAssertEqual(trip.boardedRun?.departs, now + 720)
        time = now + 900
        trip.end()
        trip.reopen()
        let ride = try XCTUnwrap(trip.leg.ride)
        XCTAssertFalse(ride.unserved, "Nothing rules the run out")
        XCTAssertEqual(ride.calls.count, 4, "Its stops stay")
        XCTAssertEqual(ride.toward, "8 Av")
    }

    func testABusArrivalKeepsTheTimeItsListWasFetched() throws {
        let bus = TransitRide(route: "B62", toward: "Long Island City", from: stop("301", "Bedford", bedford, bus: true),
                              to: stop("302", "Grand St", union, bus: true), path: [bedford, union], scheduledWait: 6, scheduled: 10, wait: 6, minutes: 10)
        var visits = LiveTransit()
        visits.set([LiveBus(line: "B62", to: "Long Island City", at: (now + 300).timeIntervalSince1970, trip: "BT1", onward: [.init(stop: "302")])],
                   stop: "301", fetched: now)
        visits.set([LiveBus(line: "B62", to: "Long Island City", at: (now + 900).timeIntervalSince1970, trip: "BT1")], stop: "302", fetched: now)
        var time = now
        let trip = TripGuide(option: mixed(ride: bus), alternatives: [], destination: "Bryant Park", live: visits, control: FakeRides(),
                             source: NoLiveTimes(), clock: { time })
        trip.begin()
        trip.next()
        XCTAssertEqual(trip.boardedRun?.departs, now + 300)
        time = now + 200
        XCTAssertEqual(trip.moment(at: time).rideArrival, now + 900)
        XCTAssertEqual(trip.boardedRun?.fetched, now, "When Bus Time listed it, not when the guide looked")
    }

    func testOldBusVisitsCannotSayABusWasMissed() async {
        let bus = TransitRide(route: "B62", toward: "LIC", from: stop("301", "Bedford", bedford, bus: true), to: stop("302", "X", union, bus: true),
                              path: [bedford, union], scheduledWait: 6, scheduled: 12, wait: 6, minutes: 12)
        func visits(_ minutes: Double, fetched: Date) -> LiveTransit {
            var live = LiveTransit()
            live.set([LiveBus(line: "B62", to: "LIC", at: (now + minutes * 60).timeIntervalSince1970, onward: [.init(stop: "302")])],
                     stop: "301", fetched: fetched)
            return live
        }
        var time = now
        let trip = TripGuide(option: mixed(ride: bus), alternatives: [], destination: "Bryant Park", live: visits(9, fetched: now),
                             control: FakeRides(), source: FixedLive(live: visits(25, fetched: now + 590)), clock: { time })
        trip.begin()
        // The aim carries its run's source (S21): the visit's onward call names the exit without a time, so only
        // boarding is live.
        XCTAssertEqual(trip.aim, TripGuide.Aim(leg: 1, departs: now + 540, source: .liveBoarding))
        time = now + 600
        trip.ingest(fix(approaching, age: -590))
        XCTAssertNil(trip.missed(now: now + 600), "Visits fetched ten minutes ago")
        await trip.refresh()
        XCTAssertNotNil(trip.missed(now: now + 600), "A fresh list without the 9-minute bus")
    }

    /// A scheduled L from Bedford Av to Union Sq at `minutes` past `now`, calling at `via` on the way.
    private func scheduledL(_ minutes: Double, ride: Double = 9, via: [String] = ["L06", "L05"], match: UInt64? = nil) -> RideDeparture {
        let stops = ["L08"] + via + ["L03"]
        let names = ["L08": "Bedford Av", "L06": "1 Av", "L05": "3 Av", "L03": "14 St-Union Sq"]
        let calls = stops.enumerated().map { index, id in
            let at = now + (minutes + ride * Double(index) / Double(stops.count - 1)) * 60
            return StopCall(stop: id, name: names[id] ?? id, spot: index == 0 ? bedford : index == stops.count - 1 ? union : park,
                            arrives: at, departs: at)
        }
        let key = match.map { RunKey(part: .subway, generation: "fixed", day: ServiceDay(containing: now), trip: UInt32($0), match: $0) }
        return RideDeparture(departs: now + minutes * 60, arrives: now + (minutes + ride) * 60, source: .scheduled, route: "L",
                             toward: "8 Av", run: key, calls: calls, fetched: nil)
    }

    /// §3.7.3 item 3, replacing `testScheduleTimesGiveNoAim`: a scheduled departure is aimed for and gives a leave-by,
    /// labelled scheduled, but its time passing is never a miss, even when a current feed doesn't list it: only live
    /// evidence about that train says it has left. Reaching the station too late for it, the rider
    /// boards the run the countdown moved to, with that run's calls, arrival and stop count. The old aim only explains.
    func testScheduledRunGivesALeaveByButNoMissedClaim() async throws {
        let schedule = FixedSchedule([scheduledL(12), scheduledL(20, via: ["L05"])])
        let times = LiveTransit(schedule: schedule)
        let option = mixed(times)
        var time = now
        // Later, a current L feed lists only a train at 25 min: the scheduled 12-minute run isn't in it.
        var later = LiveTransit(schedule: schedule)
        later.set(SubwayFeed(updated: now + 890, trains: [train("L", [("L08", 25), ("L03", 34)], trip: "T9")]), for: "gtfs-l")
        let trip = TripGuide(option: option, alternatives: [], destination: "Bryant Park", live: times, control: FakeRides(),
                             source: FixedLive(live: later), clock: { time })
        trip.begin()
        XCTAssertEqual(trip.aim, TripGuide.Aim(leg: 1, departs: now + 720, trip: nil, source: .scheduled))
        let plan = try XCTUnwrap(TripTiming.plan(option, live: times, now: now))
        let leave = try XCTUnwrap(plan.leaveBy, "A scheduled run gives a leave-by")
        XCTAssertEqual(TripTiming.leaveText(leave, for: plan.board.departures.first, now: now),
                       "Leave by \(leave.formatted(date: .omitted, time: .shortened)) (scheduled)")
        XCTAssertEqual(TripDepartureLine.text(plan, now: now),
                       "Leave by \(leave.formatted(date: .omitted, time: .shortened)) (scheduled). \(clockTime(12)) · scheduled")

        // The scheduled time passes with the rider still short of the station.
        time = now + 900
        await trip.refresh()
        trip.ingest(fix(approaching, age: -890))
        XCTAssertEqual(trip.aim?.source, .scheduled, "Still the scheduled run")
        XCTAssertNil(trip.missed(now: time), "No live evidence about that train, no miss")
        XCTAssertNil(trip.noteMissed(now: time))
        XCTAssertNil(trip.missedRun)
        // Changed on purpose: the aim follows the run the countdown shows, so the step's
        // title and times name one run. It used to stay on the 12-minute run to explain the miss.
        XCTAssertEqual(trip.aim?.departs, now + 1200, "The aim moves to the run the countdown shows")
        XCTAssertEqual(trip.board(for: 1, now: time)?.departures.first?.departs, now + 1200, "The countdown moved to the 20-minute run")

        // At the station: Next boards the run the countdown shows, never the one that has left.
        trip.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        let boarded = try XCTUnwrap(trip.boardedRun)
        XCTAssertEqual(boarded.departs, now + 1200)
        XCTAssertEqual(boarded.arrives, now + 1740)
        XCTAssertEqual(trip.shownArrival(now: time)?.arrives, now + 1740)
        XCTAssertEqual(trip.moment(at: time).rideArrival, now + 1740, "The trip monitor waits for that run's arrival")
        XCTAssertEqual(trip.scheduledArrival, now + 1740)
        let ride = try XCTUnwrap(trip.leg.ride)
        XCTAssertEqual(ride.calls.map(\.stop), ["L08", "L05", "L03"], "That run's own calls")
        XCTAssertEqual(ride.stops, 2)
        XCTAssertEqual(trip.leg.getOff, "Get off at 14 St-Union Sq · 2 stops")
        XCTAssertEqual(ride.scheduledDeparts, now + 1200, "Kept in the option, so the resume file has it")
        XCTAssertEqual(ride.scheduledArrives, now + 1740)
        guard case .ride(let saved) = trip.option.itinerary.steps[1] else { return XCTFail("The ride step") }
        XCTAssertEqual(saved.calls.count, 3)
    }

    /// The aimed live train leaves while the rider is still on the stairs. At the
    /// station, automatic progression boards the next live train, its trip tracked for the arrival on board.
    func testBoardingAfterALiveAimLeftTakesTheNextCatchableTrain() async throws {
        var time = now
        let first = train("L", [("L08", 9), ("L03", 18)], trip: "T1"), second = train("L", [("L08", 16), ("L03", 24)], trip: "T2")
        // Fetched 250 s ahead of the start, so the feed is current both now and at the station.
        let trip = TripGuide(option: mixed(), alternatives: [], destination: "Bryant Park", live: live([first, second], age: -250), control: FakeRides(),
                             source: NoLiveTimes(), clock: { time })
        trip.begin()
        XCTAssertEqual(trip.aim?.trip, "T1")
        // Eight and a half minutes later, near the entrance with the stairs still ahead.
        time = now + 510
        trip.ingest(TripFix(spot: Spot(lat: bedford.lat + 0.0005, lon: bedford.lon), accuracy: 10, time: time))
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertEqual(trip.boardedRun?.departs, now + 960, "T1 leaves before the platform is reached: T2")
        XCTAssertEqual(trip.moment(at: time).rideArrival, now + 1440)
        XCTAssertEqual(trip.leg.ride?.departs, now + 960)
    }

    // MARK: Saved rides

    func testOldRidesAndSettingsDecodeWithoutTrips() throws {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: Setup(parts: Parts(mm: 105, teeth: 56)), at: now))
        ride.tripID = UUID()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ride)) as? [String: Any])
        XCTAssertNotNil(object["tripID"])
        object.removeValue(forKey: "tripID")
        let old = try JSONDecoder().decode(Ride.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.tripID)
        XCTAssertEqual(old.id, ride.id)

        var prefs = Preferences()
        prefs.rides = [ride]
        prefs.trips = [TripRecord(id: UUID(), destination: "Grand Central", start: now)]
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
        saved.removeValue(forKey: "trips")
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertNil(decoded.trips)
        XCTAssertEqual(decoded.rides.first?.tripID, ride.tripID)
    }

    func testRidesGroupIntoTrips() throws {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        let setup = Setup(parts: Parts(mm: 105, teeth: 68))
        let trip = UUID()
        func leg(_ start: Double, minutes: Double, miles: Double) throws -> Ride {
            var ride = try XCTUnwrap(Ride(board: board, source: "b", setup: setup, at: now + start * 60))
            ride.end = ride.start + minutes * 60
            ride.ticks += UInt32(setup.ticks(miles: miles).rounded())
            ride.tripID = trip
            return ride
        }
        let first = try leg(0, minutes: 4, miles: 0.5), second = try leg(15, minutes: 6, miles: 1.1)
        let plain = try XCTUnwrap(Ride(board: board, source: "b", setup: setup, at: now))
        var record = TripRecord(id: trip, destination: "Grand Central", start: now - 20)
        record.end = now + 21 * 60
        let groups = TripSummary.group([second, plain, first], trips: [record])
        XCTAssertEqual(groups.count, 1)
        let summary = try XCTUnwrap(groups[trip])
        XCTAssertEqual(summary.rides.map(\.id), [first.id, second.id])
        XCTAssertEqual(summary.text(Preferences()), "Trip to Grand Central: 2 skate legs, 1.6 mi, 21 min door to door")
        XCTAssertEqual(summary.position(of: first), "Leg 1 of 2")
        let missing = try XCTUnwrap(TripSummary.group([first], trips: nil)[trip])
        XCTAssertEqual(missing.text(Preferences()), "Trip: 1 skate leg, 0.5 mi, 4 min door to door", "Without a record, the rides set the time")
        XCTAssertNil(missing.position(of: first))
        let open = try XCTUnwrap(TripSummary.group([first], trips: [TripRecord(id: trip, destination: "Grand Central", start: now)])[trip])
        XCTAssertEqual(open.text(Preferences()), "Trip to Grand Central: 1 skate leg, 0.5 mi", "No door-to-door time for a trip that never ended")
    }

    // MARK: Build 17 fixes

    /// Follows the trip as the app does. No view: the session reconciles with the board itself.
    private func follow(_ trip: TripGuide) throws -> TripSession {
        let suite = "follow-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let trips = TripSession(location: FakeLocation(), voice: TurnVoice(output: FakeSpeech(), defaults: defaults),
                                activity: TripActivity(host: FakeTripHost(), ride: nil), watch: FakeWatch(), store: TripStore(url: nil),
                                defaults: defaults, clock: { [now] in now })
        trips.start(trip, routes: [:], navigator: .coast)
        return trips
    }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// M5: the start lands right after `begin()`, before any trip screen, then nothing changes.
    func testAStartThatLandsBeforeTheTripViewAppearsIsTagged() async throws {
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides)
        let trips = try follow(trip)
        rides.finishStarting()
        await settle { trip.recording }
        XCTAssertTrue(trip.recording, "The trip tags the ride")
        XCTAssertEqual(rides.tagged.count, 1)
        XCTAssertFalse(trip.starting)
        trips.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "So boarding ends it")

        let failing = FakeRides()
        failing.start = .waits
        let other = guide(rides: failing)
        let second = try follow(other)
        failing.failStarting()
        await settle { other.notice != nil }
        XCTAssertEqual(other.notice, TripGuide.didNotStart, "A failure is shown too")
        XCTAssertTrue(other.offersSkate)
        XCTAssertFalse(other.starting)
        second.close()
        trips.close()
    }

    /// M6: an offer, notice or held start belongs to the leg it was made for.
    func testSwitchingWaysDropsTheOldLegsOfferAndKeepsTheFirstWay() {
        let rides = FakeRides()
        rides.connected = false
        let original = mixed()
        let trip = guide(original, rides: rides, alternatives: [walking])
        trip.begin()
        XCTAssertEqual(trip.notice, TripGuide.notConnected)
        rides.connected = true
        trip.sync()
        XCTAssertTrue(trip.offersSkate, "The board came back during the skate")
        XCTAssertEqual(trip.alternatives.map(\.id), ["walk/L"])

        trip.choose(walking)
        XCTAssertFalse(trip.offersSkate, "The skate offer doesn't follow the rider onto a walk")
        XCTAssertNil(trip.notice)
        trip.startSkating()
        XCTAssertTrue(rides.boundaries.isEmpty, "Start skating does nothing on a walk")
        XCTAssertEqual(trip.alternatives.map(\.id), [original.id], "The first way can be chosen again, the current one isn't listed")

        trip.choose(original)
        XCTAssertEqual(trip.option.id, original.id)
        XCTAssertEqual(rides.boundaries, [.start], "Back on the board, the skate starts")
        XCTAssertTrue(trip.recording)
        XCTAssertEqual(trip.alternatives.map(\.id), ["walk/L"])
    }

    func testSwitchingWhileAStartIsInFlightEndsItIfTheNewWayWalks() {
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides, alternatives: [walking])
        trip.begin()
        trip.choose(walking)
        XCTAssertTrue(trip.starting, "The start still lands, so End keeps waiting")
        rides.finishStarting()
        trip.sync()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "Tagged, then ended at once: it never records the walk")
        XCTAssertNil(rides.recording)
    }

    /// M11: a change's minutes count, and stairs don't shrink with distance.
    func testTransfersAndStairsKeepTheirMinutes() {
        let change = TransitRide(route: "6", toward: "Pelham Bay", from: stop("635", "14 St-Union Sq", union), to: stop("631", "Grand Central", park),
                                 path: [union, park], scheduledWait: 3, scheduled: 7, wait: 3, minutes: 7)
        let option = TripOption(id: "x", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 3, station: 2)),
            .ride(lRide),
            .move(TransitMove(from: union, to: union, toward: "14 St-Union Sq", miles: 0, minutes: 0, station: 3, inStation: true)),
            .ride(change),
            .move(TransitMove(from: park, to: park, toward: "", miles: 0.1, minutes: 1, station: 2, walking: true))
        ], extraFares: 0))
        let legs = TripLeg.build(option, destination: "Grand Central")
        XCTAssertEqual(legs[0].minutes, 3)
        XCTAssertEqual(legs[0].stairs, 2)
        XCTAssertEqual(legs[2].transfer, 3)
        XCTAssertEqual(legs[2].planned, 3 + 3 + 7, "Change, wait, ride")
        XCTAssertEqual(legs.reduce(0) { $0 + $1.planned }, option.itinerary.minutes, accuracy: 0.001, "The steps add up to the plan")

        let trip = guide(option, rides: FakeRides())
        trip.begin()
        // Ten seconds' walk from the entrance: the stairs are still two minutes.
        XCTAssertEqual(TripTiming.minutesLeft(on: legs[0], fix: fix(Spot(lat: bedford.lat - 0.0002, lon: bedford.lon)), started: now, now: now),
                       2, accuracy: 0.2)
        XCTAssertEqual(trip.reaching(1, now: now).timeIntervalSince(now) / 60, 3 + 2, accuracy: 0.001)
        trip.next()
        // At Bedford Av: 4 min wait and 9 aboard, then 3 to change platforms.
        XCTAssertEqual(trip.reaching(2, now: now).timeIntervalSince(now) / 60, 4 + 9 + 3, accuracy: 0.001)
        XCTAssertEqual(TripTiming.minutesLeft(on: trip.leg, fix: nil, started: now - 300, now: now), 8, accuracy: 0.001,
                       "The train's clock counts the wait too")
    }

    /// Delta audit R1, replacing N4's frequency: one wait says nothing about the gap between trains, so none is
    /// shown. Without live times the timetable's own run is shown while it can still be caught, and nothing after.
    /// S21 §3.7.3 item 2 words it "1:45 AM · scheduled".
    func testScheduledTimesShowTheTimetableRunOrNothing() {
        var ride = lRide
        ride.scheduledDeparts = now + 600
        ride.scheduledArrives = now + 1140
        let catchable = TripTiming.board(for: ride, live: LiveTransit(), reaching: now + 300, now: now)
        XCTAssertEqual(TripGuideView.departures(catchable, ride: ride, now: now),
                       "\((now + 600).formatted(date: .omitted, time: .shortened)) · scheduled")
        let missed = TripTiming.board(for: ride, live: LiveTransit(), reaching: now + 590, now: now)
        XCTAssertNil(TripGuideView.departures(missed, ride: ride, now: now), "Missed: no time is claimed")
        let unknown = TripTiming.board(for: lRide, live: LiveTransit(), reaching: now, now: now)
        XCTAssertNil(TripGuideView.departures(unknown, ride: lRide, now: now), "No run, no made-up frequency")
    }

    /// The timetable's next runs are the board, each a real run, never a frequency.
    /// Live runs replace their scheduled ones; none is called live without a feed.
    func testTheTimetablesRunsAreTheBoard() {
        func run(_ minutes: Double, _ source: TimeSource = .scheduled) -> RideDeparture {
            RideDeparture(departs: now + minutes * 60, arrives: now + (minutes + 9) * 60, source: source, route: "L", toward: "8 Av",
                          run: nil, calls: [], fetched: source == .scheduled ? nil : now)
        }
        let board = TripTiming.board(for: lRide, live: LiveTransit(schedule: FixedSchedule([run(12), run(20), run(28)])), reaching: now, now: now)
        XCTAssertEqual(board.departures.map(\.departs), [now + 720, now + 1200, now + 1680])
        XCTAssertFalse(board.live)
        XCTAssertEqual(TripGuideView.departures(board, ride: lRide, now: now),
                       "\((now + 720).formatted(date: .omitted, time: .shortened)) · scheduled")
    }

    /// N5: the door-to-door time is fixed at arrival, and a late first ride keeps it.
    func testArrivalTimeIsFrozenAndALateFirstRideKeepsIt() {
        var time = now
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides, clock: { time })
        trip.begin()
        time += 20 * 60
        trip.arrive()
        XCTAssertEqual(trip.finishedAt, now + 1200)
        XCTAssertTrue(rides.saved.isEmpty, "No ride yet, so nothing is stored")
        time += 120
        XCTAssertEqual(trip.finishedAt, now + 1200, "Two minutes on the arrival screen add nothing")
        rides.finishStarting()
        trip.sync()
        XCTAssertEqual(rides.saved.last?.end, now + 1200, "The late first ride's record ends at arrival")
        XCTAssertEqual(rides.boundaries, [.start, .finish])
    }

    /// N10 and the step announcement.
    func testBusLegsUseBusWords() throws {
        let rides = FakeRides()
        let train = guide(rides: rides)
        train.begin()
        XCTAssertEqual(TripGuideView.nextLabel(train), "I’m at the station")
        train.next()
        XCTAssertEqual(TripGuideView.nextLabel(train), "I’m off the train")
        XCTAssertEqual(TripGuideView.stepAnnouncement(train), "Step 2 of 3. Board the L toward 8 Av at Bedford Av. Get off at 14 St-Union Sq.",
                       "With the phone in a pocket, the stop to get off at is heard too")

        let bus = TransitRide(route: "B62", toward: "Downtown Brooklyn", from: stop("1", "Bedford Av", bedford, bus: true),
                              to: stop("2", "Union Sq", union, bus: true), path: [bedford, union],
                              scheduledWait: 8, scheduled: 20, wait: 8, minutes: 20)
        let option = TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: origin, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0)),
            .ride(bus),
            .move(TransitMove(from: union, to: park, toward: "", miles: 1.5, minutes: 0))
        ], extraFares: 0)).timed(rider, mode: nil, live: LiveTransit(), at: now)
        let trip = guide(option, rides: FakeRides())
        trip.begin()
        XCTAssertEqual(TripGuideView.nextLabel(trip), "I’m at the stop")
        trip.next()
        XCTAssertEqual(TripGuideView.nextLabel(trip), "I’m off the bus")
    }

    /// M7: a trip's destination goes with its last ride, and stays gone after a relaunch.
    func testDeletingATripsLastRideForgetsItsDestination() throws {
        let suite = "TripGuideTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let two = UUID(), one = UUID()
        var first = RouteFixture.ride(start: now), second = RouteFixture.ride(start: now + 1800), other = RouteFixture.ride(start: now + 3600)
        first.tripID = two
        second.tripID = two
        other.tripID = one
        let session = BoardSession(defaults: defaults)
        session.prefs.rides = [first, second, other]
        session.prefs.trips = [TripRecord(id: two, destination: "Home", start: now), TripRecord(id: one, destination: "Clinic", start: now + 3600)]

        session.deleteRide(other.id)
        XCTAssertEqual(session.prefs.trips?.map(\.id), [two], "The one-leg trip's destination goes with its ride")
        session.deleteRide(first.id)
        XCTAssertEqual(session.prefs.trips?.map(\.id), [two], "One leg remains, so the destination stays")

        let relaunched = BoardSession(defaults: defaults)
        XCTAssertEqual(relaunched.prefs.rides.map(\.id), [second.id])
        XCTAssertEqual(relaunched.prefs.trips?.map(\.destination), ["Home"])
        relaunched.deleteRide(second.id)
        XCTAssertEqual(BoardSession(defaults: defaults).prefs.trips ?? [], [], "Gone after another relaunch too")
    }
}

extension TripGuideTests {
    /// TrafficTiming-Confirmed T4: two skate legs with a train between bind two rides, each to its own leg.
    func testEachSkateLegsRideIsBoundToItsLeg() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        var bound: [(ride: UUID, option: String, leg: Int)] = []
        trip.claimed = { bound.append(($0, $1, $2)) }
        trip.begin()
        trip.next()
        trip.next()
        trip.next()
        XCTAssertEqual(bound.map(\.leg), [0, 1])
        XCTAssertEqual(bound.map(\.ride), trip.rides)
        XCTAssertEqual(Set(bound.map(\.option)), ["skate/L"])
    }

    /// A ride that carries on onto another way is reported under that way, so the plan stops comparing it with the
    /// first way's leg.
    func testSwitchingWaysMovesTheRideToTheNewWay() {
        let rides = FakeRides()
        let other = mixed(id: "skate/L2")
        let trip = guide(rides: rides, alternatives: [other])
        var bound: [(ride: UUID, option: String, leg: Int)] = []
        trip.claimed = { bound.append(($0, $1, $2)) }
        trip.begin()
        trip.choose(other)
        XCTAssertEqual(bound.map(\.option), ["skate/L", "skate/L2"])
        XCTAssertEqual(Set(bound.map(\.ride)).count, 1, "The same ride")
    }
}
