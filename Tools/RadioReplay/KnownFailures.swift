import CoreBluetooth
import Foundation

/// Reproductions of open bugs. Each asserts the behavior a fix must deliver, so each fails until then
/// and is left out of the standard run. Run one at a time: `Tools/RadioReplay/run.sh <udid> "known failure <name>"`.
/// Once its fix lands, rename the scenario and move it into the group it belongs to.
extension Replay {
    static func knownFailures() {
        // None open. Add new reproductions here.
    }

    /// The demo board has no battery ID. Adds one to the battery service before the first link.
    static func addPackID(_ r: Scenario, _ bytes: [UInt8]) {
        let service = r.peer.services!.first { $0.uuid.uuidString == Field.packID.service }!
        let c = CBCharacteristic(.packID, bytes)
        c.properties = [.read]
        c.service = service
        service.characteristics!.append(c)
    }
}
