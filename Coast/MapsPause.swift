import Foundation
import os

/// Plan, reroutes and transit comparisons share one pause after Apple Maps throttles a request.
/// Coast waits one minute, doubling on repeated throttles up to ten minutes. A successful answer
/// resets the delay.
final class MapsPause: Sendable {
    static let shared = MapsPause()
    static let first = 60.0
    static let longest = 600.0

    private struct State {
        var until = Date.distantPast
        /// Throttles in a row, without an answer or a quiet spell between.
        var streak = 0
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func allows(at now: Date) -> Bool { state.withLock { now >= $0.until } }

    /// Apple throttled a request made at `now`. Returns when asking may start again. Requests already out when the
    /// pause began count once, not once each.
    @discardableResult
    func throttled(at now: Date) -> Date {
        state.withLock { pause in
            guard now >= pause.until else { return pause.until }
            // Quiet for as long as the longest pause since the last one: Apple's window has long reset.
            if now >= pause.until + Self.longest { pause.streak = 0 }
            pause.streak += 1
            pause.until = now + min(Self.longest, Self.first * pow(2, Double(pause.streak - 1)))
            return pause.until
        }
    }

    /// Apple answered a request made at `asked`, so the next throttle is a first one again. An answer to a request
    /// already out when the pause began says nothing about Apple's limit now.
    func answered(asked: Date) {
        state.withLock { pause in
            if asked >= pause.until { pause.streak = 0 }
        }
    }
}

/// A reroute's Apple Maps request, told to the app's pause when Apple answers or throttles, even if the trip has
/// stopped waiting for it (the rider is back on route or the leg moved on).
struct PausedRoutes: FollowRouteSource {
    let source: any FollowRouteSource
    let maps: MapsPause
    let asked: Date

    func routes(from: Spot, to: Spot, walking: Bool) async throws -> [FrozenRoute] {
        do {
            let routes = try await source.routes(from: from, to: to, walking: walking)
            maps.answered(asked: asked)
            return routes
        } catch {
            if PlanFailure(error) == .busy { maps.throttled(at: asked) }
            throw error
        }
    }
}
