import Foundation

struct RerouteRanking {
    /// What the plan's street map says about a path. Nil fields where it has no data.
    struct Streets {
        var quality: RouteQuality?
        var climb: Double?
        /// Plan's 1 plus the traffic and rough-surface weight.
        var factor = 1.0
    }

    /// A walk, when Apple only has a walking path.
    static let walkingSpeed = 1.3

    var pace = SkatePace()
    var mode = 2
    /// Nil where the plan has no street data for the path.
    var streets: ([Spot]) -> Streets? = { _ in nil }

    /// Seconds to ride `route` leaving at `start`, weighted as Plan weights streets.
    func seconds(_ route: FrozenRoute, start: Date) -> Double {
        guard !route.walking else { return route.meters / Self.walkingSpeed }
        let found = streets(route.path)
        let timing = found.map { LegTiming(climb: $0.climb) }
        let leg = pace.seconds(miles: route.meters / 1609.344, quality: found?.quality, timing: timing, mode: mode)
        return leg.total * (found?.factor ?? 1)
    }
}

extension RerouteRanking {
    /// Apple's way counts as on the old route within this.
    static let onRoute = 25.0
    /// Rejoining that close to the end is just arriving.
    static let endMeters = 50.0

    /// Back to the old route rather than Apple's new one, from `along` meters on it. Only when Apple's way from here
    /// steps straight onto the old route, within `RerouteGate.rejoinMeters` and about as far as the straight line so
    /// no barrier lies between, and rejoining is no more than `RerouteGate.rejoinSlack` slower.
    func prefersRejoin(_ new: FrozenRoute, old: FrozenRoute, along: Double, start: Date) -> Bool {
        let oldLine = RouteIndex(old.path), newLine = RouteIndex(new.path)
        guard let here = new.path.first, oldLine.length > Self.endMeters else { return false }
        var lead = 0.0
        while lead <= min(RerouteGate.rejoinMeters, newLine.length) {
            let point = newLine.spot(at: lead)
            if let merge = oldLine.matches(point, from: max(0, along - Self.endMeters), to: oldLine.length - Self.endMeters).first,
               merge.offset <= Self.onRoute {
                guard lead <= here.meters(to: point) * 1.5 + 10 else { return false }
                let perMeter = seconds(old, start: start) / oldLine.length
                return (lead + oldLine.length - merge.along) * perMeter <= seconds(new, start: start) + RerouteGate.rejoinSlack
            }
            lead += 5
        }
        return false
    }

    /// What the plan has loaded now: the rider's pace and mode, the street and terrain map.
    @MainActor init(plan: PlanModel) {
        pace = plan.rider.pace
        mode = plan.rider.mode ?? 2
        let data = plan.data
        streets = { path in
            guard let data, let start = path.first, data.terrain?.contains(start) == true,
                  let stretches = data.streets?.stretches(of: path), let mix = StreetMap.profile(stretches) else { return nil }
            let hills = data.terrain?.climb(along: path)
            return Streets(quality: mix.quality,
                           climb: (hills?.covered ?? 0) >= TripPlanner.knownHills ? hills?.up : nil,
                           factor: TripPlanner.streetFactor(path, walking: false, data: data))
        }
    }
}
