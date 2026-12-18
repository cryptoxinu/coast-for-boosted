import Foundation
import XCTest
@testable import Coast

/// Lane A's compiled parts in `Tests/Fixtures/Timetable`, copied flat into the test bundle by xcodegen.
enum LaneAFixtures {
    static let bundle = Bundle(for: TimetableTests.self)

    static func url(_ name: String, _ suffix: String = "ctt.z") throws -> URL {
        let base = "\(name).\(suffix)"
        let dot = base.lastIndex(of: ".")!
        let resource = String(base[..<dot]), ext = String(base[base.index(after: dot)...])
        return try XCTUnwrap(bundle.url(forResource: resource, withExtension: ext, subdirectory: "Timetable")
                                 ?? bundle.url(forResource: resource, withExtension: ext),
                             "\(base) isn't in the test bundle; run xcodegen")
    }

    /// Every fixture name, `corrupt-*` included.
    static var names: [String] {
        (bundle.urls(forResourcesWithExtension: "z", subdirectory: nil) ?? [])
            .map(\.lastPathComponent).filter { $0.hasSuffix(".ctt.z") }
            .map { String($0.dropLast(".ctt.z".count)) }.sorted()
    }

    static func timetable(_ name: String) throws -> Timetable {
        try Timetable.load(url: url(name), generation: name)
    }

    static func expected(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: url(name, "expected.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func time(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    /// `ctt.read`'s view of a part, built through the Swift reader.
    static func view(_ part: Timetable) throws -> [String: Any] {
        func stopID(_ index: Int) -> String { part.stop(index).id }
        func micro(_ value: Double) -> Int { Int((value * 1e6).rounded()) }
        let stops: [[String: Any]] = (0..<part.stopCount).map { index in
            let stop = part.stop(index)
            let transfers: [[String: Any]] = part.transfers(from: index).map { row in
                let transfer = part.transfer(row)
                return ["to": stopID(transfer.to), "seconds": transfer.seconds, "kind": transfer.kind]
            }
            return ["id": stop.id, "name": stop.name, "lat": micro(stop.spot.lat), "lon": micro(stop.spot.lon),
                    "flags": (stop.accessible ? 1 : 0) | (stop.bus ? 2 : 0), "transfers": transfers]
        }
        let entrances: [[String: Any]] = (0..<part.stopCount).flatMap { index in
            part.entrances(of: index).map { entrance -> [String: Any] in
                ["stop": stopID(index), "lat": micro(entrance.spot.lat), "lon": micro(entrance.spot.lon),
                 "kind": entrance.kind.rawValue, "entry": entrance.entry, "exit": entrance.exit]
            }
        }
        let routes: [[String: Any]] = (0..<part.routeCount).map { index in
            ["name": part.routeName(index), "color": part.routeColor(index).map { String(format: "%06X", $0) } ?? NSNull(),
             "mode": part.routeMode(index)]
        }
        let services: [[Int]] = (0..<part.serviceCount).map { service in
            (0..<part.dayCount).filter { part.runs(service: service, dayIndex: $0) }.map { Int(part.firstDay.adding($0).value) }
        }
        let patterns: [[String: Any]] = (0..<part.patternCount).map { index in
            let pattern = part.pattern(index)
            let trips: [[String: Any]] = (pattern.firstTrip..<(pattern.firstTrip + pattern.tripCount)).map { trip in
                let record = part.trip(trip)
                return ["trip": trip, "start": time(Int(record.start)), "headsign": part.string(record.headsign),
                        "service": record.service, "flags": Int(record.flags), "key": String(format: "%016llx", part.key(trip)),
                        "times": (0..<pattern.stopCount).map { [time(part.arrival(record, $0)), time(part.departure(record, $0))] }]
            }
            var row: [String: Any] = [
                "route": part.routeName(pattern.route), "direction": pattern.direction, "headsign": part.string(pattern.headsign),
                "stops": (0..<pattern.stopCount).map { stopID(part.patternStop(pattern, $0)) },
                "flags": (0..<pattern.stopCount).map { Int(part.patternFlags(pattern, $0)) },
                "shape": pattern.shape ?? NSNull(), "trips": trips]
            if pattern.shape != nil { row["shapePoints"] = (0..<pattern.stopCount).compactMap { part.shapePoint(pattern, $0) } }
            return row
        }
        var shapes: [[String: Any]] = []
        while let points = part.shapePoints(shapes.count) {
            func e5(_ spot: Spot) -> [Int] { [Int((spot.lat * 1e5).rounded()), Int((spot.lon * 1e5).rounded())] }
            shapes.append(["points": points.count, "first": points.first.map(e5) ?? NSNull(), "last": points.last.map(e5) ?? NSNull()])
        }
        let meta = try part.sectionData("META").flatMap { try JSONSerialization.jsonObject(with: $0) } ?? NSNull()
        return ["format": 1, "part": part.part.rawValue, "firstDay": Int(part.firstDay.value), "dayCount": part.dayCount,
                "validFrom": Int(part.validFrom.value), "validThrough": Int(part.validThrough.value),
                "plannedThrough": Int(part.plannedThrough?.value ?? 0), "sections": part.sectionOrder, "stops": stops,
                "entrances": entrances, "routes": routes, "services": services, "patterns": patterns, "shapes": shapes, "meta": meta]
    }

    /// Drops `times` from the trips where the expected file leaves them out (the real slices list only the first and
    /// last trip of each pattern).
    static func trimmed(_ view: [String: Any], like expected: [String: Any]) -> [String: Any] {
        guard var patterns = view["patterns"] as? [[String: Any]], let wanted = expected["patterns"] as? [[String: Any]],
              patterns.count == wanted.count else { return view }
        for index in patterns.indices {
            guard var trips = patterns[index]["trips"] as? [[String: Any]], let wantedTrips = wanted[index]["trips"] as? [[String: Any]],
                  trips.count == wantedTrips.count else { continue }
            for trip in trips.indices where wantedTrips[trip]["times"] == nil { trips[trip]["times"] = nil }
            patterns[index]["trips"] = trips
        }
        var result = view
        result["patterns"] = patterns
        return result
    }
}
