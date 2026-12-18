import Darwin
import Dispatch
import Foundation

// Load time, query and find times, and memory, on the
// bundled timetable parts. Arguments: the repository root and a scratch directory.

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    print("usage: bench <repository root> <scratch directory>")
    exit(2)
}
let root = URL(fileURLWithPath: arguments[1]), scratch = URL(fileURLWithPath: arguments[2])

func footprint() -> (now: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
}

func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

func summary(_ name: String, _ samples: [Double], budget: Double) -> Bool {
    let sorted = samples.sorted()
    func at(_ share: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count) * share).rounded(.up)) - 1)] }
    let p95 = at(0.95)
    print(String(format: "%@: p50 %.1f ms, p95 %.1f ms, max %.1f ms over %d (budget p95 ≤ %.0f ms) %@",
                 name, at(0.5), p95, sorted.last ?? 0, sorted.count, budget, p95 <= budget ? "OK" : "OVER"))
    return p95 <= budget
}

let clock = ContinuousClock()
var passed = true
let before = footprint()

// Cold load, first launch: inflate, validate and index the bundled parts.
var parts: [Timetable] = []
let inflated = try clock.measure {
    parts = try ["subway", "bus"].map { name in
        let compressed = try Data(contentsOf: root.appending(path: "Coast/PlanData/Timetable/\(name).ctt.z"))
        return try Timetable(data: Timetable.inflate(compressed), generation: name)
    }
}
// Every later launch maps the saved raw file instead.
for part in parts {
    try part.bytes.slice(0, part.bytes.count).write(to: scratch.appending(path: "\(part.part.rawValue).ctt"))
}
parts = []
var mapped: [Timetable] = []
let mapping = try clock.measure {
    mapped = try ["subway", "bus"].map { try Timetable(mapping: scratch.appending(path: "\($0).ctt"), generation: $0) }
}
let thursday = ServiceDay(value: 20261217)
var built: TransitMap?
let indexing = clock.measure { built = TransitMap(parts: mapped, at: thursday.origin + 12 * 3600) }
guard let map = built else {
    print("No part covers 17 December 2026")
    exit(1)
}
let loaded = footprint()
let firstLaunch = milliseconds(inflated) + milliseconds(indexing), laterLaunch = milliseconds(mapping) + milliseconds(indexing)
print(String(format: "Parts: %@", map.infos.map { "\($0.part.rawValue) \($0.validFrom.value)–\($0.validThrough.value)" }.joined(separator: ", ")))
print(String(format: "Network: %d stops, %d patterns", map.network.stops.count, map.network.patterns.count))
print(String(format: "Cold load, first launch (inflate + validate + index): %.0f ms (budget ≤ 250 ms) %@", firstLaunch,
             firstLaunch <= 250 ? "OK" : "OVER"))
print(String(format: "Cold load, later launches (map + validate + index): %.0f ms (budget ≤ 250 ms) %@", laterLaunch,
             laterLaunch <= 250 ? "OK" : "OVER"))
passed = passed && firstLaunch <= 250 && laterLaunch <= 250

// 100 fixed cases: peak, midday, overnight, weekend, bus with subway, and outside NYC.
let places: [(String, Spot)] = [
    ("Bedford Av", Spot(lat: 40.7177, lon: -73.9571)), ("Union Sq", Spot(lat: 40.7359, lon: -73.9911)),
    ("Kings Plaza", Spot(lat: 40.6095, lon: -73.9206)), ("Red Hook", Spot(lat: 40.6719, lon: -74.0108)),
    ("Park Slope", Spot(lat: 40.6710, lon: -73.9814)), ("Museum", Spot(lat: 40.7813, lon: -73.9740)),
    ("Jamaica", Spot(lat: 40.7020, lon: -73.8010)), ("Flushing", Spot(lat: 40.7596, lon: -73.8303)),
    ("Fordham", Spot(lat: 40.8610, lon: -73.8900)), ("Coney Island", Spot(lat: 40.5772, lon: -73.9812)),
    ("St George", Spot(lat: 40.6437, lon: -74.0736)), ("Astoria", Spot(lat: 40.7644, lon: -73.9235)),
    ("Canarsie", Spot(lat: 40.6466, lon: -73.9019)), ("Harlem", Spot(lat: 40.8116, lon: -73.9465)),
    ("Bay Ridge", Spot(lat: 40.6340, lon: -74.0270)), ("Long Island City", Spot(lat: 40.7447, lon: -73.9485)),
    ("Utica Av", Spot(lat: 40.6680, lon: -73.9320)), ("Midtown", Spot(lat: 40.7549, lon: -73.9840)),
    ("Hoboken", Spot(lat: 40.7359, lon: -74.0290)), ("Yonkers", Spot(lat: 40.9312, lon: -73.8988)),
]
let times: [(String, Int32, Double)] = [
    ("Thu peak", 20261217, 8.25), ("Thu midday", 20261217, 12.5), ("Fri evening", 20261218, 18), ("Sat night", 20261219, 26.5),
    ("Sat afternoon", 20261219, 14), ("Sun morning", 20261220, 9),
]
/// A fixed sequence, so every run measures the same cases.
struct Picker {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}
var picker = Picker(state: 2026)
var cases: [TransitQuery] = []
while cases.count < 100 {
    let a = picker.next(places.count), b = picker.next(places.count)
    guard a != b else { continue }
    let time = times[cases.count % times.count]
    let date = ServiceDay(value: time.1).origin + time.2 * 3600
    cases.append(TransitQuery(from: places[a].1, to: places[b].1, date: date, skating: true, hops: true, mph: 12, reach: 2.5))
}

// The nine searches TransitOptions.find runs at once: skating with and without hops, and walking, for 1–3 rides.
func variants(_ query: TransitQuery) -> [TransitQuery] {
    [(true, true, 12.0, 2.5), (true, false, 12.0, 2.5), (false, false, 3.0, 0.5)].flatMap { skating, hops, mph, reach in
        (1...3).map { rides in
            var variant = TransitQuery(from: query.from, to: query.to, date: query.date, skating: skating, hops: hops, mph: mph, reach: reach)
            variant.maxRides = rides
            return variant
        }
    }
}

for query in cases.prefix(3) { _ = map.itineraries(query) }
let warmed = footprint()
var found = 0
let querySamples = cases.map { query in
    milliseconds(clock.measure { found += map.itineraries(query).isEmpty ? 0 : 1 })
}
let afterQueries = footprint()
final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add(_ value: Int) { lock.withLock { count += value } }
    var total: Int { lock.withLock { count } }
}
let findResults = Results()
let findSamples = cases.map { query in
    let searches = variants(query)
    return milliseconds(clock.measure {
        DispatchQueue.concurrentPerform(iterations: searches.count) { index in
            findResults.add(map.find(searches[index]) == nil ? 0 : 1)
        }
    })
}
let afterFind = footprint()

print("Queries with a trip: \(found) of \(cases.count); find searches with a trip: \(findResults.total) of \(cases.count * 9)")
passed = summary("One RAPTOR query (skating, hops, 3 rides)", querySamples, budget: 20) && passed
passed = summary("find, 9 searches at once", findSamples, budget: 120) && passed
let added = loaded.now - before.now
print(String(format: "phys_footprint: %.1f MB before load, %.1f MB after load (+%.1f MB; budget ≤ 20 MB) %@", before.now, loaded.now, added,
             added <= 20 ? "OK" : "OVER"))
passed = passed && added <= 20
let scratchGrowth = afterQueries.peak - warmed.peak
print(String(format: "Peak footprint: %.1f MB after warm-up, %.1f MB after 100 queries (+%.1f MB scratch; budget ≤ 2 MB) %@", warmed.peak,
             afterQueries.peak, scratchGrowth, scratchGrowth <= 2 ? "OK" : "OVER"))
passed = passed && scratchGrowth <= 2
print(String(format: "Peak footprint after find: %.1f MB (+%.1f MB over the loaded network; budget ≤ 40 MB) %@", afterFind.peak,
             afterFind.peak - loaded.now, afterFind.peak - loaded.now <= 40 ? "OK" : "OVER"))
passed = passed && afterFind.peak - loaded.now <= 40
print(passed ? "PASS" : "FAIL")
exit(passed ? 0 : 1)
