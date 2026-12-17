import CoreBluetooth
import Foundation

/// Discovery hints only. Neither mode nor accessory authorization uses advertising data.
struct BoardAdvertisement {
    enum Source: String {
        case vehicle = "Board service"
        case remembered = "Remembered board"
        case name = "Name match only"
    }

    static let vehicle = "7DC55A86-C61F-11E5-9912-BA0BE0483C18"
    static let remoteServices: Set<String> = [
        "F4C4772C-0056-11E6-8D22-5E5517507C66", // Handheld remote
        "AFC05DA0-0CD4-11E6-A148-3E1D05DEFE78"
    ]
    private static let unsupported = remoteServices.union(["DA2B84F1-6279-48DE-BDC0-AFBEA0226079"])

    static func advertisedServices(_ advertisement: [String: Any]) -> Set<String> {
        let keys = [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey]
        return Set(keys.flatMap { advertisement[$0] as? [CBUUID] ?? [] }.map(\.uuidString))
    }

    let name: String
    let source: Source
    let pairingHint: Bool?
    let versionHint: String?

    var detail: String {
        var items = [source.rawValue]
        if pairingHint == true { items.append("Pairing signal") }
        if let versionHint { items.append("Advertised v" + versionHint) }
        return items.joined(separator: " · ")
    }

    init?(advertisement: [String: Any], fallback: String?, remembered: Bool = false) {
        self.init(name: advertisement[CBAdvertisementDataLocalNameKey] as? String ?? fallback ?? "",
                  services: Self.advertisedServices(advertisement),
                  manufacturer: Array(advertisement[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data()),
                  connectable: (advertisement[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue,
                  remembered: remembered)
    }

    init?(name: String, services: Set<String>, manufacturer: [UInt8] = [],
          connectable: Bool? = nil, remembered: Bool = false) {
        let words = name.lowercased().split { !$0.isLetter }
        let compact = words.joined()
        guard connectable != false, services.isDisjoint(with: Self.unsupported),
              !words.contains("remote"), !words.contains("rev"),
              !compact.hasPrefix("boostedrev"), !compact.hasPrefix("boostedremote") else { return nil }
        if services.contains(Self.vehicle) { source = .vehicle }
        else if remembered { source = .remembered }
        else if words.first == "boosted" || compact.hasPrefix("boostedboard") { source = .name }
        else { return nil }

        self.name = name.isEmpty ? "Boosted board" : String(name.prefix(48))
        // Only interpret the eight-byte form corroborated by the archived client and emulator.
        // In particular, the seven-byte scan response is a different record.
        if source == .vehicle, manufacturer.count == 8, manufacturer[1] == 0,
           [0, 2].contains(manufacturer[0]), (1...2).contains(manufacturer[4]),
           manufacturer[2] < 100, manufacturer[3] < 100 {
            pairingHint = manufacturer[0] == 2
            versionHint = manufacturer[2...4].reversed().map(String.init).joined(separator: ".")
        } else {
            pairingHint = nil
            versionHint = nil
        }
    }
}
