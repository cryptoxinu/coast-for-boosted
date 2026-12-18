import Foundation

/// The one description of the connection. Board, Beams, modes and Garage all read this value.
enum BoardStatus: Equatable {
    case bluetoothOff, noPermission, noBluetooth
    case newRider, searching, choosing, pairingPrompt, connecting
    case looking(String), disconnected(String)
    case notFound, noReply, unsupported, pairAgain
    case changed, missing, live, demo

    enum Action: Equatable {
        case openSettings, findBoard, cancel, connect, pairAgain, review, refresh

        var title: String {
            switch self {
            case .openSettings: "Open Settings"
            case .findBoard: "Connect"
            case .cancel: "Cancel"
            case .connect: "Connect"
            case .pairAgain: "Pair Again"
            case .review: "Review"
            case .refresh: "Refresh"
            }
        }
    }

    var title: String? {
        switch self {
        case .bluetoothOff: "Bluetooth is off"
        case .noPermission: "Allow Bluetooth"
        case .noBluetooth: "Bluetooth unavailable"
        case .newRider: "Connect your board"
        case .searching: "Looking for your board"
        case .choosing: "Choose your board"
        case .pairingPrompt: "Pair with iPhone"
        case .connecting: "Connecting…"
        case .looking(let name): "Looking for \(name)…"
        case .disconnected: "Disconnected"
        case .notFound: "Board not found"
        case .noReply: "Couldn’t connect"
        case .unsupported: "Board not supported"
        case .pairAgain: "Pair again"
        case .changed: "Board changed"
        case .missing: "Some readings are missing"
        case .live, .demo: nil
        }
    }

    var line: String? {
        switch self {
        case .bluetoothOff: "Turn it on to connect."
        case .noPermission: "Coast needs it to reach the board."
        case .noBluetooth: "This device can’t connect to a board."
        case .searching: "Press its power button 5 times."
        case .pairingPrompt: "Tap Pair when iOS asks."
        case .looking: "Turn it on and keep it nearby."
        case .notFound, .noReply: "Turn it on and move closer."
        case .unsupported: "Coast doesn’t recognize it."
        case .pairAgain: "The board forgot this iPhone."
        case .changed: "Controls are locked."
        default: nil
        }
    }

    var action: Action? {
        switch self {
        case .noPermission: .openSettings
        case .newRider, .notFound, .noReply, .unsupported: .findBoard
        case .searching, .pairingPrompt, .connecting: .cancel
        case .disconnected: .connect
        case .pairAgain: .pairAgain
        case .changed: .review
        case .missing: .refresh
        default: nil
        }
    }

    var actionTitle: String? {
        switch self {
        case .notFound, .noReply, .unsupported: "Try Again"
        default: action?.title
        }
    }
}

extension BoardSession {
    var boardName: String { prefs.boardName }

    /// First match wins.
    var status: BoardStatus {
        if demo { return .demo }
        if state == .live {
            if boardChanged { return .changed }
            return missingReading == nil ? .live : .missing
        }
        switch scanIssue {
        case .off: return .bluetoothOff
        case .permission: return .noPermission
        case .unsupported: return .noBluetooth
        case nil: break
        }
        let pairing = hold == .pairing
        switch phase {
        case .scanning: return lookingUpSavedBoard ? .looking(boardName) : (nearby.isEmpty ? .searching : .choosing)
        case .services, .fields: return waitingForPairing ? .pairingPrompt : .connecting
        case .connecting(let deadline): return deadline == nil ? .looking(boardName) : .connecting
        case .waiting: return pairing || savedID == nil || unlocking ? .connecting : .looking(boardName)
        default: break
        }
        if !nearby.isEmpty { return .choosing }
        if pairing || failure == .pairing { return .pairAgain }
        switch failure {
        case .notFound: return .notFound
        case .noReply: return .noReply
        case .unsupported: return .unsupported
        default: return savedID == nil ? .newRider : .disconnected(boardName)
        }
    }
}

/// The one reason a control is locked, in a line the rider can act on.
enum ControlLock: Equatable {
    case offline, riding, checking, unlock, changed, missing, charging, moving, unavailable
    case modes(Int), firmware(String)
    /// The board reports a mode at or above its own mode count.
    case modeOutside(Int)

    var text: String {
        switch self {
        case .offline: "Not connected"
        case .riding: "Finish your ride first"
        case .checking: "Checking…"
        case .unlock: "Tap to unlock"
        case .changed: "Board changed"
        case .missing: "Some readings are missing"
        case .charging: "Unplug the charger first"
        case .moving: "Stop to change this"
        case .unavailable: "Not available on this board"
        case .modes(let count): "Only \(count) modes found. Controls are off."
        case .firmware(let version): "Needs firmware 2.7.0–2.7.2. This board has \(version)."
        case .modeOutside(let count): "Ride mode outside the board’s \(count) modes"
        }
    }
}

/// What the pairing guide shows. Pair Again opens it for the board the status is about.
struct PairingSteps: Equatable {
    struct Step: Equatable {
        let title: String
        let hint: String?
    }

    /// The board dropped this iPhone, so iOS may still hold the old pairing.
    var again = false
    /// Pairing again didn't help, so the old pairing has to go first.
    var forgetFirst = false

    static let forget = Step(title: "Forget this device", hint: "In iPhone Settings > Bluetooth, tap the info button next to your board.")

    var title: String { again ? "Pair again" : "How to pair" }

    var steps: [Step] {
        let pair = [Step(title: "Turn on the board", hint: "Leave the remote off."),
                    Step(title: "Press its power button 5 times", hint: "Quickly. The light flashes blue."),
                    Step(title: "Tap Connect", hint: "Accept the pairing request.")]
        guard again else { return pair }
        return forgetFirst ? [Self.forget] + pair : pair + [Step(title: "Still not pairing? Forget this device", hint: Self.forget.hint)]
    }
}

extension BoardSession {
    /// The pairing guide's steps. Pair Again always opens the recovery steps, for a saved board or one that never
    /// finished its first pairing, and a saved board that lost its pairing keeps them while Coast scans for it.
    var pairingSteps: PairingSteps {
        let again = status == .pairAgain || hold == .pairing
        return PairingSteps(again: again, forgetFirst: again && forgetDeviceFirst)
    }
}
