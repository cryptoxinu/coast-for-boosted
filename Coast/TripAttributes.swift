import ActivityKit
import Foundation

/// The followed trip's Live Activity. Holds the next turn and the leg, never the destination, the line
/// or a location, so the Lock Screen shows only what the rider needs at a glance.
struct TripAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable { case turn, leg, offRoute, paused, maps, arrived, ended }

        var phase: Phase
        /// An SF Symbol: the turn arrow, or the leg's mode.
        var symbol: String
        /// Rounded, in the rider's units: "200 ft". Nil when there's no distance to give.
        var distance: String?
        /// Apple's instruction, or the leg: "Turn left onto Kent Ave", "Take the L".
        var text: String
        var recording = false
        /// A second line for a moment, such as "New route · 2 min longer".
        var note: String?

        /// The trip is over: what it shows is final and never goes stale.
        var final: Bool { phase == .arrived || phase == .ended }
    }

    var start: Date
}
