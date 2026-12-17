import Foundation

/// Observations from the current connection only, with no device or account identifiers.
struct FieldAccess {
    let readable: Bool
    let updates: Bool
    let acknowledgedWrite: Bool
    /// Offered by the characteristic, not proof that the board applies such a write.
    var unacknowledgedWrite = false
    var subscribed = false
    var subscriptionFailed = false
    var readFailed = false
    var timedOut = false
    var invalid = false

    var channels: String {
        var items: [String] = []
        if readable { items.append("Read") }
        if updates {
            items.append(subscribed ? "Subscribed" : (subscriptionFailed ? "Subscription failed" : "Updates offered"))
        }
        if acknowledgedWrite { items.append("Write with response offered") }
        if unacknowledgedWrite { items.append("Write without response offered") }
        return items.isEmpty ? "No supported access" : items.joined(separator: " · ")
    }

    /// The characteristic's own properties, one word each, for the Beams check in Readings.
    var properties: String {
        let offered: [(Bool, String)] = [(readable, "Read"), (updates, "Notify"),
                                         (acknowledgedWrite, "Write"), (unacknowledgedWrite, "Write without response")]
        let names = offered.filter(\.0).map(\.1)
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }

    func status(_ field: Field, on board: Snapshot) -> String {
        if timedOut { return "Read timed out" }
        if readFailed { return "Read failed" }
        if invalid { return "Unexpected data" }
        if board.values[field] != nil { return "Received" }
        if board.dates[field] != nil { return "Stale" }
        if !readable && !subscribed { return "No read available" }
        return "Waiting"
    }
}

extension Snapshot {
    func report(access: [Field: FieldAccess], simulated: Bool) -> String {
        let fields: [Field] = [.model, .modeCount, .mode, .speed, .odometer, .boardUnits,
                               .battery, .charging, .capacity, .packFirmware, .motorFirmware,
                               .lights, .startup, .brightness, .pattern]
        let lines = fields.map { field -> String in
            let prefix = field.label + " · "
            if (field == .motorFirmware || field == .packFirmware), let bytes = values[field],
               !(3...4).contains(bytes.count) { return prefix + "Unexpected data" }
            if simulated { return prefix + display(field) }
            guard let flags = access[field] else { return prefix + "Not discovered" }
            var value = flags.status(field, on: self)
            if values[field] != nil && !flags.timedOut { value = display(field) }
            return prefix + value + " (" + flags.channels + ")"
        }
        return lines.joined(separator: "\n")
    }
}

struct ChargeHistory {
    struct Reading: Identifiable {
        let date: Date
        let percent: Int
        let charging: Bool?
        var id: Date { date }
    }
    private(set) var points: [Reading] = []
    mutating func observe(_ board: Snapshot, at time: Date) {
        guard board.fresh(.battery, at: time, seconds: 35), let value = board.byte(.battery) else { return }
        let charging = board.fresh(.charging, at: time, seconds: 25) ? board.isCharging : nil
        if let previous = points.last {
            guard time > previous.date else { return }
            if previous.charging == charging && previous.percent == value { return }
        }
        points.append(Reading(date: time, percent: value, charging: charging))
        if points.count > 240 { points.removeFirst() }
    }
}
