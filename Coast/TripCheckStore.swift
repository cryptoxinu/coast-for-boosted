import Foundation

struct TripCheck: Codable, Equatable, Sendable {
    let expected: Double
    let used: Int
    /// Checks only set the band for the board they came from. Nil in checks saved before boards were kept.
    var board: String?
    var miss: Double { log(Double(used) / expected) }

    /// Typical error in battery points over recent trips.
    static func typicalError(_ checks: [TripCheck]) -> Int? {
        let errors = checks.suffix(10).map { abs($0.expected - Double($0.used)) }.sorted()
        guard errors.count >= 3 else { return nil }
        return max(1, Int(errors[errors.count / 2].rounded(.up)))
    }
}

/// The battery checks from finished planned trips, per board. Plan writes them. Any screen showing a board's range
/// band can read them without a `PlanModel`.
enum TripCheckStore {
    private static let key = "plan.checks"
    static let kept = 60

    /// Every board's checks, oldest first.
    static func all(in defaults: UserDefaults) -> [TripCheck] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([TripCheck].self, from: $0) } ?? []
    }

    /// This board's checks, oldest first. The demo and checks saved before boards were kept have none.
    static func checks(for board: String?, in defaults: UserDefaults) -> [TripCheck] {
        checks(for: board, among: all(in: defaults))
    }

    static func checks(for board: String?, among checks: [TripCheck]) -> [TripCheck] {
        guard let board else { return [] }
        return checks.filter { $0.board == board }
    }

    /// Forget board: that board's checks go. Gives back every other board's, unchanged.
    @discardableResult
    static func forget(_ board: String, in defaults: UserDefaults) -> [TripCheck] {
        let checks = all(in: defaults)
        let kept = checks.filter { $0.board != board }
        guard kept.count != checks.count, let data = try? JSONEncoder().encode(kept) else { return checks }
        defaults.set(data, forKey: key)
        return kept
    }

    /// Saves `check` for `board` and gives back every board's checks. Each board keeps its own newest, so a busy
    /// board can't push out another's. Checks from before boards were kept never count, so they go.
    static func add(_ check: TripCheck, board: String, in defaults: UserDefaults) -> [TripCheck] {
        var own = 0
        let newestFirst = (all(in: defaults) + [check]).reversed().filter { item in
            guard item.board == board else { return item.board != nil }
            own += 1
            return own <= kept
        }
        let checks = Array(newestFirst.reversed())
        if let data = try? JSONEncoder().encode(checks) { defaults.set(data, forKey: key) }
        return checks
    }
}
