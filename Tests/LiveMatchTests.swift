import XCTest
@testable import Coast

/// Live runs matched to timetable runs.
final class LiveMatchTests: XCTestCase {
    typealias F = TransitFixtures
    typealias W = TimetableWriter
    private let sunday: Int32 = 20261220

    // MARK: Helpers

    private func lMap() throws -> TransitMap { try F.laneA(["l-supplement"], at: F.at(sunday, "01:35")) }

    private func lRide(_ map: TransitMap) throws -> TransitRide {
        var query = TransitQuery(from: F.bedford, to: try F.spot(map, "L03"), date: F.at(sunday, "01:35"), skating: false, hops: false, mph: 3, reach: 0.4)
        query.maxRides = 1
        return try XCTUnwrap(map.find(query)?.rides.first)
    }

    /// The static live key of the northbound L leaving Bedford at `bedford` (31 minutes after Canarsie in lane A's fixture).
    private func northKey(_ bedford: String) -> String { F.key(W.seconds(bedford) - 1860, "N") }

    /// A live northbound L at Bedford and Union Square, `late` seconds behind its schedule.
    private func train(_ bedford: String, late: Double = 60, trip: String? = nil, start: String = "20261220") -> LiveTrain {
        let leaves = F.at(sunday, bedford) + late
        return LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: leaves, departs: leaves), .init(stop: "L03", arrives: leaves + 540, departs: leaves + 540)],
                         trip: trip ?? "AFA23GEN-L047-Sunday-00_\(northKey(bedford))21R", start: start)
    }

    private func live(_ map: TransitMap, _ trains: [LiveTrain], cancelled: [LiveTrain] = [], updated: Date) -> LiveTransit {
        var live = LiveTransit(schedule: map)
        live.set(SubwayFeed(updated: updated, trains: trains, cancelled: cancelled), for: "gtfs-l")
        return live
    }

    // Protobuf, as GTFS-realtime lays it out.
    private func varint(_ value: UInt64) -> [UInt8] {
        var value = value, out: [UInt8] = []
        while value >= 0x80 { out.append(UInt8(value & 0x7F) | 0x80); value >>= 7 }
        return out + [UInt8(value)]
    }
    private func field(_ number: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(number << 3)) + varint(value) }
    private func field(_ number: Int, _ bytes: [UInt8]) -> [UInt8] { varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes }
    private func field(_ number: Int, _ text: String) -> [UInt8] { field(number, Array(text.utf8)) }
    private func stopUpdate(_ stop: String, _ time: Date, skipped: Bool = false) -> [UInt8] {
        let event = field(2, UInt64(time.timeIntervalSince1970))
        return field(4, stop) + field(2, event) + field(3, event) + (skipped ? field(5, 1) : [])
    }
    private func entity(trip: String, start: String, cancelled: Bool = false, _ updates: [[UInt8]]) -> [UInt8] {
        let descriptor = field(1, trip) + field(3, start) + (cancelled ? field(4, 3) : []) + field(5, "L")
        return field(2, field(1, "e") + field(3, field(1, descriptor) + updates.flatMap { field(2, $0) }))
    }
    private func feed(_ updated: Date, _ entities: [[UInt8]]) throws -> SubwayFeed {
        try XCTUnwrap(SubwayFeed(Data(field(1, field(3, UInt64(updated.timeIntervalSince1970))) + entities.flatMap { $0 })))
    }

    // MARK: Subway

    func testLiveKeysMatchTheTimetable() {
        XCTAssertEqual(LiveTrain.key("AFA23GEN-L047-Sunday-00_104650_L..N21R"), "104650_L..N")
        XCTAssertEqual(LiveTrain.key("104650_L..N"), "104650_L..N")
        XCTAssertEqual(LiveTrain.key("098350_A..S58R"), "098350_A..S")
        XCTAssertEqual(LiveTrain.key("B20261220WKD_123456_GS.N01R"), "123456_GS.N")
        XCTAssertEqual(LiveTrain.key("057600_6X..N"), "057600_6X..N")
        XCTAssertNil(LiveTrain.key("L..N"))
        XCTAssertNil(LiveTrain.key("1234567_L..N"))
    }

    func testLiveTripMatchesItsScheduledRun() throws {
        let map = try lMap(), ride = try lRide(map)
        // Saturday's trips leave Bedford after midnight, on Sunday's clock.
        let saturdayFixed = ["24:01", "24:11:30", "24:24"].map { bedford -> LiveTrain in
            let leaves = F.at(20261219, bedford) + 60
            return LiveTrain(route: "L", calls: [.init(stop: "L08", arrives: leaves, departs: leaves), .init(stop: "L03", arrives: leaves + 540, departs: leaves + 540)],
                             trip: "AFA23GEN-L047-Saturday-00_\(northKey(bedford))21R", start: "20261219")
        }
        let planned = ["01:09:30", "01:21:30", "01:33:30", "01:45:30", "01:57:30"].map { train($0) }
        let trains = saturdayFixed + planned
        let now = F.at(sunday, "00:00")
        let runs = live(map, trains, updated: now).runs(for: ride, after: now, now: now, limit: 50)
        XCTAssertEqual(runs.filter { $0.source == .live }.count, trains.count)
        XCTAssertEqual(runs.filter { $0.run != nil }.count, trains.count, "Every live train matched one scheduled run")
        XCTAssertEqual(runs.compactMap(\.run?.day), Array(repeating: ServiceDay(value: 20261219), count: 3) + Array(repeating: ServiceDay(value: sunday), count: 5))
        XCTAssertEqual(runs.first?.calls.map(\.name), ["Bedford Av", "14 St-Union Sq"], "Stops named from the timetable")
    }

    func testUnmatchedLiveTrainIsAnAddedRun() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        let added = train("01:40", late: 0, trip: "098350_L..N58R")
        guard case .at(let run) = live(map, [added], updated: now).departure(for: ride, after: now, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.departs, F.at(sunday, "01:40"))
        XCTAssertEqual(run.source, .live)
        XCTAssertNil(run.run, "No timetable run has its key")
        // A key that two runs share that day is ambiguous, so the train is an added run too.
        let ambiguous = try XCTUnwrap(TransitMap(parts: [try F.flagging("l-supplement", start: W.seconds("01:45:30") - 1860, flags: 1)], at: now))
        guard case .at(let other) = live(ambiguous, [train("01:45:30")], updated: now).departure(for: ride, after: now, now: now) else {
            return XCTFail("No run")
        }
        XCTAssertEqual(other.source, .live)
        XCTAssertNil(other.run)
    }

    func testAbsenceFromTheFeedIsNotACancellation() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        // The feed is current but lists only the 01:57:30.
        guard case .at(let run) = live(map, [train("01:57:30")], updated: now).departure(for: ride, after: now + 120, now: now) else {
            return XCTFail("No run")
        }
        XCTAssertEqual(run.departs, F.at(sunday, "01:45:30"))
        XCTAssertEqual(run.source, .scheduled, "Kept and labeled scheduled, never live")
        XCTAssertNil(run.fetched)
        let list = live(map, [train("01:57:30")], updated: now).runs(for: ride, after: now + 120, now: now, limit: 3)
        XCTAssertEqual(list.map(\.source), [.scheduled, .live], "01:57:30 is the night's last dated run")
    }

    func testCancelledTripIsSkipped() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        let parsed = try feed(now, [entity(trip: "AFA23GEN-L047-Sunday-00_\(northKey("01:45:30"))21R", start: "20261220", cancelled: true, [])])
        XCTAssertEqual(parsed.trains.count, 0)
        XCTAssertEqual(parsed.cancelled.map(\.start), ["20261220"], "A cancelled trip is kept as a key")
        var state = LiveTransit(schedule: map)
        state.set(parsed, for: "gtfs-l")
        guard case .at(let run) = state.departure(for: ride, after: now + 120, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.departs, F.at(sunday, "01:57:30"), "The cancelled 01:45:30 isn't offered")
        XCTAssertEqual(run.source, .scheduled)
    }

    func testSkippedStopIsNotServed() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        let leaves = F.at(sunday, "01:45:30")
        let parsed = try feed(now, [entity(trip: "AFA23GEN-L047-Sunday-00_\(northKey("01:45:30"))21R", start: "20261220",
                                           [stopUpdate("L08N", leaves, skipped: true), stopUpdate("L06N", leaves + 180), stopUpdate("L03N", leaves + 360)])])
        XCTAssertEqual(parsed.trains.first?.calls.map(\.stop), ["L06", "L03"])
        var state = LiveTransit(schedule: map)
        state.set(parsed, for: "gtfs-l")
        guard case .at(let run) = state.departure(for: ride, after: now + 120, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.departs, F.at(sunday, "01:57:30"), "The train skips Bedford, so its run isn't offered there")
    }

    func testStaleFeedFallsBackToScheduleNotToAverages() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        let stale = live(map, [train("01:45:30", late: 240)], updated: now - 900)
        guard case .at(let run) = stale.departure(for: ride, after: now + 120, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.source, .scheduled)
        XCTAssertEqual(run.departs, F.at(sunday, "01:45:30"), "The real next run, not an average wait")
        XCTAssertEqual(run.calls.count, 4)
        // Without a schedule, the older rule holds: an old feed proves nothing.
        var old = LiveTransit()
        old.set(SubwayFeed(updated: now - 900, trains: [train("01:45:30")]), for: "gtfs-l")
        XCTAssertEqual(old.departure(for: ride, after: now + 120, now: now), .unknown)
    }

    func testLiveTrainArrivingFirstWins() throws {
        let map = try lMap(), ride = try lRide(map)
        let now = F.at(sunday, "01:35")
        guard case .at(let run) = live(map, [train("01:45:30", late: 90)], updated: now).departure(for: ride, after: now + 120, now: now) else {
            return XCTFail("No run")
        }
        XCTAssertEqual(run.source, .live)
        XCTAssertEqual(run.departs, F.at(sunday, "01:47"), "The late train's own time")
        XCTAssertEqual(run.run?.match, Timetable.fnv1a(northKey("01:45:30")))
    }

    // MARK: Buses

    private func busRide(_ map: TransitMap) throws -> TransitRide {
        var query = TransitQuery(from: F.utica, to: F.kingsPlaza, date: F.at(20261218, "07:55"), skating: false, hops: false, mph: 3, reach: 0.2)
        query.maxRides = 1
        return try XCTUnwrap(map.find(query)?.rides.first)
    }

    private func buses(_ map: TransitMap, _ visits: [LiveBus], now: Date) -> LiveTransit {
        var live = LiveTransit(schedule: map)
        live.set(visits, stop: "307026", fetched: now)
        return live
    }

    func testBusVisitNeedsTheDownstreamStop() throws {
        let map = try F.map([F.b46()], at: F.at(20261218, "07:55")), ride = try busRide(map)
        let now = F.at(20261218, "07:55")
        let avenueH = LiveBus(line: "B46", to: "AVENUE H", at: F.at(20261218, "08:00").timeIntervalSince1970, trip: "AVH-0800")
        let kingsPlaza = LiveBus(line: "B46", to: "KINGS PLAZA", at: F.at(20261218, "08:07").timeIntervalSince1970, trip: "KP-0806")
        guard case .at(let run) = buses(map, [avenueH, kingsPlaza], now: now).departure(for: ride, after: now, now: now) else {
            return XCTFail("No run")
        }
        XCTAssertEqual(run.departs, F.at(20261218, "08:07"), "The 08:00 Avenue H bus never reaches Kings Plaza")
        XCTAssertEqual(run.run?.match, Timetable.fnv1a("KP-0806"))
        // An older relay sends no trip: the destination has to be one the stop pair's patterns serve.
        let oldAvenueH = LiveBus(line: "B46", to: "AVENUE H", at: avenueH.at)
        let oldKingsPlaza = LiveBus(line: "B46", to: "KINGS PLAZA", at: kingsPlaza.at)
        guard case .at(let old) = buses(map, [oldAvenueH, oldKingsPlaza], now: now).departure(for: ride, after: now, now: now) else {
            return XCTFail("No run")
        }
        XCTAssertEqual(old.departs, F.at(20261218, "08:07"))
        XCTAssertEqual(old.source, .liveBoarding)
    }

    func testBusOnwardCallGivesLiveArrival() throws {
        let map = try F.map([F.b46()], at: F.at(20261218, "07:55")), ride = try busRide(map)
        let now = F.at(20261218, "07:55")
        var visit = LiveBus(line: "B46", to: "KINGS PLAZA", at: F.at(20261218, "08:07").timeIntervalSince1970, trip: "KP-0806")
        visit.onward = [.init(stop: "300003", at: F.at(20261218, "08:29").timeIntervalSince1970)]
        guard case .at(let run) = buses(map, [visit], now: now).departure(for: ride, after: now, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.source, .live)
        XCTAssertEqual(run.arrives, F.at(20261218, "08:29"))
        XCTAssertEqual(run.fetched, now)
    }

    func testBusNoOnwardCallIsLiveBoardingOnly() throws {
        let map = try F.map([F.b46()], at: F.at(20261218, "07:55")), ride = try busRide(map)
        let now = F.at(20261218, "07:55")
        var visit = LiveBus(line: "B46", to: "KINGS PLAZA", at: F.at(20261218, "08:07").timeIntervalSince1970, trip: "KP-0806")
        visit.onward = [.init(stop: "307027", at: F.at(20261218, "08:12").timeIntervalSince1970)]
        guard case .at(let run) = buses(map, [visit], now: now).departure(for: ride, after: now, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.source, .liveBoarding)
        XCTAssertEqual(run.arrives, F.at(20261218, "08:32"), "The scheduled 25 minutes aboard, from the live departure")
        XCTAssertEqual(run.calls.first?.departs, F.at(20261218, "08:07"))
    }

    func testOnwardCallWithoutATimeStillVouchesForTheStop() throws {
        // MTA's documented OnwardCall has no time. One untimed call must not drop the stop's visits.
        let json = #"[{"line":"B46","to":"KINGS PLAZA","at":1797598020,"trip":"UNLISTED-1","onward":[{"stop":"307027"},{"stop":"300003"}]}]"#
        let visits = try JSONDecoder().decode([LiveBus].self, from: Data(json.utf8))
        XCTAssertEqual(visits.first?.onward?.map(\.stop), ["307027", "300003"])
        let map = try F.map([F.b46()], at: F.at(20261218, "07:55")), ride = try busRide(map)
        let now = F.at(20261218, "07:55")
        var visit = try XCTUnwrap(visits.first)
        visit = LiveBus(line: visit.line, to: visit.to, at: F.at(20261218, "08:03").timeIntervalSince1970, trip: visit.trip, onward: visit.onward)
        guard case .at(let run) = buses(map, [visit], now: now).departure(for: ride, after: now, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.source, .liveBoarding, "Serves Kings Plaza, with no arrival time to show")
        XCTAssertEqual(run.departs, F.at(20261218, "08:03"))
        XCTAssertEqual(run.arrives, F.at(20261218, "08:03") + ride.scheduled * 60)
    }

    // MARK: Loop buses

    /// The Q1 passes Hub St twice: Hub St 08:00, Ring Av 08:05, Far Pl 08:10, Hub St 08:15, End St 08:20.
    private func loopMap() throws -> TransitMap {
        var w = W(part: .bus, firstDay: 20261217, dayCount: 10)
        w.stop("L1", "HUB ST", 40.700, -73.990, bus: true)
        w.stop("L2", "RING AV", 40.705, -73.985, bus: true)
        w.stop("L3", "FAR PL", 40.710, -73.990, bus: true)
        w.stop("L4", "END ST", 40.690, -73.990, bus: true)
        let route = w.route("Q1", bus: true), days = w.service((17...26).map { 20261200 + $0 })
        w.patterns.append(W.Pattern(route: route, stops: [0, 1, 2, 0, 3], headsign: "END ST", trips: [
            W.trip(W.seconds("08:00"), gaps: [300, 300, 300, 300], headsign: "END ST", service: days, key: "Q1-0800"),
        ]))
        return try F.map([w], at: F.at(20261218, "07:55"))
    }

    private func loopRide(to id: String, name: String, scheduled: Double) -> TransitRide {
        let hub = Spot(lat: 40.700, lon: -73.990), there = Spot(lat: 40.695, lon: -73.990)
        return TransitRide(route: "Q1", toward: "End St", from: TransitStop(index: 0, id: "L1", name: "Hub St", spot: hub, accessible: false, bus: true),
                           to: TransitStop(index: 1, id: id, name: name, spot: there, accessible: false, bus: true),
                           path: [hub, there], scheduledWait: 0, scheduled: scheduled, wait: 0, minutes: scheduled)
    }

    private func loopVisit(_ time: String, trip: String? = "Q1-0800", onward: [(String, String)]? = nil) -> LiveBus {
        LiveBus(line: "Q1", to: "END ST", at: F.at(20261218, time).timeIntervalSince1970, trip: trip,
                onward: onward?.map { .init(stop: $0.0, at: F.at(20261218, $0.1).timeIntervalSince1970) })
    }

    private func loopRuns(_ map: TransitMap?, _ ride: TransitRide, _ visit: LiveBus, now: Date) -> [RideDeparture] {
        var live = map.map { LiveTransit(schedule: $0) } ?? LiveTransit()
        live.set([visit], stop: "L1", fetched: now)
        return live.runs(for: ride, after: now, now: now, limit: 5).filter { $0.source != .scheduled }
    }

    func testLoopBusTakesTheDelayOfThePassNearestTheVisit() throws {
        let map = try loopMap(), toEnd = loopRide(to: "L4", name: "End St", scheduled: 5)
        // Bus Time shows the bus at Hub St at 08:17: its second pass, 2 minutes late. The first pass was at 08:00.
        let second = try XCTUnwrap(loopRuns(map, toEnd, loopVisit("08:17"), now: F.at(20261218, "08:10")).first)
        XCTAssertEqual(second.run?.match, Timetable.fnv1a("Q1-0800"))
        XCTAssertEqual(second.calls.map(\.stop), ["L1", "L4"], "Boards at the second pass, not round the loop")
        XCTAssertEqual(second.arrives, F.at(20261218, "08:22"), "The second pass's 2 minutes, not 17")
        XCTAssertEqual(second.source, .liveBoarding)
        // The same trip at its first pass, a minute late, goes round the loop.
        let first = try XCTUnwrap(loopRuns(map, toEnd, loopVisit("08:01"), now: F.at(20261218, "07:55")).first)
        XCTAssertEqual(first.calls.map(\.stop), ["L1", "L2", "L3", "L1", "L4"])
        XCTAssertEqual(first.arrives, F.at(20261218, "08:21"))
        // Eight minutes late on its first pass, the bus is nearer the second pass's 08:15 than the first's 08:00.
        // Buses run late far more than early, so it is still the first pass.
        let late = try XCTUnwrap(loopRuns(map, toEnd, loopVisit("08:08"), now: F.at(20261218, "07:55")).first)
        XCTAssertEqual(late.calls.map(\.stop), ["L1", "L2", "L3", "L1", "L4"])
        XCTAssertEqual(late.arrives, F.at(20261218, "08:28"))
        let lateToRing = loopRuns(map, loopRide(to: "L2", name: "Ring Av", scheduled: 5), loopVisit("08:08"), now: F.at(20261218, "07:55"))
        XCTAssertEqual(lateToRing.map(\.arrives), [F.at(20261218, "08:13")])
        // A little early for its second pass is still the second pass.
        let early = try XCTUnwrap(loopRuns(map, toEnd, loopVisit("08:13"), now: F.at(20261218, "08:05")).first)
        XCTAssertEqual(early.calls.map(\.stop), ["L1", "L4"])
        XCTAssertEqual(early.arrives, F.at(20261218, "08:18"))
    }

    func testLoopBusSecondPassDoesNotReachAStopBehindIt() throws {
        let map = try loopMap(), toRing = loopRide(to: "L2", name: "Ring Av", scheduled: 5)
        // Ring Av comes only after the first pass. A bus on its second pass at Hub St won't go there.
        XCTAssertEqual(loopRuns(map, toRing, loopVisit("08:16"), now: F.at(20261218, "08:10")), [])
        let first = loopRuns(map, toRing, loopVisit("08:01"), now: F.at(20261218, "07:55"))
        XCTAssertEqual(first.map(\.arrives), [F.at(20261218, "08:06")])
    }

    func testUnmatchedLoopBusNeedsItsStopAfterTheBoardingPass() throws {
        let map = try loopMap()
        // A trip the timetable doesn't know. Its onward calls start before the first pass, as MTA's docs allow.
        let calls = [("L1", "08:01"), ("L2", "08:06"), ("L3", "08:11"), ("L1", "08:16"), ("L4", "08:21")]
        let now = F.at(20261218, "07:55")
        let toRing = loopRide(to: "L2", name: "Ring Av", scheduled: 5), toEnd = loopRide(to: "L4", name: "End St", scheduled: 5)
        XCTAssertEqual(loopRuns(map, toRing, loopVisit("08:16", trip: "Q1-EXTRA", onward: calls), now: now), [],
                       "Ring Av is listed only before the 08:16 pass")
        let end = try XCTUnwrap(loopRuns(map, toEnd, loopVisit("08:16", trip: "Q1-EXTRA", onward: calls), now: now).first)
        XCTAssertEqual(end.source, .live)
        XCTAssertEqual(end.arrives, F.at(20261218, "08:21"))
        let ring = try XCTUnwrap(loopRuns(map, toRing, loopVisit("08:01", trip: "Q1-EXTRA", onward: calls), now: now).first)
        XCTAssertEqual(ring.arrives, F.at(20261218, "08:06"), "The first pass reaches Ring Av next")
        XCTAssertEqual(ring.source, .live)
        // Two untimed passes can't say which one the visit is, so they vouch for nothing.
        let untimed = LiveBus(line: "Q1", to: "END ST", at: F.at(20261218, "08:16").timeIntervalSince1970, trip: "Q1-EXTRA",
                              onward: ["L1", "L2", "L3", "L1", "L4"].map { .init(stop: $0) })
        XCTAssertEqual(loopRuns(map, toRing, untimed, now: now), [])
        // Only the first pass is timed, fifteen minutes from the visit. It isn't the visit's pass, so it vouches for nothing.
        let mixed = LiveBus(line: "Q1", to: "END ST", at: F.at(20261218, "08:16").timeIntervalSince1970, trip: "Q1-EXTRA",
                            onward: [.init(stop: "L1", at: F.at(20261218, "08:01").timeIntervalSince1970)] + ["L2", "L3", "L1", "L4"].map { .init(stop: $0) })
        XCTAssertEqual(loopRuns(map, toRing, mixed, now: now), [])
    }

    /// Without the timetable, only Bus Time's own onward call at the exit vouches for a bus (delta audit R1): a
    /// same-line visit alone could be a short turn or the other way, so it isn't live, in Plan or in the guide.
    func testWithoutTheTimetableAnInferredArrivalIsNeverLive() throws {
        let ride = loopRide(to: "L4", name: "End St", scheduled: 5), now = F.at(20261218, "07:55")
        XCTAssertEqual(loopRuns(nil, ride, loopVisit("08:17"), now: now), [], "No onward calls: no live run")
        var guide = LiveTransit()
        guide.set([loopVisit("08:17")], stop: "L1", fetched: now)
        XCTAssertEqual(guide.departures(for: ride, after: now, now: now), [], "The guide's lookup takes the same rule")
        guard case .unknown = guide.departure(for: ride, after: now, now: now) else { return XCTFail("Not live") }
        // An onward call at End St, untimed: the exit is vouched for, the departure is live, the arrival inferred.
        let untimed = LiveBus(line: "Q1", to: "END ST", at: F.at(20261218, "08:17").timeIntervalSince1970, trip: "Q1-0800",
                              onward: [.init(stop: "L4", at: nil)])
        let boarding = try XCTUnwrap(loopRuns(nil, ride, untimed, now: now).first)
        XCTAssertEqual(boarding.source, .liveBoarding)
        XCTAssertEqual(boarding.arrives, F.at(20261218, "08:22"))
        // Onward calls that reach End St give a live arrival.
        let timed = try XCTUnwrap(loopRuns(nil, ride, loopVisit("08:17", onward: [("L4", "08:24")]), now: now).first)
        XCTAssertEqual(timed.arrives, F.at(20261218, "08:24"))
        XCTAssertEqual(timed.source, .live)
        // A stop listed before the visit says nothing about the exit.
        XCTAssertEqual(loopRuns(nil, ride, loopVisit("08:17", onward: [("L4", "08:02"), ("L1", "08:17")]), now: now), [])
    }

    /// The card's badge says what is live: the trip when every ride's times are, its departure when only boarding
    /// is or a later ride is from the timetable, and nothing once its reading is older than a feed may be. The
    /// arrival says "about" when it is inferred (delta audit R1).
    func testTheLiveBadgeSaysWhatIsLiveAndGoesWithItsReading() throws {
        let ride = loopRide(to: "L4", name: "End St", scheduled: 5), now = F.at(20261218, "08:10")
        func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        func option(_ visit: LiveBus, then later: TransitStep? = nil) -> TripOption {
            var live = LiveTransit()
            live.set([visit], stop: "L1", fetched: now)
            return TripOption(id: "bus", kind: .transit, draft: Itinerary(steps: [.ride(ride)] + [later].compactMap { $0 }, extraFares: 0))
                .timed(PlanRider(mode: 2), mode: nil, live: live, at: now)
        }
        let full = option(loopVisit("08:17", onward: [("L4", "08:24")]))
        XCTAssertEqual(OptionCard.liveMark(full, at: now), "Live")
        XCTAssertEqual(PlanView.arrival(full, at: now), "Arrive \(time(F.at(20261218, "08:24")))")
        XCTAssertNil(OptionCard.liveMark(full, at: now + LiveTransit.staleAfter + 1), "The badge goes with its reading")

        let untimed = LiveBus(line: "Q1", to: "END ST", at: F.at(20261218, "08:17").timeIntervalSince1970, trip: "Q1-0800",
                              onward: [.init(stop: "L4", at: nil)])
        let boarding = option(untimed)
        XCTAssertEqual(OptionCard.liveMark(boarding, at: now), "Live departure")
        XCTAssertEqual(PlanView.arrival(boarding, at: now), "Arrive about \(time(F.at(20261218, "08:22")))")

        let onward = loopRide(to: "L5", name: "Far St", scheduled: 4)
        let mixed = option(loopVisit("08:17", onward: [("L4", "08:24")]), then: .ride(onward))
        XCTAssertEqual(OptionCard.liveMark(mixed, at: now), "Live departure", "A timetable ride after it isn't live")
        XCTAssertNil(OptionCard.liveMark(option(loopVisit("08:17")), at: now), "No vouched-for exit, no badge")
    }

    func testBusWithoutVisitsUsesTheTimetable() throws {
        let map = try F.map([F.b46()], at: F.at(20261218, "07:55")), ride = try busRide(map)
        let now = F.at(20261218, "07:55")
        guard case .at(let run) = LiveTransit(schedule: map).departure(for: ride, after: now, now: now) else { return XCTFail("No run") }
        XCTAssertEqual(run.source, .scheduled)
        XCTAssertEqual(run.departs, F.at(20261218, "08:06"))
    }

    // MARK: Alerts

    private final class AlertStub: URLProtocol {
        nonisolated(unsafe) static var fail = false
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let ok = !Self.fail && request.url?.lastPathComponent == "alerts"
            let response = HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 503, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if ok {
                let body = #"[{"routes":["L"],"header":"L delays","kind":"Delays","stops":["L08"]}]"#
                client?.urlProtocol(self, didLoad: Data(body.utf8))
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func relay() -> RelayTransit {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AlertStub.self]
        return RelayTransit(base: URL(string: "https://relay.example")!, session: URLSession(configuration: configuration))
    }

    func testExpiredAlertIsDropped() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var live = LiveTransit()
        live.set([ServiceAlert(routes: ["L"], header: "Over", kind: "Delays", stops: nil, until: now.timeIntervalSince1970 - 1),
                  ServiceAlert(routes: ["L"], header: "Ongoing", kind: "Delays", stops: nil, until: now.timeIntervalSince1970 + 600),
                  ServiceAlert(routes: ["L"], header: "Open-ended", kind: "Delays", stops: nil, until: nil)], fetched: now)
        live.expireAlerts(at: now)
        XCTAssertEqual(live.alerts.map(\.header), ["Ongoing", "Open-ended"])
        let decoded = try? JSONDecoder().decode(ServiceAlert.self, from: Data(#"{"routes":["L"],"header":"h","kind":"Delays","until":1800000600}"#.utf8))
        XCTAssertEqual(decoded?.until, 1_800_000_600)
    }

    func testFailedAlertFetchKeepsAlertsTenMinutesOnly() async {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let ride = TransitRide(route: "L", toward: "8 Av", from: TransitStop(index: 0, id: "L08", name: "Bedford Av", spot: F.bedford, accessible: false, bus: false),
                               to: TransitStop(index: 1, id: "L03", name: "14 St-Union Sq", spot: F.unionSquare, accessible: false, bus: false),
                               path: [F.bedford, F.unionSquare], scheduledWait: 5, scheduled: 6, wait: 5, minutes: 6)
        AlertStub.fail = false
        var live = await relay().update(LiveTransit(), for: [ride], at: start)
        XCTAssertEqual(live.alerts.count, 1)
        AlertStub.fail = true
        live = await relay().update(live, for: [ride], at: start + 590)
        XCTAssertEqual(live.alerts.count, 1, "A failed fetch keeps the last alerts for a while")
        live = await relay().update(live, for: [ride], at: start + 610)
        XCTAssertEqual(live.alerts.count, 0, "Never more than 10 minutes after the last good fetch")
        AlertStub.fail = false
    }
}
