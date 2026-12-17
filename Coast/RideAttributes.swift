import ActivityKit
import Foundation

struct RideAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Phase: String, Codable { case riding, saved, interrupted }

        var phase = Phase.riding
        /// Nil when the board hasn't reported speed within Coast's three-second limit.
        var speed: Int?
        var distance: String
        var battery: Int
        var belowReserve = false
        /// Set once the ride ends, so the timer stops.
        var end: Date?
    }

    var start: Date
    var unit: String
    var speedUnit: String
    var startBattery: Int
}
