import Foundation

/// How turns are written and said, the same on the phone, the Lock Screen and the Watch.
enum TurnWords {
    /// Rounded the way a navigator says it: "200 ft", "0.3 mi", "150 m", "1.2 km".
    static func distance(_ meters: Double, metric: Bool) -> String {
        let (amount, unit) = parts(meters, metric: metric)
        return "\(amount) \(unit)"
    }

    static func spoken(_ meters: Double, metric: Bool) -> String {
        let (amount, unit) = parts(meters, metric: metric)
        let one = amount == "1"
        switch unit {
        case "ft": return "\(amount) feet"
        case "mi": return "\(amount) \(one ? "mile" : "miles")"
        case "m": return "\(amount) meters"
        default: return "\(amount) \(one ? "kilometer" : "kilometers")"
        }
    }

    private static func parts(_ meters: Double, metric: Bool) -> (String, String) {
        let meters = max(0, meters)
        if metric {
            if meters < 950 { return ("\(Int(rounded(meters, to: meters < 100 ? 10 : 50)))", "m") }
            return (decimal(meters / 1000), "km")
        }
        let feet = meters * 3.28084
        if feet < 1000 { return ("\(Int(rounded(feet, to: feet < 100 ? 10 : 50)))", "ft") }
        return (decimal(meters / 1609.344), "mi")
    }

    private static func rounded(_ value: Double, to step: Double) -> Double { max(step, (value / step).rounded() * step) }

    private static func decimal(_ value: Double) -> String {
        let tenth = (value * 10).rounded() / 10
        return tenth == tenth.rounded() ? "\(Int(tenth))" : String(format: "%.1f", tenth)
    }

    /// "In 200 feet, turn left onto Kent Ave". Apple's instruction is kept, only its first letter lowered.
    static func approach(_ text: String, meters: Double, metric: Bool) -> String {
        "In \(spoken(meters, metric: metric)), \(text.prefix(1).lowercased() + text.dropFirst())"
    }
}

extension RouteCue.Turn {
    var symbol: String {
        switch self {
        case .straight: "arrow.up"
        case .slightLeft: "arrow.up.left"
        case .left: "arrow.turn.up.left"
        case .sharpLeft: "arrow.turn.down.left"
        case .slightRight: "arrow.up.right"
        case .right: "arrow.turn.up.right"
        case .sharpRight: "arrow.turn.down.right"
        case .uTurn: "arrow.uturn.down"
        case .arrive: "mappin.and.ellipse"
        }
    }

    /// For VoiceOver, where the arrow alone says nothing.
    var name: String {
        switch self {
        case .straight: "Straight"
        case .slightLeft: "Slight left"
        case .left: "Left"
        case .sharpLeft: "Sharp left"
        case .slightRight: "Slight right"
        case .right: "Right"
        case .sharpRight: "Sharp right"
        case .uTurn: "U-turn"
        case .arrive: "Arrive"
        }
    }
}

extension TripLeg {
    var symbol: String {
        switch kind {
        case .skate: "skateboard.fill"
        case .walk: "figure.walk"
        case .ride: ride?.bus == true ? "bus.fill" : "tram.fill"
        }
    }
}
