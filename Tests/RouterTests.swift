import XCTest
@testable import Coast

/// RAPTOR over timetable parts.
final class RouterTests: XCTestCase {
    typealias F = TransitFixtures
    private let sunday: Int32 = 20261220

    private func walk(_ from: Spot, _ to: Spot, _ date: Date, reach: Double = 0.4, rides: Int = 3) -> TransitQuery {
        var query = TransitQuery(from: from, to: to, date: date, skating: false, hops: false, mph: 3, reach: reach)
        query.maxRides = rides
        return query
    }

    // MARK: Lane A's L fixtures (worked examples E1 and E3c on Sunday 20 December)

    private func lMap(_ name: String) throws -> TransitMap { try F.laneA([name], at: F.at(sunday, "01:35")) }

    func testBedfordAtOneThirtyFiveRegularWaitsNineteenMinutes() throws {
        let map = try lMap("l-sunday")
        let trip = try XCTUnwrap(map.find(walk(F.bedford, try F.spot(map, "L03"), F.at(sunday, "01:35"))))
        let ride = try XCTUnwrap(trip.rides.first)
        XCTAssertEqual(trip.rides.count, 1)
        XCTAssertEqual(ride.from.id, "L08")
        XCTAssertEqual(ride.to.id, "L03")
        XCTAssertEqual(ride.scheduledDeparts, F.at(sunday, "01:54"), "01:34 has gone; the next is 01:54")
        let access = try XCTUnwrap(trip.moves.first)
        XCTAssertNotNil(access.entrance, "In by the station's entrance")
        XCTAssertEqual(access.minutes + access.station + ride.wait, 19, accuracy: 0.02, "19 minutes from 01:35 to 01:54, door to train")
        XCTAssertEqual(ride.stops, 3)
        XCTAssertEqual(ride.source, .scheduled)
        XCTAssertNil(ride.departs, "Scheduled times never fill the live departure")
        XCTAssertEqual(ride.toward, "8 Av")
        XCTAssertEqual(ride.calls.map(\.stop), ["L08", "L06", "L05", "L03"])
        XCTAssertEqual(ride.run?.day, ServiceDay(value: sunday))
        XCTAssertEqual(ride.path.first, ride.from.spot)
        XCTAssertEqual(ride.path.last, ride.to.spot)
        XCTAssertGreaterThan(ride.path.count, ride.calls.count, "Drawn along the shape")
    }

    func testBedfordAtOneThirtyFiveSupplementedBoardsAtOneFortyFive() throws {
        let map = try lMap("l-supplement")
        let trip = try XCTUnwrap(map.find(walk(F.bedford, try F.spot(map, "L03"), F.at(sunday, "01:35"))))
        let ride = try XCTUnwrap(trip.rides.first)
        XCTAssertEqual(ride.scheduledDeparts, F.at(sunday, "01:45:30"))
        XCTAssertEqual(ride.scheduledArrives, F.at(sunday, "01:54:30"))
        XCTAssertEqual(ride.stops, 3)
        XCTAssertEqual(ride.to.id, "L03")
        XCTAssertEqual(ride.path, ride.calls.map(\.spot), "A run without a shape is drawn through its stops")
        let exit = try XCTUnwrap(trip.moves.last)
        XCTAssertEqual(trip.minutes, 19.5 + exit.minutes + exit.station, accuracy: 0.02, "Door to door: to 01:54:30, then out")
        XCTAssertEqual(map.runs(for: ride, after: F.at(sunday, "01:46"), limit: 2).map(\.departs), [F.at(sunday, "01:57:30")],
                       "01:57:30 is the last dated run")
    }

    func testShortTurnNeverCarriesARiderPastItsEnd() throws {
        let map = try lMap("l-supplement")
        let trips = map.itineraries(walk(try F.spot(map, "L03"), try F.spot(map, "L29"), F.at(sunday, "01:35")))
        XCTAssertFalse(trips.isEmpty)
        for trip in trips {
            XCTAssertEqual(trip.rides.last?.to.id, "L29")
            for ride in trip.rides where ride.toward == "Broadway Junction" {
                XCTAssertFalse(ride.calls.contains { $0.stop == "L29" }, "A short turn ends at Broadway Junction")
                XCTAssertEqual(ride.to.id, "L22")
            }
        }
    }

    func testB46KingsPlazaNeverBoardsAnAvenueHBus() throws {
        let map = try F.map([F.b46()], at: F.at(20261218, "07:59"))
        let trips = map.itineraries(walk(F.utica, F.kingsPlaza, F.at(20261218, "07:59"), reach: 0.2))
        let first = try XCTUnwrap(trips.first?.rides.first)
        XCTAssertEqual(first.toward, "Kings Plaza")
        XCTAssertEqual(first.scheduledDeparts, F.at(20261218, "08:06"))
        for trip in trips {
            for ride in trip.rides { XCTAssertNotEqual(ride.toward, "Avenue H", "The 08:00 Avenue H bus doesn't go to Kings Plaza") }
        }
    }

    func testSubwayToBusAndBack() throws {
        let date = F.at(20261218, "07:55")
        let map = try F.map([F.three(), F.b46()], at: date)
        let there = try XCTUnwrap(map.find(walk(F.franklin, F.kingsPlaza, date, reach: 0.2)))
        XCTAssertEqual(there.rides.map(\.line), ["3", "B46"])
        XCTAssertEqual(there.rides.map(\.to.id), ["250", "300003"])
        let link = try XCTUnwrap(there.moves.first { $0.from == there.rides[0].to.spot })
        XCTAssertFalse(link.inStation, "A street walk from the station to the bus")
        XCTAssertEqual(link.station, 2, "Stairs on the subway end only")
        let back = try XCTUnwrap(map.find(walk(F.kingsPlaza, F.franklin, date, reach: 0.2)))
        XCTAssertEqual(back.rides.map(\.line), ["B46", "3"])
        var here = F.franklin
        for step in there.steps {
            switch step {
            case .move(let move): XCTAssertEqual(move.from, here); here = move.to
            case .ride(let ride):
                XCTAssertEqual(ride.from.spot, here)
                XCTAssertGreaterThanOrEqual(ride.wait * 60, LiveTransit.margin - 0.5, "Every boarding leaves the 45 s margin")
                here = ride.to.spot
            }
        }
        XCTAssertEqual(here, F.kingsPlaza)
    }

    func testTransferMinimumIsHonored() throws {
        let date = F.at(20261218, "07:55")
        let map = try F.laneA(["transfer"], at: date)
        let trip = try XCTUnwrap(map.find(walk(try F.spot(map, "301"), try F.spot(map, "402"), date, reach: 0.2)))
        XCTAssertEqual(trip.rides.map(\.line), ["3", "4"])
        XCTAssertEqual(trip.rides[1].scheduledDeparts, F.at(20261218, "08:14"), "08:12 is 2 minutes after 08:10: under the 3-minute change")
        XCTAssertEqual(trip.moves[1].station, 3, "The station's own change time")
        XCTAssertTrue(trip.moves[1].inStation)
    }

    func testNoBoardingWherePickupIsForbidden() throws {
        let date = F.at(20261218, "07:55")
        let second = Spot(lat: 40.700, lon: -73.970), third = Spot(lat: 40.700, lon: -73.950)
        XCTAssertNotNil(try F.map([F.restricted()], at: date).find(walk(second, third, date, reach: 0.2)))
        XCTAssertNil(try F.map([F.restricted(flags: [0, Timetable.pickupForbidden, 0])], at: date).find(walk(second, third, date, reach: 0.2)))
    }

    func testNoAlightingWhereDropOffIsForbidden() throws {
        let date = F.at(20261218, "07:55")
        let first = Spot(lat: 40.700, lon: -73.990), second = Spot(lat: 40.700, lon: -73.970)
        XCTAssertNotNil(try F.map([F.restricted()], at: date).find(walk(first, second, date, reach: 0.2)))
        XCTAssertNil(try F.map([F.restricted(flags: [0, Timetable.dropOffForbidden, 0])], at: date).find(walk(first, second, date, reach: 0.2)))
    }

    func testLastBusThenNothing() throws {
        let evening = F.at(20261218, "22:30")
        let map = try F.map([F.b46()], at: evening)
        let last = try XCTUnwrap(map.find(walk(F.utica, F.kingsPlaza, evening, reach: 0.2)))
        XCTAssertEqual(last.rides[0].scheduledDeparts, F.at(20261218, "23:00"))
        let late = F.at(20261218, "23:30")
        XCTAssertNil(map.find(walk(F.utica, F.kingsPlaza, late, reach: 0.2)))
        let live = LiveTransit(schedule: map)
        XCTAssertEqual(live.departure(for: last.rides[0], after: late, now: late), .notRunning)
        XCTAssertEqual(map.runs(for: last.rides[0], after: late, limit: 3).first?.departs, F.at(20261219, "08:06"), "Tomorrow's first bus")
    }

    func testTheFortyFiveSecondBoundary() throws {
        let date = F.at(20261218, "08:00")
        let map = try F.map([F.restricted()], at: date)
        let first = Spot(lat: 40.700, lon: -73.990), third = Spot(lat: 40.700, lon: -73.950)
        let caught = try XCTUnwrap(map.find(walk(first, third, date, reach: 0.2)))
        XCTAssertEqual(caught.rides[0].scheduledDeparts, F.at(20261218, "08:00:45"), "Leaves exactly 45 s after the rider arrives")
        let missed = try XCTUnwrap(map.find(walk(first, third, date + 1, reach: 0.2)))
        XCTAssertEqual(missed.rides[0].scheduledDeparts, F.at(20261218, "08:20"), "44 s is too little")
    }

    func testOvertakingRunIsFoundAndFIFOHolds() throws {
        let date = F.at(20261218, "07:55")
        let map = try F.laneA(["overtake"], at: date)
        let trip = try XCTUnwrap(map.find(walk(try F.spot(map, "910001", bus: true), try F.spot(map, "910004", bus: true), date, reach: 0.2)))
        XCTAssertEqual(trip.rides[0].scheduledDeparts, F.at(20261218, "08:05"))
        XCTAssertEqual(trip.rides[0].scheduledArrives, F.at(20261218, "08:20"), "The fast run, not the 08:00 that arrives at 08:30")
        let network = map.network
        for day in [20261218, 20261220] as [Int32] {
            let slice = network.slice(ServiceDay(value: day))
            for (index, pattern) in network.patterns.enumerated() {
                let part = network.parts[pattern.part]
                let trips = slice.trips[Int(slice.start[index])..<Int(slice.start[index + 1])].map(Int.init)
                for position in 0..<pattern.stopCount {
                    let times = trips.map { part.departure(trip: $0, position) }
                    XCTAssertEqual(times, times.sorted(), "No run overtakes another in one pattern on \(day)")
                }
            }
        }
    }

    func testRaptorMatchesReferenceScan() throws {
        var rng = SeededGenerator(seed: 2026)
        var checked = 0
        for seed in 1...4 {
            let writer = F.random(seed: UInt64(seed))
            let part = try Timetable(data: writer.data(), generation: "random")
            let reference = ReferenceScan(part: part)
            for _ in 0..<50 {
                let day = [20261218, 20261219, 20261220, 20261221][Int.random(in: 0..<4, using: &rng)]
                let date = F.at(Int32(day), String(format: "%02d:%02d:%02d", Int.random(in: 4...25, using: &rng),
                                                   Int.random(in: 0...59, using: &rng), Int.random(in: 0...59, using: &rng)))
                let from = writer.stops.randomElement(using: &rng)!, to = writer.stops.randomElement(using: &rng)!
                let start = Spot(lat: from.lat, lon: from.lon), end = Spot(lat: to.lat, lon: to.lon)
                guard start != end, let map = TransitMap(parts: [part], at: date) else { continue }
                let query = walk(start, end, date, reach: 0.3, rides: 4)
                let trips = map.itineraries(query)
                let expected = reference.earliest(from: start, to: end, at: date, reach: 0.3, mph: 3, rides: 4)
                let found = trips.last.map { date.addingTimeInterval($0.minutes * 60) }
                XCTAssertEqual(found?.timeIntervalSince1970 ?? 0, expected?.timeIntervalSince1970 ?? 0, accuracy: 1,
                               "seed \(seed) \(from.id)→\(to.id) at \(date)")
                for trip in trips {
                    XCTAssertLessThanOrEqual(trip.rides.count, 4)
                    for ride in trip.rides {
                        XCTAssertGreaterThanOrEqual(ride.wait * 60, LiveTransit.margin - 0.5, "Impossible boarding")
                        let run = try XCTUnwrap(ride.run)
                        let record = part.trip(Int(run.trip))
                        XCTAssertTrue(part.runs(service: record.service, on: run.day), "The run doesn't run that day")
                    }
                }
                checked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 190)
    }

    func testExpiredPartDropsOnlyItsMode() throws {
        let date = F.at(20270103, "08:00")
        let subway = F.three(validThrough: 20270515), bus = F.b46(validThrough: 20270102)
        let map = try F.map([subway, bus], at: date)
        XCTAssertTrue(map.covers(.subway, at: date))
        XCTAssertFalse(map.covers(.bus, at: date), "busExpired")
        XCTAssertFalse(map.stops.contains { $0.bus })
        XCTAssertEqual(map.infos.map(\.part), [.subway])
        let before = try F.map([subway, bus], at: F.at(20270102, "08:00"))
        XCTAssertTrue(before.covers(.bus, at: F.at(20270102, "08:00")))
        XCTAssertNil(TransitMap(parts: [try Timetable(data: bus.data(), generation: "bus")], at: date), "Nothing covers the day")
    }

    func testCancelledSearchReturnsNothing() async throws {
        let date = F.at(sunday, "01:35")
        let map = try lMap("l-supplement")
        let query = walk(F.bedford, try F.spot(map, "L03"), date)
        XCTAssertFalse(map.itineraries(query).isEmpty)
        let task = Task { () -> [Itinerary] in
            while !Task.isCancelled { await Task.yield() }
            return map.itineraries(query)
        }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.isEmpty)
    }

    func testEachRoundThatArrivesSoonerIsAnOption() throws {
        // Each returned option arrives strictly sooner than the one before, with more rides.
        let map = try F.map([F.three(), F.b46()], at: F.at(20261218, "07:55"))
        let trips = map.itineraries(walk(F.franklin, F.kingsPlaza, F.at(20261218, "07:55"), reach: 0.2, rides: 4))
        let arrivals = trips.map(\.minutes)
        XCTAssertEqual(arrivals, arrivals.sorted(by: >))
        XCTAssertEqual(Set(arrivals).count, arrivals.count)
        XCTAssertEqual(trips.map(\.rides.count), trips.map(\.rides.count).sorted())
    }

    func testScheduledRunsForRetiming() throws {
        let date = F.at(sunday, "01:35")
        let map = try lMap("l-supplement")
        let ride = try XCTUnwrap(map.find(walk(F.bedford, try F.spot(map, "L03"), date))?.rides.first)
        let runs = map.runs(for: ride, after: F.at(sunday, "01:30"), limit: 3)
        XCTAssertEqual(runs.map(\.departs), [F.at(sunday, "01:33:30"), F.at(sunday, "01:45:30"), F.at(sunday, "01:57:30")],
                       "The regular 01:34 and 01:54 don't run on the 20th")
        XCTAssertEqual(runs.map(\.source), [.scheduled, .scheduled, .scheduled])
        XCTAssertEqual(runs.first?.calls.count, 4)
        XCTAssertEqual(runs.last?.arrives, F.at(sunday, "02:06:30"))
        XCTAssertEqual(map.runs(for: ride, after: F.at(sunday, "01:58"), limit: 2), [], "Nothing later that night")
    }

    // MARK: Lane A's calendar fixtures

    func testOvernightRunsBelongToTheirServiceDay() throws {
        let friday: Int32 = 20261218
        let map = try F.laneA(["overnight"], at: F.at(friday, "23:58"))
        let from = try F.spot(map, "G20"), to = try F.spot(map, "G22")
        let late = try XCTUnwrap(map.find(walk(from, to, F.at(friday, "23:58"), reach: 0.1))?.rides.first)
        XCTAssertEqual(late.scheduledDeparts, F.at(friday, "24:30"))
        XCTAssertEqual(late.scheduledArrives, F.at(friday, "24:50"))
        // Saturday 01:00 by the clock is Friday's 25:00: yesterday's service is searched too.
        let saturday = try F.laneA(["overnight"], at: F.at(20261219, "01:00"))
        let last = try XCTUnwrap(saturday.find(walk(from, to, F.at(20261219, "01:00"), reach: 0.1))?.rides.first)
        XCTAssertEqual(last.scheduledDeparts, F.at(friday, "25:10"))
        XCTAssertEqual(last.run?.day, ServiceDay(value: friday))
        XCTAssertNil(saturday.find(walk(from, to, F.at(20261219, "01:30"), reach: 0.1)), "Saturday has no service")
    }

    func testTimesCountFromNoonMinusTwelveHoursAcrossClockChanges() throws {
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        // Spring forward (14 March 2027) and fall back (7 November 2027): the 01:30 run leaves 1.5 hours after the
        // service day's origin, which is 00:30 and 01:30 on the clock.
        for (day, clock) in [(20270314, 30), (20270307, 90), (20271107, 90)] as [(Int32, Int)] {
            let origin = ServiceDay(value: day).origin
            let map = try F.laneA(["dst"], at: origin + 1800)
            let ride = try XCTUnwrap(map.find(walk(try F.spot(map, "G20"), try F.spot(map, "G21"), origin + 1800, reach: 0.1))?.rides.first)
            XCTAssertEqual(ride.scheduledDeparts, origin + 5400, "\(day)")
            let parts = newYork.dateComponents([.hour, .minute], from: try XCTUnwrap(ride.scheduledDeparts))
            XCTAssertEqual((parts.hour ?? 0) * 60 + (parts.minute ?? 0), clock, "\(day)")
        }
    }

    func testChristmasBusesRunSaturdaysSchedule() throws {
        let map = try F.laneA(["bus-holiday"], at: F.at(20261224, "07:55"))
        let from = try F.spot(map, "920001", bus: true), to = try F.spot(map, "920003", bus: true)
        XCTAssertEqual(map.find(walk(from, to, F.at(20261224, "07:55"), reach: 0.1))?.rides.first?.scheduledDeparts, F.at(20261224, "08:00"))
        XCTAssertEqual(map.find(walk(from, to, F.at(20261225, "07:55"), reach: 0.1))?.rides.first?.scheduledDeparts, F.at(20261225, "09:00"),
                       "No weekday bus on 25 December")
    }

    func testMergedBusFilesSwitchOnTheNewFilesFirstDay() throws {
        let map = try F.laneA(["transition"], at: F.at(20261230, "06:55"))
        let from = try F.spot(map, "930001", bus: true), to = try F.spot(map, "930002", bus: true)
        XCTAssertEqual(map.find(walk(from, to, F.at(20261230, "06:55"), reach: 0.1))?.rides.first?.scheduledDeparts, F.at(20261230, "07:00"))
        XCTAssertEqual(map.find(walk(from, to, F.at(20270104, "06:55"), reach: 0.1))?.rides.first?.scheduledDeparts, F.at(20270104, "07:05"))
    }

    func testLoopRevisitAndRestrictedEnds() throws {
        let date = F.at(20261218, "06:55")
        let map = try F.laneA(["restricted-loop"], at: date)
        func spot(_ id: String) throws -> Spot { try F.spot(map, id, bus: true) }
        let around = try XCTUnwrap(map.find(walk(try spot("900004"), try spot("900002"), date, reach: 0.05))?.rides.first)
        XCTAssertEqual(around.scheduledDeparts, F.at(20261218, "07:07"), "On round the loop to its second call at 900002")
        XCTAssertEqual(around.scheduledArrives, F.at(20261218, "07:10"))
        for trip in map.itineraries(walk(try spot("900003"), try spot("900001"), date, reach: 0.05)) {
            XCTAssertFalse(trip.rides.contains { $0.to.id == "900001" }, "No drop-off at the first stop")
        }
        for trip in map.itineraries(walk(try spot("900005"), try spot("900004"), date, reach: 0.05)) {
            XCTAssertFalse(trip.rides.contains { $0.from.id == "900005" }, "No pickup at the last stop")
        }
    }

    // MARK: Real slices of the 17 December files (moved from PlanTests, which used the JSON schedules)

    private let bedford = Spot(lat: 40.7177, lon: -73.9571), unionSquare = Spot(lat: 40.7359, lon: -73.9911)

    private func slice(_ date: Date, regular: Bool = false) throws -> TransitMap {
        try F.laneA([regular ? "nyc-20261217-subway-regular" : "nyc-20261217-subway", "nyc-20261217-bus"], at: date)
    }

    func testDirectSubwayTrip() throws {
        let morning = F.at(20261218, "08:00"), night = F.at(20261218, "27:00")
        let rush = try XCTUnwrap(try slice(morning).find(.init(from: bedford, to: unionSquare, date: morning, skating: false, mph: 3, reach: 0.4)))
        XCTAssertEqual(rush.rides.map(\.line), ["L"])
        XCTAssertEqual(rush.rides[0].from.name, "Bedford Av")
        XCTAssertEqual(rush.rides[0].from.id, "L08")
        XCTAssertEqual(rush.rides[0].stops, 3)
        XCTAssertTrue((8...27).contains(rush.minutes), "\(rush.minutes)")
        let late = try XCTUnwrap(try slice(night).find(.init(from: bedford, to: unionSquare, date: night, skating: false, mph: 3, reach: 0.4)))
        XCTAssertGreaterThan(late.minutes, rush.minutes)
    }

    func testRealSlicesKeepTheWorkedExamples() throws {
        let at = F.at(sunday, "01:35")
        func next(_ regular: Bool) throws -> TransitRide {
            let map = try slice(at, regular: regular)
            var query = walk(try F.spot(map, "L08"), try F.spot(map, "L03"), at, reach: 0.4, rides: 1)
            query.skating = false
            return try XCTUnwrap(map.find(query)?.rides.first)
        }
        XCTAssertEqual(try next(true).scheduledDeparts, F.at(sunday, "01:54"), "E1: 19 minutes at Bedford on the regular file")
        let planned = try next(false)
        XCTAssertEqual(planned.scheduledDeparts, F.at(sunday, "01:45:30"), "E3c: the supplemented file's 01:45:30")
        XCTAssertEqual(planned.stops, 3)
        XCTAssertEqual(planned.calls.map(\.stop), ["L08", "L06", "L05", "L03"])
        // E4: every B46 pattern from Utica Av serves the next stops.
        let network = try slice(F.at(20261218, "08:00")).network
        let utica = try XCTUnwrap(network.stop(id: "307026", bus: true)), church = try XCTUnwrap(network.stop(id: "308799", bus: true))
        let headsigns = Set(network.patterns(ofRoute: "B46").filter { network.positions(Int($0), from: utica, to: church) != nil }
            .map { network.headsign(Int($0)) })
        XCTAssertEqual(headsigns, ["AVENUE H via UTICA", "FILLMORE AV", "KINGS PLAZA via UTICA"])
    }

    func testStepsConnectAndReturnTripIsSimilar() throws {
        let noon = F.at(20261218, "12:00")
        let map = try slice(noon)
        let museum = Spot(lat: 40.7813, lon: -73.9740)
        let there = try XCTUnwrap(map.find(.init(from: bedford, to: museum, date: noon, hops: false, reach: 0.5)))
        let back = try XCTUnwrap(map.find(.init(from: museum, to: bedford, date: noon, hops: false, reach: 0.5)))
        XCTAssertGreaterThanOrEqual(there.rides.count, 2)
        XCTAssertEqual(there.minutes, back.minutes, accuracy: 12)
        XCTAssertEqual(there.steps.first.flatMap { if case .move(let move) = $0 { move.from } else { nil } }, bedford)
        XCTAssertEqual(there.steps.last.flatMap { if case .move(let move) = $0 { move.to } else { nil } }, museum)
        var here = bedford
        for step in there.steps {
            switch step {
            case .move(let move): XCTAssertEqual(move.from, here); here = move.to
            case .ride(let ride):
                XCTAssertEqual(ride.from.spot, here)
                XCTAssertEqual(ride.path.first, ride.from.spot)
                XCTAssertEqual(ride.path.last, ride.to.spot)
                here = ride.to.spot
            }
        }
    }

    func testBusesFillSubwayGaps() throws {
        // Utica Av at Avenue J to Kings Plaza. No train goes there, and the B46 does.
        let noon = F.at(20261218, "12:00")
        let trip = try slice(noon).find(.init(from: Spot(lat: 40.6215, lon: -73.9275), to: Spot(lat: 40.6095, lon: -73.9206),
                                             date: noon, skating: false, mph: 3, reach: 0.5))
        let ride = try XCTUnwrap(trip?.rides.first)
        XCTAssertTrue(ride.bus)
        XCTAssertTrue(ride.line.hasPrefix("B46"), ride.line)
    }

    func testBannedLineFindsAnotherWay() throws {
        let noon = F.at(20261218, "12:00")
        let other = try slice(noon).find(.init(from: bedford, to: unionSquare, date: noon, banned: ["L"]))
        XCTAssertFalse(try XCTUnwrap(other).rides.contains { $0.line == "L" })
    }

    func testServiceFollowsTheCalendar() throws {
        // The Z runs on weekday mornings only. Christmas 2026 is a Friday on a Sunday schedule.
        let others: Set<String> = ["J", "M", "L", "G", "A", "C", "3", "4"]
        func runsZ(_ day: Int32) throws -> Bool {
            let date = F.at(day, "07:20"), map = try slice(date)
            let query = TransitQuery(from: try F.spot(map, "J27"), to: try F.spot(map, "M16"), date: date, skating: false, mph: 3,
                                     reach: 0.2, banned: others)
            return map.find(query)?.rides.contains { $0.route == "Z" } ?? false
        }
        XCTAssertTrue(try runsZ(20261218))
        XCTAssertFalse(try runsZ(20261219))
        XCTAssertFalse(try runsZ(20261225))
        let lastBusDay = try slice(F.at(20270102, "12:00"))
        XCTAssertTrue(lastBusDay.covers(.bus, at: F.at(20270102, "12:00")))
        let after = try slice(F.at(20270103, "12:00"))
        XCTAssertTrue(after.covers(.subway, at: F.at(20270103, "12:00")))
        XCTAssertFalse(after.covers(.bus, at: F.at(20270103, "12:00")), "The bus part has expired")
        XCTAssertThrowsError(try slice(F.at(20270516, "12:00")), "Both parts expired")
        XCTAssertNil(try slice(F.at(20261218, "12:00")).find(.init(from: Spot(lat: 34, lon: -118), to: unionSquare, date: F.at(20261218, "12:00"))))
    }

    func testSearchIsQuick() throws {
        let noon = F.at(20261218, "12:00"), map = try slice(noon)
        let time = ContinuousClock().measure {
            _ = TransitOptions.find(map, from: bedford, to: Spot(lat: 40.6095, lon: -73.9206), at: noon, skateMPH: 12)
        }
        XCTAssertLessThan(time, .seconds(8))
    }
}

/// Section 5.2, loosely, in Debug on the real slices: 5 times the `-O` budgets, to catch a regression. The budgets
/// themselves are checked by `Tools/TransitBench/run.sh` on the bundled parts.
final class RouterPerformanceTests: XCTestCase {
    typealias F = TransitFixtures

    private let places = [Spot(lat: 40.7177, lon: -73.9571), Spot(lat: 40.7359, lon: -73.9911), Spot(lat: 40.6095, lon: -73.9206),
                          Spot(lat: 40.6680, lon: -73.9320), Spot(lat: 40.6466, lon: -73.9019), Spot(lat: 40.7020, lon: -73.8010),
                          Spot(lat: 40.6926, lon: -73.9903), Spot(lat: 40.7813, lon: -73.9740)]

    private func cases(_ date: Date) -> [TransitQuery] {
        places.indices.flatMap { a in
            places.indices.filter { $0 != a }.map { TransitQuery(from: places[a], to: places[$0], date: date, skating: true, hops: true, mph: 12) }
        }
    }

    private func p95(_ samples: [Duration]) -> Duration { samples.sorted()[Int(Double(samples.count) * 0.95) - 1] }

    func testQueriesStayWithinFiveTimesTheBudget() throws {
        let date = F.at(20261218, "08:15")
        let map = try F.laneA(["nyc-20261217-subway", "nyc-20261217-bus"], at: date)
        let queries = cases(date)
        let clock = ContinuousClock()
        var samples: [Duration] = []
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTClockMetric(), XCTCPUMetric(), XCTMemoryMetric()], options: options) {
            for query in queries { samples.append(clock.measure { _ = map.itineraries(query) }) }
        }
        XCTAssertLessThan(p95(samples), .milliseconds(100), "One query: 5 × 20 ms")
        var finds: [Duration] = []
        for query in queries.prefix(20) {
            let searches = [(true, true), (true, false), (false, false)].flatMap { skating, hops in
                (1...3).map { rides -> TransitQuery in
                    var search = TransitQuery(from: query.from, to: query.to, date: date, skating: skating, hops: hops, mph: skating ? 12 : 3)
                    search.maxRides = rides
                    return search
                }
            }
            finds.append(clock.measure { DispatchQueue.concurrentPerform(iterations: searches.count) { _ = map.find(searches[$0]) } })
        }
        XCTAssertLessThan(p95(finds), .milliseconds(600), "Nine searches at once: 5 × 120 ms")
    }
}
