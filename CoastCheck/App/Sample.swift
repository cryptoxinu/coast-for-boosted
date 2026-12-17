import Foundation

enum Reading: String, CaseIterable {
    case model = "7DC59643"
    case count = "7DC55DEC"
    case selected = "7DC55F22"

    private static let suffix = "-C61F-11E5-9912-BA0BE0483C18"
    static let service = BoardAdvertisement.vehicle
    var uuid: String { rawValue + Self.suffix }
}

struct Sample {
    enum Issue: Error { case unexpected, unknownModel, invalidCount, invalidSelection }
    private(set) var model: String?
    private(set) var count: Int?
    private(set) var selectedName: String?

    var modeNames: [String] {
        Array(["Beginner", "Eco", "Expert", "Pro", "Hyper"].prefix(count ?? 0))
    }

    var next: Reading? {
        if model == nil { return .model }
        if count == nil { return .count }
        return selectedName == nil ? .selected : nil
    }

    mutating func accept(_ field: Reading, _ bytes: [UInt8]) throws {
        guard field == next, bytes.count == 1, let byte = bytes.first else { throw Issue.unexpected }
        switch field {
        case .model:
            let names = [1: "Dual", 2: "Dual+", 3: "Plus", 4: "Stealth", 5: "Mini S", 6: "Mini X"]
            guard let name = names[Int(byte)] else { throw Issue.unknownModel }
            model = name
        case .count:
            guard (1...5).contains(byte) else { throw Issue.invalidCount }
            count = Int(byte)
        case .selected:
            guard let count, Int(byte) < count else { throw Issue.invalidSelection }
            selectedName = modeNames[Int(byte)]
        }
    }

    func needsReview(previous: Int?) -> Bool {
        guard let count else { return true }
        return count < 3 || count < (previous ?? 0) || selectedName == nil
    }
}
