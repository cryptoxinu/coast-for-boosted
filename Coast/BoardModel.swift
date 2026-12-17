import Foundation

/// The outline the board artwork draws for a model.
enum BoardShape: String, Sendable {
    case mini, longV3, longV2
}

/// Stock facts for each supported board, keyed by the controller's model byte (`Field.model`).
/// All six use the 7DC55A86 profile (RESEARCH A8). The first generation, the Rev scooter (7)
/// and unknown codes have no case, so Coast stays excluded from them.
///
/// Sources:
/// - Codes and odometer scale: RESEARCH A2 and A3, from the original Android app.
/// - Wheels and range, Mini S, Mini X, Plus, Stealth: Boosted's archived pages,
///   https://web.archive.org/web/20190314182702/https://boostedboards.com/compare/boards ,
///   https://web.archive.org/web/20190601013140/https://boostedboards.com/vehicles/longboards/boosted-plus ,
///   https://web.archive.org/web/20190601013138/https://boostedboards.com/vehicles/longboards/boosted-stealth ,
///   and https://boostedusa.com/pages/boosted-mini-x-overview-and-specs .
/// - Mode speeds: Boosted's manuals. Dual and Dual+: https://www.manualslib.com/manual/3867833/Boosted-Dual.html?page=12 ,
///   Plus and Stealth: https://manualslib.mx/manual/269650/Boosted-Stealth.html?page=6 ,
///   Mini S and Mini X: https://www.manualslib.com/manual/1518574/Boosted-Mini.html?page=10 .
///   The shared figures are the original app's (18, 25, 32, 35 and 38 km/h), which round to the manuals' mph.
/// - V2 range: 7 mi SR and 12 mi XR, Boosted's launch figures in
///   https://techcrunch.com/2016/05/19/boosteds-v2-electric-skateboards-go-12-miles-with-swappable-batteries/ .
/// - Pulleys and V2 wheels: https://foreverboosted.co/faq gives 56T wheel pulleys on V2 and V3 and 80 mm
///   wheels on V2. The odometer scales in A3 differ by exactly 85/80, which fits the same pulley on every model.
///
/// Not verified against Boosted's own pages: the V2 80 mm wheels and the 56T pulley on the Mini. A Mini S on an
/// XR pack uses the low end of Boosted's "12–14 mile" figure, the conservative choice.
enum BoardModel: Int, CaseIterable, Codable, Identifiable, Sendable {
    case dual = 1, dualPlus, plus, stealth, miniS, miniX

    /// Top speed for each mode slot, Beginner to Hyper, from the original app.
    static let sharedTopMPH = [11.2, 15.5, 19.9, 21.7, 23.6]
    /// The SR pack's rated range, the unit of the original app's range formula.
    static let standardMiles = 7.0

    var id: Int { rawValue }
    var name: String { "Boosted " + shortName }
    var shortName: String {
        switch self {
        case .dual: "Dual"
        case .dualPlus: "Dual+"
        case .plus: "Plus"
        case .stealth: "Stealth"
        case .miniS: "Mini S"
        case .miniX: "Mini X"
        }
    }

    var generation: Int { [.dual, .dualPlus].contains(self) ? 2 : 3 }

    var shape: BoardShape {
        switch self {
        case .dual, .dualPlus: .longV2
        case .plus, .stealth: .longV3
        case .miniS, .miniX: .mini
        }
    }

    var wheelMM: Int { [.plus, .stealth].contains(self) ? 85 : 80 }
    var pulleyTeeth: Int { 56 }
    /// Stock miles per odometer tick.
    var milesPerTick: Double { [.plus, .stealth].contains(self) ? 0.000038386 : 0.000036128 }

    var modeCount: Int {
        switch self {
        case .dual, .miniS, .miniX: 3
        case .dualPlus, .plus: 4
        case .stealth: 5
        }
    }
    var modeNames: [String] { Array(Snapshot.modes.prefix(modeCount)) }

    /// Top speed for each mode slot. Slots past `modeCount` keep the shared figures, for a controller
    /// that reports more modes than stock.
    var topMPH: [Double] {
        var speeds = Self.sharedTopMPH
        if self == .miniS { speeds[2] = 18 }
        return speeds
    }

    /// The pack it shipped with: 1 = SR, 2 = XR. Nil for V2, sold with either.
    var stockPack: Int? {
        switch self {
        case .dual, .dualPlus: nil
        case .miniS: 1
        case .plus, .stealth, .miniX: 2
        }
    }

    /// Boosted's "up to" range on a full charge, in miles. `pack` is the reported pack, 1 = SR or 2 = XR.
    /// Nil when neither the report nor the model settles the pack.
    func ratedMiles(pack: Int?) -> Double? {
        switch pack ?? stockPack {
        case 1: Self.standardMiles
        case 2: generation == 2 || self == .miniS ? 12 : 14
        default: nil
        }
    }

    /// Stock wheels and pulley, for labels.
    var stockParts: String { "\(wheelMM) mm · \(pulleyTeeth)T" }
}
