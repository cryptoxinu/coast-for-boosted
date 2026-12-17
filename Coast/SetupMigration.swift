import Foundation

extension CodingUserInfoKey {
    /// The board old setups belong to, when it isn't a Mini X. Read by `LegacySetup`.
    static let legacyModel = CodingUserInfoKey(rawValue: "legacyModel")!
}

/// Earlier versions saved a setup as a wheel preset and a pulley, both measured against the Mini's 80 mm
/// wheels and 56T pulley and its odometer scale. They now read as setups on the rider's own board, keeping
/// every saved distance and fine adjustment exactly as it was.
enum LegacySetup {
    static let stockWheel = "Lunar • Stock"
    static let diameters = [
        "Boosted 105s": 105, "Orangatang Caguama": 85, stockWheel: 80,
        "Orangatang Kegel": 80, "Orangatang Bee’s Knees": 90, "Orangatang Dad Bod": 105
    ]
    /// The presets whose pulley defaulted to 68T when none was saved.
    static let largePulley: Set = ["Boosted 105s", "Orangatang Caguama", "Orangatang Dad Bod"]

    /// Nil parts are stock. Nil overall for a preset Coast never had.
    /// Boards with the Mini's wheels share its scale, so old stock stays stock. On the Plus and Stealth,
    /// old stock distances were measured as 80 mm wheels, and become those parts to stay exact.
    static func setup(wheel: String, teeth: Int, customMM: Int?, calibration: Double = 1,
                      model: BoardModel = .miniX) -> Setup? {
        guard let preset = diameters[wheel] else { return nil }
        let stock = wheel == stockWheel && customMM == nil && teeth == 56 && model.wheelMM == stockMM
        return Setup(model: model, parts: stock ? nil : Parts(mm: customMM ?? preset, teeth: teeth), calibration: calibration)
    }

    /// The wheel size old setups were measured against.
    static let stockMM = 80

    static func model(_ decoder: Decoder) -> BoardModel {
        decoder.userInfo[.legacyModel] as? BoardModel ?? .miniX
    }

    /// The preset's own name, kept as the rider's name for the parts.
    static func name(wheel: String, customMM: Int?) -> String? {
        customMM == nil && wheel != stockWheel && diameters[wheel] != nil ? wheel : nil
    }

    /// Converts a saved key, "Boosted 105s-68" or "Lunar • Stock-56-97mm", to `Setup.key`.
    static func key(_ old: String, model: BoardModel = .miniX) -> String? {
        let pieces = old.split(separator: "-").map(String.init)
        guard (2...3).contains(pieces.count), let teeth = Int(pieces[1]) else { return nil }
        var custom: Int?
        if pieces.count == 3 {
            guard pieces[2].hasSuffix("mm"), let mm = Int(pieces[2].dropLast(2)) else { return nil }
            custom = mm
        }
        return setup(wheel: pieces[0], teeth: teeth, customMM: custom, model: model)?.key
    }
}

extension Setup: Codable {
    private enum CodingKeys: String, CodingKey {
        case model, parts, calibration
        case wheel, teeth, customMM
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let calibration = try container.decodeIfPresent(Double.self, forKey: .calibration) ?? 1
        if let wheel = try container.decodeIfPresent(String.self, forKey: .wheel) {
            let teeth = try container.decodeIfPresent(Int.self, forKey: .teeth) ?? 56
            let custom = try container.decodeIfPresent(Int.self, forKey: .customMM)
            guard let legacy = LegacySetup.setup(wheel: wheel, teeth: teeth, customMM: custom, calibration: calibration,
                                                 model: LegacySetup.model(decoder)) else {
                throw DecodingError.dataCorruptedError(forKey: .wheel, in: container, debugDescription: "Unknown wheel")
            }
            self = legacy
        } else {
            self.init(model: try container.decode(BoardModel.self, forKey: .model),
                      parts: try container.decodeIfPresent(Parts.self, forKey: .parts), calibration: calibration)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(model, forKey: .model)
        try container.encodeIfPresent(parts, forKey: .parts)
        try container.encode(calibration, forKey: .calibration)
    }
}

/// The old per-preset pulleys. A dictionary keyed by an enum was saved as a flat key, value list.
struct LegacyPulleys: Codable, Equatable {
    var teeth: [String: Int]

    init(from decoder: Decoder) throws {
        if let keyed = try? decoder.singleValueContainer().decode([String: Int].self) {
            teeth = keyed
            return
        }
        var list = try decoder.unkeyedContainer()
        var result: [String: Int] = [:]
        while !list.isAtEnd {
            let wheel = try list.decode(String.self)
            result[wheel] = try list.decode(Int.self)
        }
        teeth = result
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(teeth)
    }
}

extension Preferences {
    /// The model in the saved board's records. Without one, as after Forget board, the model every
    /// remaining record agrees on.
    func recordedModel(for saved: String?) -> BoardModel? {
        if let saved, let code = controllerRecords[saved]?.model ?? mileage?[saved]?.model {
            return BoardModel(rawValue: code)
        }
        let codes = Set(controllerRecords.values.map(\.model) + (mileage?.values.map(\.model) ?? []))
        return codes.count == 1 ? codes.first.flatMap(BoardModel.init(rawValue:)) : nil
    }

    /// Moves an old setup to parts on `model`, keeping its fine adjustments and first estimates.
    /// Decode with the same model in `userInfo[.legacyModel]` so saved rides match. Does nothing for
    /// settings already in the new form.
    mutating func migrateSetup(model: BoardModel = .miniX) {
        guard let wheel else { return }
        let teeth = pulleys?.teeth[wheel] ?? (LegacySetup.largePulley.contains(wheel) ? 68 : 56)
        let current = LegacySetup.setup(wheel: wheel, teeth: teeth, customMM: customMM, model: model)
        parts = current?.parts
        partsName = LegacySetup.name(wheel: wheel, customMM: customMM)
        let currentOld = "\(wheel)-\(teeth)" + (customMM.map { "-\($0)mm" } ?? "")
        // Old keys can merge, for example two 105 mm presets. The selected one wins.
        func moved(_ values: [String: Double], unset: (String) -> Double?) -> [String: Double] {
            var result: [String: Double] = [:]
            for (old, value) in values.sorted(by: { ($0.key == currentOld ? 0 : 1, $0.key) < ($1.key == currentOld ? 0 : 1, $1.key) }) {
                guard value != unset(old), let key = LegacySetup.key(old, model: model), result[key] == nil else { continue }
                result[key] = value
            }
            return result
        }
        tuning = moved(tuning) { _ in nil }
        // A first estimate equal to the old default counted as unset.
        baselines = moved(baselines) { $0.hasPrefix("Boosted 105s-") ? 7 : 8 }
        // On the Plus and Stealth the old stock reading was 80/85 of the real distance. The rider now gets
        // true stock, keeping a fine adjustment they made in real terms. An adjustment that wouldn't stay
        // in range on true stock keeps the old 80 mm parts instead, which read exactly the same.
        if wheel == LegacySetup.stockWheel, customMM == nil, teeth == 56, model.wheelMM != LegacySetup.stockMM,
           let measured = current?.key {
            let scaled = tuning[measured].map { $0 * Double(LegacySetup.stockMM) / Double(model.wheelMM) }
            if scaled.map({ (0.6...1.5).contains($0) }) ?? true {
                parts = nil
                let stock = Setup(model: model).key
                if let old = tuning[measured], old != 1 { tuning[stock] = scaled }
                if let chosen = baselines[measured] { baselines[stock] = chosen }
            }
        }
        self.wheel = nil
        customMM = nil
        pulleys = nil
    }
}
