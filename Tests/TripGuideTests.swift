import SwiftUI
import XCTest
@testable import Coast

/// Stands in for the board session. Records what trip guidance asked for; never touches a radio.
@MainActor
private final class FakeRides: TripRideControl {
    enum Start { case atOnce, waits, fails }
    var connected = true
    var recording: (id: UUID, trip: UUID?)?
    var awaitingMileage = false
    var start = Start.atOnce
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
    private let domino = Spot(lat: 40.7146, lon: -73.9681)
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
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2)),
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
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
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
        buses.buses = ["301": [LiveBus(line: "B62", to: "LIC", at: (now + 600).timeIntervalSince1970),
                               LiveBus(line: "B32", to: "X", at: (now + 300).timeIntervalSince1970),
                               LiveBus(line: "B62", to: "LIC", at: (now + 240).timeIntervalSince1970)]]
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
        XCTAssertEqual(first.board.departures.first, now + 720)
        let leave = try XCTUnwrap(first.leaveBy)
        XCTAssertEqual(leave.timeIntervalSince(now), 720 - (skate.planned + TripTiming.platformBuffer) * 60 - LiveTransit.margin, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(leave, now)

        let scheduled = try XCTUnwrap(TripTiming.plan(mixed(), live: LiveTransit(), now: now))
        XCTAssertFalse(scheduled.board.live)
        XCTAssertNil(scheduled.leaveBy, "No made-up departure without live times")
        XCTAssertEqual(scheduled.board.every, 6, "Ten trains an hour: a 4-minute wait is 3 minutes plus 1 to board")
        XCTAssertEqual(TripGuideView.departures(scheduled.board, ride: lRide, now: now), "About every 6 min")
        XCTAssertEqual(TripGuideView.departures(TripTiming.Board(departures: [now + 120, now + 540, now + 900], every: 8), ride: lRide, now: now),
                       "Next in 2, 9, 15 min")
        XCTAssertNil(TripTiming.plan(TripOption(id: "skate", kind: .skate, draft: Itinerary(steps: [
            .move(TransitMove(from: domino, to: park, toward: "", miles: 3, minutes: 0))
        ], extraFares: 0)), live: feed, now: now), "Nothing to catch on a skate")
    }

    func testLegsFollowTheItinerary() {
        let change = TransitRide(route: "6", toward: "Pelham Bay", from: stop("635", "14 St-Union Sq", union), to: stop("631", "Grand Central", park),
                                 path: [union, park], scheduledWait: 3, scheduled: 7, wait: 3, minutes: 7)
        let option = TripOption(id: "x", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 3, station: 2)),
            .ride(lRide),
            .move(TransitMove(from: union, to: union, toward: "14 St-Union Sq", miles: 0, minutes: 0, station: 3, inStation: true)),
            .ride(change),
            .move(TransitMove(from: park, to: park, toward: "", miles: 0.1, minutes: 1, station: 2, walking: true))
        ], extraFares: 0))
        let legs = TripLeg.build(option, destination: "Grand Central")
        XCTAssertEqual(legs.map(\.kind), [.skate, .ride, .ride, .walk])
        XCTAssertEqual(legs.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(legs[0].title, "Skate to Bedford Av")
        XCTAssertEqual(legs[1].title, "L toward 8 Av")
        XCTAssertEqual(legs[2].change, "14 St-Union Sq")
        XCTAssertEqual(legs[3].title, "Walk to Grand Central")
    }

    // MARK: Steps from location

    func testStepsAdvanceFromLocation() {
        let rides = FakeRides()
        let trip = guide(rides: rides)
        trip.begin()
        XCTAssertEqual(trip.index, 0)
        trip.ingest(fix(domino))
        XCTAssertEqual(trip.index, 0, "Still at start")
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
        XCTAssertEqual(trip.state, .arrived)
        trip.ingest(fix(domino))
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
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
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
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0, station: 2, walking: true)),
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
        // From the same two stops, the local leaves sooner but the express arrives first.
        let local = TransitRide(route: "6", toward: "Brooklyn Bridge", from: stop("L08", "Bedford Av", bedford),
                                to: stop("L03", "14 St-Union Sq", union), path: [bedford, union], scheduledWait: 4, scheduled: 12, wait: 4, minutes: 12)
        let feed = live([train("6", [("L08", 8), ("L03", 24)]), train("6X", [("L08", 12), ("L03", 20)])], feed: "gtfs")
        let option = mixed(feed, ride: local)
        XCTAssertEqual(option.rides.first?.route, "6X", "The itinerary takes the earliest arrival")
        let board = TripTiming.board(for: option.rides[0], live: feed, reaching: now, now: now)
        XCTAssertEqual(board.departures, [now + 720], "The local's 8 min isn't shown for the express")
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
        XCTAssertEqual(current.board(for: 1, now: now)?.departures, [now + 720])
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
        XCTAssertEqual(trip.board(for: 1, now: now)?.departures, [now + 720], "The cached times stay on screen")

        let newer = guide(rides: rides, source: SteppedLive(feeds: [feed, live([train("L", [("L08", 14), ("L03", 23)])], age: 5)]))
        newer.begin()
        _ = await newer.refresh()
        let changed = await newer.refresh()
        XCTAssertTrue(changed, "A feed with a newer timestamp counts")
        XCTAssertEqual(newer.failures, 0)
    }

    func testLiveTimesStopRefreshingOnTheLastRide() async {
        let trip = guide(rides: FakeRides(), source: FixedLive(live: live([train("L", [("L08", 12), ("L03", 21)])])))
        trip.begin()
        XCTAssertTrue(trip.ridesAhead)
        trip.next()
        XCTAssertEqual(trip.leg.kind, .ride)
        XCTAssertFalse(trip.ridesAhead, "Nothing reads live times while riding the last train")
        let fetched = await trip.refresh()
        XCTAssertFalse(fetched)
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

    // MARK: Regressions

    /// Hosts the view modifier TripGuideView uses, as the full-screen cover would, and lets SwiftUI lay it out.
    private func present(_ trip: TripGuide, _ rides: FakeRides) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let state = TripSessionSync.State(ride: rides.recording?.id, awaiting: rides.awaitingMileage, connected: rides.connected)
        window.rootViewController = UIHostingController(rootView: Color.clear.modifier(TripSessionSync(guide: trip, state: state)))
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return window
    }

    /// M5: the start lands between `begin()` and the cover's first frame, then nothing changes.
    func testAStartThatLandsBeforeTheTripViewAppearsIsTagged() throws {
        let rides = FakeRides()
        rides.start = .waits
        let trip = guide(rides: rides)
        trip.begin()
        rides.finishStarting()
        let window = try present(trip, rides)
        defer { window.isHidden = true }
        XCTAssertTrue(trip.recording, "The first appearance tags the ride")
        XCTAssertEqual(rides.tagged.count, 1)
        XCTAssertFalse(trip.starting)
        trip.next()
        XCTAssertEqual(rides.boundaries, [.start, .finish], "So boarding ends it")

        let failing = FakeRides()
        failing.start = .waits
        let other = guide(rides: failing)
        other.begin()
        failing.failStarting()
        let second = try present(other, failing)
        defer { second.isHidden = true }
        XCTAssertEqual(other.notice, TripGuide.didNotStart, "A failure before the first frame is shown too")
        XCTAssertTrue(other.offersSkate)
        XCTAssertFalse(other.starting)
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
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 3, station: 2)),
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

    /// N4: the scheduled frequency is the real gap between trains.
    func testScheduledFrequencyIsTheHeadway() {
        XCTAssertEqual(TripTiming.every(lRide), 6, "Ten trains an hour")
        let bus = TransitRide(route: "B62", toward: "Downtown Brooklyn", from: stop("1", "Bedford Av", bedford, bus: true),
                              to: stop("2", "Union Sq", union, bus: true), path: [bedford, union],
                              scheduledWait: 30.0 / 4 + 0.5, scheduled: 20, wait: 8, minutes: 20)
        XCTAssertEqual(TripTiming.every(bus), 15, "Four buses an hour")
        let frequent = TransitRide(route: "L", toward: "8 Av", from: stop("L08", "Bedford Av", bedford), to: stop("L03", "Union Sq", union),
                                   path: [bedford, union], scheduledWait: 30.0 / 30 + 1, scheduled: 9, wait: 2, minutes: 9)
        XCTAssertEqual(TripTiming.every(frequent), 2)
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
        XCTAssertEqual(TripGuideView.stepAnnouncement(train), "Step 2 of 3. L toward 8 Av")

        let bus = TransitRide(route: "B62", toward: "Downtown Brooklyn", from: stop("1", "Bedford Av", bedford, bus: true),
                              to: stop("2", "Union Sq", union, bus: true), path: [bedford, union],
                              scheduledWait: 8, scheduled: 20, wait: 8, minutes: 20)
        let option = TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [
            .move(TransitMove(from: domino, to: bedford, toward: "Bedford Av", miles: 0.4, minutes: 0)),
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
