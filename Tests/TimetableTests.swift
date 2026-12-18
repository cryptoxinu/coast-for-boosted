import XCTest
@testable import Coast

/// The CTT1 reader.
final class TimetableTests: XCTestCase {
    typealias W = TimetableWriter

    /// The decoded view lane A's `*.expected.json` describes: stops, patterns with trip times as "25:34:00", active
    /// dates and transfers. Built from a part, so the reader can be compared with what the writer meant.
    static func view(_ part: Timetable) -> [String: AnyHashable] {
        func time(_ seconds: Int) -> String { String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        let stops: [AnyHashable] = (0..<part.stopCount).map { index -> AnyHashable in
            let stop = part.stop(index)
            return [stop.id, stop.name, String(format: "%.6f,%.6f", stop.spot.lat, stop.spot.lon), stop.bus ? "bus" : "rail"] as [String]
        }
        let patterns: [AnyHashable] = (0..<part.patternCount).map { index -> AnyHashable in
            let pattern = part.pattern(index)
            let stops = (0..<pattern.stopCount).map { part.stop(part.patternStop(pattern, $0)).id }
            let flags = (0..<pattern.stopCount).map { Int(part.patternFlags(pattern, $0)) }
            let trips = (pattern.firstTrip..<(pattern.firstTrip + pattern.tripCount)).map { trip -> [String] in
                let record = part.trip(trip)
                let dates = (0..<part.dayCount).filter { part.runs(service: record.service, dayIndex: $0) }
                    .map { String(part.firstDay.adding($0).value) }
                return [part.string(record.headsign), String(part.key(trip)), dates.joined(separator: " ")]
                    + (0..<pattern.stopCount).map { "\(time(part.arrival(record, $0)))/\(time(part.departure(record, $0)))" }
            }
            return ["route": part.routeName(pattern.route), "stops": stops, "flags": flags, "trips": trips,
                    "headsign": part.string(pattern.headsign)] as [String: AnyHashable]
        }
        let transfers: [AnyHashable] = (0..<part.transferCount).map { index -> AnyHashable in
            let transfer = part.transfer(index)
            return [part.stop(transfer.from).id, part.stop(transfer.to).id, String(transfer.seconds), String(transfer.kind)]
        }
        return ["stops": stops, "patterns": patterns, "transfers": transfers, "validFrom": Int(part.validFrom.value),
                "validThrough": Int(part.validThrough.value), "part": part.part.rawValue]
    }

    /// The same view, from the writer's own description.
    static func view(_ writer: W) -> [String: AnyHashable] {
        func time(_ seconds: Int) -> String { String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) }
        let first = ServiceDay(value: writer.firstDay)
        let stops: [AnyHashable] = writer.stops.map { stop -> AnyHashable in
            [stop.id, stop.name, String(format: "%.6f,%.6f", stop.lat, stop.lon), stop.flags & 2 != 0 ? "bus" : "rail"] as [String]
        }
        let patterns: [AnyHashable] = writer.patterns.map { pattern -> AnyHashable in
            let trips = pattern.trips.map { trip -> [String] in
                let dates = writer.services[trip.service].filter { $0 < writer.dayCount }.sorted().map { String(first.adding($0).value) }
                return [trip.headsign, String(trip.key), dates.joined(separator: " ")]
                    + trip.times.map { "\(time(Int(trip.start) + $0.arrives))/\(time(Int(trip.start) + $0.departs))" }
            }
            return ["route": writer.routes[pattern.route].name, "stops": pattern.stops.map { writer.stops[$0].id },
                    "flags": (pattern.flags ?? pattern.stops.map { _ in 0 }).map(Int.init), "trips": trips,
                    "headsign": pattern.headsign] as [String: AnyHashable]
        }
        let transfers: [AnyHashable] = writer.transfers.enumerated()
            .sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }
            .map { _, transfer -> AnyHashable in
                [writer.stops[transfer.from].id, writer.stops[transfer.to].id, String(transfer.seconds), String(transfer.kind)]
            }
        return ["stops": stops, "patterns": patterns, "transfers": transfers, "validFrom": Int(writer.validFrom),
                "validThrough": Int(writer.validThrough), "part": writer.part == 1 ? "subway" : "bus"]
    }

    static var fixtures: [(String, W)] {
        [("b46", TransitFixtures.b46()), ("three", TransitFixtures.three()), ("transfer", TransitFixtures.transfer()),
         ("restricted", TransitFixtures.restricted(flags: [0, 3, 0])), ("random", TransitFixtures.random(seed: 7))]
    }

    func testEveryFixtureMatchesItsExpectedJSON() throws {
        for (name, writer) in Self.fixtures {
            let compressed = W.deflate(writer.data())
            let part = try Timetable(data: Timetable.inflate(compressed), generation: name)
            XCTAssertEqual(Self.view(part), Self.view(writer), name)
            XCTAssertEqual(part.compiled, try Date("2026-12-17T22:40:11Z", strategy: .iso8601), name)
        }
    }

    /// Lane A's compiled parts read back exactly as `ctt.py` reads them.
    func testLaneAFixturesMatchTheirExpectedJSON() throws {
        let names = LaneAFixtures.names.filter { !$0.hasPrefix("corrupt-") }
        XCTAssertEqual(names.count, 12, "Every lane A fixture is in the test bundle: \(names)")
        for name in names {
            let expected = try LaneAFixtures.expected(name)
            let view = LaneAFixtures.trimmed(try LaneAFixtures.view(LaneAFixtures.timetable(name)), like: expected)
            XCTAssertEqual(Set(view.keys), Set(expected.keys), name)
            for key in expected.keys.sorted() {
                let same = (view[key] as AnyObject).isEqual(expected[key])
                XCTAssertTrue(same, "\(name).\(key) differs from ctt.py")
            }
        }
    }

    func testLaneACorruptFixturesAreRejectedWithTheirReason() throws {
        let reasons = ["corrupt-magic": "not a CTT1 part", "corrupt-version": "format version 2", "corrupt-truncated": "outside the file",
                       "corrupt-stop-index": "pattern stop index out of range", "corrupt-unsorted-trips": "trips not sorted"]
        XCTAssertEqual(Set(LaneAFixtures.names.filter { $0.hasPrefix("corrupt-") }), Set(reasons.keys))
        for (name, reason) in reasons {
            let because = try XCTUnwrap(LaneAFixtures.expected(name)["rejected"] as? String)
            XCTAssertThrowsError(try LaneAFixtures.timetable(name), "\(name): \(because)") { error in
                let text = (error as? TimetableError)?.reason ?? "\(error)"
                XCTAssertTrue(text.contains(reason), "\(name): \(text) should say \(reason) (ctt.py: \(because))")
            }
        }
    }

    func testTimesPastMidnightAndShapesSurvive() throws {
        let part = try LaneAFixtures.timetable("l-supplement")
        let north = part.pattern(0)
        XCTAssertEqual(part.string(north.headsign), "8 Av")
        let trips = (north.firstTrip..<(north.firstTrip + north.tripCount)).map(part.trip)
        let late = try XCTUnwrap(trips.first { part.departure($0, 2) == W.seconds("24:24") }, "Saturday's 24:24 stays past midnight")
        XCTAssertTrue(part.runs(service: late.service, on: ServiceDay(value: 20261219)))
        XCTAssertFalse(part.runs(service: late.service, on: ServiceDay(value: 20261220)))
        XCTAssertEqual(part.shape(north, from: 2, to: 5)?.count, 7, "Bedford to Union Sq along the shape")
        XCTAssertTrue(trips.contains { $0.approximateShape }, "The dated L0S5 runs have no shape of their own")
        let stops = (0..<part.stopCount).map { part.stop($0).id }
        let bedford = try XCTUnwrap(stops.firstIndex(of: "L08")), third = try XCTUnwrap(stops.firstIndex(of: "L05"))
        XCTAssertEqual(Set(part.entrances(of: bedford).map(\.kind)), [.stairs, .elevator])
        XCTAssertEqual(part.entrances(of: third), [])
        XCTAssertEqual(Timetable.fnv1a(""), 0xcbf2_9ce4_8422_2325)
        XCTAssertEqual(Timetable.fnv1a("a"), 0xaf63_dc4c_8601_ec8c, "FNV-1a 64 test vector")
    }

    func testCorruptPartsAreRejectedWithAReason() throws {
        let good = TransitFixtures.transfer()
        let bytes = good.data()
        func refused(_ data: Data, _ reason: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try Timetable(data: data, generation: "bad"), file: file, line: line) { error in
                let text = (error as? TimetableError)?.reason ?? "\(error)"
                XCTAssertTrue(text.contains(reason), "\(text) should say \(reason)", file: file, line: line)
            }
        }
        XCTAssertNoThrow(try Timetable(data: bytes, generation: "good"))
        refused(bytes.prefix(40), "truncated header")
        refused(bytes.prefix(bytes.count - 40), "outside the file")
        var magic = bytes
        magic[0] = UInt8(ascii: "X")
        refused(magic, "not a CTT1 part")
        var version = good
        version.version = 2
        refused(version.data(), "version 2")
        var days = good
        days.dayCount = 1001
        refused(days.data(), "day count")
        var dates = good
        dates.validFrom = 20270101
        refused(dates.data(), "validity dates")
        var stop = good
        stop.patterns[0].stops[1] = 9
        refused(stop.data(), "pattern stop index out of range")
        var unsorted = good
        unsorted.patterns[1].trips.reverse()
        refused(unsorted.data(), "trips not sorted")
        var backwards = good
        backwards.patterns[0].trips[0].times[1] = (arrives: 10, departs: 5)
        refused(backwards.data(), "trip times decrease")
        var service = good
        service.patterns[0].trips[0].service = 5
        refused(service.data(), "service index out of range")
        var route = good
        route.patterns[0].route = 4
        refused(route.data(), "route index out of range")
        var transfer = good
        transfer.transfers.append(.init(from: 0, to: 8, seconds: 60))
        refused(transfer.data(), "transfer stop index out of range")
        refused(good.data { sections in sections.removeAll { $0.id == "TKEY" } }, "missing section TKEY")
        // A trip outside every pattern would reach live matching unchecked (review finding 1).
        refused(good.data { sections in
            for id in ["TRIP", "TKEY"] {
                let index = sections.firstIndex { $0.id == id }!
                let size = id == "TRIP" ? 16 : 8
                sections[index].bytes += Array(sections[index].bytes.suffix(size))
                sections[index].count += 1
            }
        }, "trips don't add up")
        var late = good
        late.patterns[0].trips[0].start = Int32.max - 10
        refused(late.data(), "trip start out of range")
        refused(good.data { sections in
            let index = sections.firstIndex { $0.id == "TRIP" }!
            sections[index].count += 1
        }, "length")
        refused(good.data { sections in
            let index = sections.firstIndex { $0.id == "PATT" }!
            var record = sections[index].bytes
            record[16] = 9 // tripCount of pattern 0
            sections[index].bytes = record
        }, "pattern trips out of range")
        refused(good.data { sections in
            let index = sections.firstIndex { $0.id == "PRFV" }!
            sections[index].bytes.removeLast(4)
            sections[index].count -= 2
        }, "profile out of range")
        refused(good.data { sections in
            let index = sections.firstIndex { $0.id == "PSTP" }!
            sections[index].bytes += [0, 0, 0, 0]
            sections[index].count += 1
            let flags = sections.firstIndex { $0.id == "PFLG" }!
            sections[flags].bytes += [0]
            sections[flags].count += 1
        }, "don't add up")
        XCTAssertThrowsError(try Timetable.inflate(Data([1, 2, 3, 4, 5])))
        XCTAssertThrowsError(try Timetable.inflate(W.deflate(bytes), limit: 100), "Over the size cap")
        XCTAssertThrowsError(try Timetable.inflate(W.deflate(bytes), expected: bytes.count - 1))
        XCTAssertEqual(try Timetable.inflate(W.deflate(bytes), expected: bytes.count), bytes)
    }

    func testHostileShapesDecodeWithoutTrapping() {
        // Each "_~~~~~~~~?" pair-member is a near-maximal delta; summed, they would overflow Int (review finding 2).
        let hostile = Array(String(repeating: "_~~~~~~~~?_~~~~~~~~?", count: 40).utf8)
        let points = hostile.withUnsafeBytes { Timetable.polyline($0) }
        XCTAssertTrue(points.allSatisfy { abs($0.lat) <= 90 && abs($0.lon) <= 180 }, "Points past the globe end the shape")
        let normal = Array(TimetableWriter.polyline([Spot(lat: 40.7, lon: -73.9), Spot(lat: 40.71, lon: -73.95)]).utf8)
        XCTAssertEqual(normal.withUnsafeBytes { Timetable.polyline($0) }, [Spot(lat: 40.7, lon: -73.9), Spot(lat: 40.71, lon: -73.95)])
    }

    func testRandomBytesNeverCrash() {
        var rng = SeededGenerator(seed: 11)
        let bytes = TransitFixtures.transfer().data()
        for _ in 0..<300 {
            var copy = bytes
            for _ in 0..<Int.random(in: 1...8, using: &rng) {
                copy[Int.random(in: 0..<copy.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
            }
            if let part = try? Timetable(data: copy, generation: "fuzz") {
                // Whatever got through is readable end to end.
                _ = Self.view(part)
            }
        }
    }

    func testServiceDayOriginIsNoonMinusTwelveHours() throws {
        func iso(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }
        XCTAssertEqual(ServiceDay(value: 20261220).origin, try iso("2026-12-20T05:00:00Z"), "Midnight EST")
        // Spring forward: noon EDT less 12 h is 23:00 EST the evening before.
        XCTAssertEqual(ServiceDay(value: 20270314).origin, try iso("2027-03-14T04:00:00Z"))
        // Fall back: noon EST less 12 h is the first 01:00 EDT.
        XCTAssertEqual(ServiceDay(value: 20271107).origin, try iso("2027-11-07T05:00:00Z"))
        // 25:10 on Saturday's service is 01:10 on Sunday.
        let late = ServiceDay(value: 20261219).origin.addingTimeInterval(TimeInterval(W.seconds("25:10")))
        XCTAssertEqual(late, try iso("2026-12-20T06:10:00Z"))
        XCTAssertEqual(ServiceDay(containing: late), ServiceDay(value: 20261220))
        XCTAssertEqual(ServiceDay(value: 20261231).adding(1), ServiceDay(value: 20270101))
        XCTAssertEqual(ServiceDay(value: 20270314).adding(-1), ServiceDay(value: 20270313))
        XCTAssertEqual(ServiceDay(value: 20261217).days(to: ServiceDay(value: 20270102)), 16)
        XCTAssertEqual(try JSONDecoder().decode(ServiceDay.self, from: JSONEncoder().encode(ServiceDay(value: 20261220))).value, 20261220)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(ServiceDay(value: 20261220)), as: UTF8.self), "20261220")
    }
}
