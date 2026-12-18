import Foundation
import os

// Apple Maps' transit time beside Coast's own. MapKit gives apps only a transit ETA, never steps, so Apple's way is a one-tap handoff that Coast can
// compare with but never guide, rank, recommend or learn from.

/// Apple's transit time for one plan.
enum AppleTime: Equatable, Sendable {
    /// Asked, with no answer yet. The row says "Checking Apple Maps…".
    case checking
    /// MapKit gave nothing. The row stays as "Transit in Apple Maps", tappable, without minutes.
    case failed
    /// Door to door, from the plan's leave time.
    case known(minutes: Double)

    var minutes: Double? { if case .known(let minutes) = self { minutes } else { nil } }
}

/// Coast's best transit way and Apple's, side by side.
struct TransitPair: Equatable, Sendable {
    /// Which side arrives first, in whole minutes, or neither.
    enum Lead: Equatable, Sendable { case apple(Int), coast(Int), same }

    /// Minutes either side must be ahead by to be called Faster. Less is "About the same".
    static let margin = 3
    /// Apple's row when Coast found no subway or bus way: outside NYC, an expired timetable, or nothing running.
    static let noCoastTransit = "Coast has no subway or bus trip here. Apple Maps may."

    /// Coast's quickest timed transit option (`coastSide`).
    let coast: String
    /// Nil until Apple's time is known.
    let lead: Lead?

    /// How long after Apple's ask its answer still gives a verdict: past the 2-minute ask interval and
    /// one 30 s re-time, so it doesn't drop between asks. Only while Coast keeps the run compared.
    static let sameLeave: TimeInterval = 150

    /// The Coast way, and the run each of its rides takes, that Apple's answer was compared with. Another run drops
    /// the verdict until Apple answers again.
    struct Against: Equatable, Sendable {
        let option: String
        let runs: [String]

        init(_ option: TripOption) {
            self.option = option.id
            runs = option.rides.map { ride in
                if let run = ride.run { return "\(run.day.value)/\(run.match)" }
                // No timetable run: the line and the minute it boards.
                let boards = ride.departs ?? ride.timetableDeparts
                return ride.route + "@" + (boards.map { String(Int(($0.timeIntervalSince1970 / 60).rounded(.down))) } ?? "?")
            }
        }
    }

    /// The row Apple's way sits beside: Coast's quickest transit way that has a run to catch, not its top-ranked one,
    /// which may be slower for fewer changes. Ties keep rank order. With none timed, the first transit way.
    static func coastSide(_ shown: [TripOption]) -> Int? {
        let transit = shown.indices.filter { shown[$0].kind == .transit }
        return transit.filter { shown[$0].running && !shown[$0].estimated }.min { shown[$0].minutes < shown[$1].minutes } ?? transit.first
    }

    /// Both sides in minutes from Apple's leave time, when they can be set against each other: both real and positive,
    /// Coast's with a run to catch rather than an estimate, Apple's asked within `sameLeave`, and Coast still on the
    /// way and runs Apple was compared with (`against`; nil before the first answer). Compared by arrival, so the
    /// verdict never contradicts the arrivals shown. An older answer still shows, with no verdict.
    static func comparable(coast: TripOption, apple: Double?, asked: Date?, against: Against?, now: Date) -> (coast: Double, apple: Double)? {
        guard let apple, apple > 0, coast.minutes > 0, !coast.estimated, let asked,
              abs(now.timeIntervalSince(asked)) <= sameLeave, against.map({ $0 == Against(coast) }) ?? true else { return nil }
        return (coast.minutes + now.timeIntervalSince(asked) / 60, apple)
    }

    /// Apple's row goes on top when it is faster.
    var appleFirst: Bool { if case .apple = lead { true } else { false } }

    /// Compared as shown, in whole minutes from the same leave time, so equal arrivals never differ.
    static func lead(coast: Double, apple: Double, margin: Int = margin) -> Lead {
        let ahead = Int(coast.rounded()) - Int(apple.rounded())
        if ahead >= margin { return .apple(ahead) }
        if -ahead >= margin { return .coast(-ahead) }
        return .same
    }
}

/// One request for Apple's transit arrival, as `AppleTransitCheck` answers it.
enum AppleTransitAnswer: Equatable, Sendable {
    case arrives(Date)
    /// Asked for the same places less than 2 minutes ago, or while Apple Maps is throttling Coast. Keep what you have.
    case skipped
    case failed
}

/// When each pair of places last asked Apple for a transit time. Shared, so the Plan and a trip's pre-boarding check
/// together ask at most once per 2 minutes for the same places.
actor AppleTransitLimit {
    static let shared = AppleTransitLimit()
    static let interval: TimeInterval = 120
    private var asked: [String: Date] = [:]

    /// Claims the pair's turn, or false when it was taken less than `interval` ago.
    func claim(_ key: String, at now: Date) -> Bool {
        if let last = asked[key], now >= last, now.timeIntervalSince(last) < Self.interval { return false }
        if asked.count > 100 { asked = asked.filter { now.timeIntervalSince($0.value) < Self.interval } }
        asked[key] = now
        return true
    }

    /// Claims the turn for Apple's transit time from `from` to `to`, each rounded to a cell about 150 m across. Plan's
    /// pair and a trip's re-check before boarding both claim here, so together they ask at most once per 2 minutes
    /// for the same places.
    func claim(from: Spot, to: Spot, at now: Date) -> Bool { claim(Self.places(from, to), at: now) }

    static func places(_ from: Spot, _ to: Spot) -> String { TransitComparison.cell(from) + ">" + TransitComparison.cell(to) }
}

/// Apple Maps' door-to-door transit arrival, for comparing with Coast's. The Plan's pair uses it, and so can a guided
/// trip before boarding: `PlanModel.appleCheck` gives the planner's. Each pair of places (about 150 m cells)
/// is asked at most once per 2 minutes, never during the MapKit pause after Apple throttles (`MapsPause`), and never
/// awaited by anything that must show first.
struct AppleTransitCheck: Sendable {
    var routes: any RouteSource
    var maps: MapsPause
    var limit: AppleTransitLimit

    func arrival(from: Spot, to: Spot, leaving: Date, now: Date) async -> AppleTransitAnswer {
        guard maps.allows(at: now) else { return .skipped }
        guard await limit.claim(from: from, to: to, at: now) else { return .skipped }
        do {
            return .arrives(try await routes.transitArrival(from: from, to: to, leaving: leaving))
        } catch {
            if PlanFailure(error) == .busy { maps.throttled(at: now) }
            return .failed
        }
    }

    /// Whole minutes Apple saves over Coast leaving at the same time, or nil when it saves fewer than `by`. For a
    /// trip's "Apple Maps now 6 min faster" prompt, with `by` 5.
    static func faster(coast: Double, apple: Double, by: Int) -> Int? {
        if case .apple(let minutes) = TransitPair.lead(coast: coast, apple: apple, margin: by) { minutes } else { nil }
    }
}

/// One comparison, kept on this iPhone only. Comparisons never feed a score.
struct TransitComparison: Codable, Equatable, Sendable {
    /// Start and end, each rounded to a cell about 150 m across.
    let from: String
    let to: String
    /// New York hour of the week, 0 (Sunday midnight) to 167.
    let hour: Int
    /// Minutes to arrive from Apple's leave time, as the badge compared them: Coast's way from then, Apple's answer.
    let coast: Double
    let apple: Double
    /// Coast's first ride left on a current feed's time.
    let live: Bool
    /// The plan this came from, by a random id, never a time. A plan keeps its latest comparison only.
    let plan: UUID

    var appleWon: Bool { if case .apple = TransitPair.lead(coast: coast, apple: apple) { true } else { false } }

    static let cellMeters = 150.0

    /// About 150 m on a side: latitude in fixed steps, longitude in steps as wide at that latitude.
    static func cell(_ spot: Spot) -> String {
        let row = (spot.lat * 111_320 / cellMeters).rounded(.down)
        let width = cellMeters / (111_320 * max(0.1, cos((row + 0.5) * cellMeters / 111_320 * .pi / 180)))
        return "\(Int(row)),\(Int((spot.lon / width).rounded(.down)))"
    }

    static func hour(_ date: Date) -> Int {
        let parts = TransitMap.calendar.dateComponents([.weekday, .hour], from: date)
        return ((parts.weekday ?? 1) - 1) * 24 + (parts.hour ?? 0)
    }
}

/// The comparisons, in one file on this iPhone, kept out of iCloud and computer backups. Cleared with the rest of the
/// location-derived history (Garage, "Delete all routes").
struct TransitComparisons: Sendable {
    let url: URL
    /// Deletions so far. An answer asked before one never writes after it, and Plan's "usually faster" line,
    /// which reads this, goes with the history it came from.
    let clears: ComparisonClears

    init(url: URL) {
        self.url = url
        clears = ComparisonClears()
    }

    static let shared = TransitComparisons(url: URL.applicationSupportDirectory.appending(path: "Plan/transitComparisons.json"))
    static let kept = 200
    /// Apple wins on one pair of cells before Plan says it is usually faster there.
    static let usually = 3

    func all() -> [TransitComparison] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([TransitComparison].self, from: $0) } ?? []
    }

    /// Which deletion the history is on. Taken when Apple is asked, and handed back to `record`.
    @MainActor var mark: Int { clears.count }

    /// Adds `comparison`, replacing an earlier one from the same plan, and keeps the newest `kept`. False, writing
    /// nothing, when the history was deleted since `mark`.
    @MainActor @discardableResult
    func record(_ comparison: TransitComparison, since mark: Int) -> Bool {
        guard mark == clears.count else { return false }
        var list = all().filter { !($0.plan == comparison.plan && $0.from == comparison.from && $0.to == comparison.to) }
        list.append(comparison)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(list.suffix(Self.kept))).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // An atomic write replaces the file, so the flag is set after each one.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var file = url
            try file.setResourceValues(values)
        } catch {
            // Only the "usually faster" line depends on it; the plan itself is unaffected.
            Logger(subsystem: "Coast", category: "Plan").error("Transit comparison not saved, code \((error as NSError).code).")
        }
        return true
    }

    /// Apple has beaten Coast by 3 minutes or more at least 3 times between these cells.
    func appleUsuallyFaster(from: Spot, to: Spot) -> Bool {
        let a = TransitComparison.cell(from), b = TransitComparison.cell(to)
        return all().filter { $0.from == a && $0.to == b && $0.appleWon }.count >= Self.usually
    }

    /// Deletes every comparison, and stops any answer still on its way from writing one. Throws when the file is
    /// there and can't be removed.
    @MainActor func removeAll() throws {
        clears.count += 1
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }
}

/// How many times the comparisons were deleted, observed so the Plan screen redraws at once.
@MainActor @Observable
final class ComparisonClears {
    fileprivate(set) var count = 0
    nonisolated init() {}
}
