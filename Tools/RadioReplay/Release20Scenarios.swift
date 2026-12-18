import CoreBluetooth
import Foundation
import UIKit

/// Release 20 Bluetooth findings L1–L3. Each scenario counts its writes.
extension Replay {
    static func release20() {
        modeReadBack()
        modeCounts()
        coveredReadBack()
        awakeBackgroundRide()
    }

    // MARK: L4. A background ride kept awake by trip location

    /// A first link notifies nothing, so a suspended background ride keeps one read in flight. When trip location
    /// keeps Coast running, the clock polls on the ride cadence and the chain adds nothing.
    static func awakeBackgroundRide() {
        run("R20 L4: a background ride kept awake by trip location reads on the ride cadence") { r in
            r.firstLink()
            r.advance(3)
            r.s.requestBoundary(.start)
            r.respond()
            precondition(r.s.active != nil && r.peer.subscriptions.isEmpty)
            r.advance(10)
            // The board answers within 100 ms; the clock ticks once a second.
            @MainActor func seconds(_ count: Int) -> Int {
                let start = r.peer.readTotal
                for tenth in 1...(count * 10) {
                    r.now += 0.1
                    if tenth % 10 == 0 { r.s.tick() }
                    for _ in 0..<r.peer.reads.count { r.reply(r.peer.reads[0].field) }
                }
                return r.peer.readTotal - start
            }
            let foreground = seconds(60)
            r.s.tripLocation(running: true)
            r.leave()
            precondition(r.s.needsClock, "The ride keeps the clock")
            _ = seconds(5)
            let background = seconds(60)
            FileHandle.standardOutput.write(Data("READS awake background ride = \(background), foreground = \(foreground)\n".utf8))
            precondition(background <= foreground, "\(background) reads in the background, \(foreground) in front")
            // A minute after arrival the trip closes and its location stops: the chain takes over before iOS suspends.
            for _ in 0..<r.peer.reads.count { r.reply(r.peer.reads[0].field) }
            precondition(r.peer.reads.isEmpty)
            r.s.tripLocation(running: false)
            precondition(!r.peer.reads.isEmpty, "A read is in flight to wake Coast")
            r.open()
        }
    }

    /// The pre-write checks before the tap, then only the selected mode and the reported count after the send.
    static func switchMode(_ r: Scenario, from original: Int, to target: Int, count: Int) {
        r.s.selectMode(target, on: r.s.linkID, from: original, count: count, confirmed: true)
        finishWrite(r, .mode, [UInt8(target)])
        precondition(r.s.board.selection == target && r.s.confirmations == 1 && r.s.message == nil, r.s.message?.title ?? "")
    }

    // MARK: L1. A slow acknowledgement

    static func modeReadBack() {
        run("R20 L1: a mode acknowledgement 3.5 s after the write still confirms the change", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            precondition(r.peer.writes.count == 1 && r.s.pending == .mode)
            // No poll runs during a command, so the parked speed reading from the checks lapses meanwhile.
            r.advance(3, answering: false)
            r.now += 0.5
            r.set(.mode, [0])
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            r.respond()
            precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil, r.s.message?.title ?? "")
            precondition(r.peer.state == .connected && r.s.board.modeName == "Beginner")
        }
        run("R20 L1: a slow acknowledgement that reads back the old mode is still unconfirmed", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            r.advance(3, answering: false)
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            r.respond()
            precondition(r.s.message?.title == "Mode change unconfirmed" && r.s.pending == nil && r.peer.state == .disconnecting)
        }
        run("R20 L1: a different controller in the read-back is unconfirmed", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            r.set(.mode, [0])
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            r.reply(.mode)
            r.set(.modeCount, [4])
            r.reply(.modeCount)
            precondition(r.s.confirmations == 0 && r.s.message?.title == "Mode change unconfirmed", r.s.message?.title ?? "")
        }
        run("R20 L1: an acknowledgement after the 6 s deadline is unconfirmed", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            r.advance(7, answering: false)
            precondition(r.s.pending == nil && r.s.message?.title == "Mode change unconfirmed", r.s.message?.title ?? "")
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            precondition(r.s.confirmations == 0)
        }
    }

    // MARK: L2. Four and five modes, and a mode outside the count

    static func modeCounts() {
        run("R20 L2: a 5-mode controller switches to Hyper with one write and a read-back", writes: 1) { r in
            r.set(.modeCount, [5])
            r.parked()
            precondition(r.s.board.modeNames == ["Beginner", "Eco", "Expert", "Pro", "Hyper"], "\(r.s.board.modeNames)")
            switchMode(r, from: 2, to: 4, count: 5)
            precondition(r.s.board.modeName == "Hyper" && Array(r.peer.writes[0].1) == [4])
        }
        run("R20 L2: a 4-mode controller switches to Pro with one write and a read-back", writes: 1) { r in
            r.set(.modeCount, [4])
            r.parked()
            switchMode(r, from: 2, to: 3, count: 4)
            precondition(r.s.board.modeName == "Pro")
        }
        run("R20 L2: Hyper is never offered or sent on a 4-mode controller") { r in
            r.set(.modeCount, [4])
            r.parked()
            r.s.selectMode(4, on: r.s.linkID, from: 2, count: 4, confirmed: true)
            precondition(r.s.pending == nil && r.s.notice == "No change sent. Check the mode and try again.")
        }
        run("R20 L2: mode 4 on a 4-mode count locks controls and says why") { r in
            r.set(.modeCount, [4])
            r.set(.mode, [4])
            r.verified()
            r.advance(5)
            let reason = "Ride mode outside the board’s 4 modes"
            precondition(r.s.controlLock(for: .mode, at: r.now) == .modeOutside(4))
            precondition(r.s.controlLock(for: .lights, at: r.now) == .modeOutside(4))
            precondition(ControlLock.modeOutside(4).text == reason)
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            precondition(r.s.pending == nil && r.s.notice == reason + ".", r.s.notice ?? "nil")
            precondition(r.s.board.beamsBlocker(.brightness, target: 50, at: r.now) == .modeOutside(mode: 4, count: 4))
            precondition(r.s.board.modeBlocker(baseline: r.s.baseline, at: r.now) == reason + ".")
            r.s.selectMode(0, on: r.s.linkID, from: 4, count: 4, confirmed: true)
            precondition(r.s.pending == nil)
            // Back in a listed mode on the remote, controls open again with no reconnection.
            r.set(.mode, [2])
            // Parked, mode is read every 25 s.
            r.advance(30)
            precondition(r.s.controlLock(for: .lights, at: r.now) == nil && r.connects == 2,
                         "\(String(describing: r.s.controlLock(for: .lights, at: r.now))) \(r.connects)")
        }
    }

    // MARK: L3. Control Center during a read-back

    static func coveredReadBack() {
        for applies in [true, false] {
            let name = applies ? "still confirms a change the module applies at 1.5 s"
                : "is unconfirmed when the module never applies it, and nothing is resent"
            run("R20 L3: Control Center during the Beams read-back \(name)", writes: 1) { r in
                r.handle(.brightness).properties = [.read, .writeWithoutResponse]
                r.parked()
                unacknowledged(r, .brightness, 50)
                r.reply(.brightness)
                precondition(r.s.pending == .brightness && r.peer.reads.isEmpty, "Waits for the next tick")
                UIApplication.shared.applicationState = .inactive
                r.s.resignedActive()
                precondition(r.s.pending == .brightness && r.s.needsClock && r.peer.state == .connected && r.s.message == nil)
                if applies { r.set(.brightness, [50]) }
                r.advance(5)
                if applies {
                    precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil, r.s.message?.title ?? "")
                    precondition(r.peer.state == .connected)
                } else {
                    precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
                    precondition(r.peer.readLog.filter { $0 == .brightness }.count >= BeamsTransaction.rechecks + 1)
                }
                r.open()
                if !applies, r.peer.state == .disconnecting { r.closed() }
            }
        }
        run("R20 L3: going to the background during the Beams read-back is unconfirmed", writes: 1) { r in
            r.handle(.brightness).properties = [.read, .writeWithoutResponse]
            r.parked()
            unacknowledged(r, .brightness, 50)
            r.reply(.brightness)
            UIApplication.shared.applicationState = .inactive
            r.s.resignedActive()
            precondition(r.s.pending == .brightness)
            r.s.enteredBackground()
            precondition(r.s.message?.title == "Beams change unconfirmed" && r.s.pending == nil)
            if r.peer.state == .disconnecting { r.closed() }
            r.open()
        }
        run("R20 L3: a tap not yet sent still stops when Control Center opens") { r in
            r.parked()
            r.s.change(.brightness, to: 50, on: r.s.linkID, confirmed: true)
            UIApplication.shared.applicationState = .inactive
            r.s.resignedActive()
            r.advance(5)
            precondition(r.s.pending == nil && r.s.notice == "No change sent. Try again." && r.peer.state == .connected)
            r.open()
        }
        run("R20 L3: Control Center while a mode write waits for its acknowledgement still confirms", writes: 1) { r in
            r.parked()
            r.s.selectMode(0, on: r.s.linkID, from: 2, count: 3, confirmed: true)
            r.respond()
            precondition(r.peer.writes.count == 1)
            UIApplication.shared.applicationState = .inactive
            r.s.resignedActive()
            r.set(.mode, [0])
            r.s.peripheral(r.peer, didWriteValueFor: r.handle(.mode), error: nil)
            r.respond()
            precondition(r.s.pending == nil && r.s.confirmations == 1 && r.s.message == nil, r.s.message?.title ?? "")
            r.open()
        }
    }
}
