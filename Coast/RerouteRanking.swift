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
        return leg(route, start: start).total * (streets(route.path)?.factor ?? 1)
    }

    /// Skating `route` leaving at `start` on Plan's clock, unweighted: what `TripOption.timed` gives a skate leg.
    func leg(_ route: FrozenRoute, start: Date, mode: Int? = nil) -> LegSeconds {
        let found = streets(route.path)
        let timing = found.map { LegTiming(climb: $0.climb) }
        return pace.seconds(miles: route.meters / 1609.344, quality: found?.quality, timing: timing, mode: mode ?? self.mode)
    }

    /// A skate leg's new way from here, timed as Plan predicts a leg, for the trip's comparison.
    /// `left` is how much of the replaced route was still ahead; `mode` is the leg's planned mode, which its check
    /// holds the ride to.
    func way(_ route: FrozenRoute, left: Double, mode: Int?, start: Date) -> LegReroute {
        let leg = leg(route, start: start, mode: mode)
        return LegReroute(left: left, meters: route.meters, base: leg.base / max(pace.scale, 0.01) + leg.hill, exposure: 0,
                          predicted: leg.total)
    }
}

extension RerouteRanking {
    /// Apple's way is on the old route within this: the same street, drawn from the same map. A parallel street is
    /// farther, so passing near the route isn't joining it.
    static let onRoute = 8.0
    /// Apple's way must stay on the old route this far, so it turns onto it rather than crossing or passing it.
    static let sharedMeters = 30.0
    /// Rejoining that close to the end is just arriving.
    static let endMeters = 50.0
    static let step = 5.0

    /// Back to the old route rather than Apple's new one, from `along` meters on it. Only when Apple's own way from
    /// here joins the old route, within `RerouteGate.rejoinMeters` and about as far as the straight line so the
    /// pointer crosses no barrier, then runs on along it; and rejoining is no more than `RerouteGate.rejoinSlack`
    /// slower. Without that routed connection, Apple's way is kept.
    func prefersRejoin(_ new: FrozenRoute, old: FrozenRoute, along: Double, start: Date) -> Bool {
        rejoin(new, old: old, along: along, start: start) != nil
    }

    /// Where the rider rejoins when `prefersRejoin` holds: `lead` meters along Apple's way, at `merge` meters along the
    /// old route. "Back to route" aims there. Nil when Apple's way is better.
    func rejoin(_ new: FrozenRoute, old: FrozenRoute, along: Double, start: Date) -> (lead: Double, merge: Double)? {
        let oldLine = RouteIndex(old.path), newLine = RouteIndex(new.path)
        guard let here = new.path.first, oldLine.length > Self.endMeters else { return nil }
        var lead = 0.0
        while lead <= min(RerouteGate.rejoinMeters, newLine.length) {
            let point = newLine.spot(at: lead)
            if let merge = Self.joins(newLine, at: lead, oldLine, from: max(0, along - Self.endMeters)) {
                guard lead <= here.meters(to: point) * 1.5 + 10 else { return nil }
                let perMeter = seconds(old, start: start) / oldLine.length
                let quick = (lead + oldLine.length - merge) * perMeter <= seconds(new, start: start) + RerouteGate.rejoinSlack
                return quick ? (lead, merge) : nil
            }
            lead += Self.step
        }
        return nil
    }

    /// Where on the old route Apple's way joins it at `lead` meters: on it there, short of its last 50 m, and on it
    /// for the next `sharedMeters` of Apple's way, moving forward along it. Nil where Apple's way only comes near.
    private static func joins(_ new: RouteIndex, at lead: Double, _ old: RouteIndex, from low: Double) -> Double? {
        guard let merge = old.matches(new.spot(at: lead), from: low, to: old.length - endMeters).first, merge.offset <= onRoute else {
            return nil
        }
        var last = merge.along, ahead = lead + step
        while ahead <= min(new.length, lead + sharedMeters) {
            guard let next = old.matches(new.spot(at: ahead), from: last).first, next.offset <= onRoute else { return nil }
            last = next.along
            ahead += step
        }
        return merge.along
    }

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
