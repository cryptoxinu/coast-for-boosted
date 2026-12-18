// Street-leg annotations from the planner (FrozenRoute.swift, SkateTiming.swift) pull in MapKit and the rest of the
// app. The router never sets them, so the bench stands them in with empty types.
struct FrozenRoute: Equatable, Sendable {}
struct LegTiming: Equatable, Sendable {}
