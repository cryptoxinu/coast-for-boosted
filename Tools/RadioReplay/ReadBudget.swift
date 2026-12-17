import CoreBluetooth
import Foundation

/// Read requests per scripted link. Passive calibration must not add a single one.
extension Replay {
    /// Measured before passive calibration existed.
    static let readBudget = ["parked visit": 44, "foreground ride": 477, "recorded ride": 244]

    static func odometer(_ ticks: UInt32) -> [UInt8] { withUnsafeBytes(of: ticks.littleEndian) { Array($0) } }

    static func budget() {
        var measured: [String: Int] = [:]
        run("read budget: parked visit") { r in
            r.verified()
            let start = r.peer.readTotal
            r.advance(60)
            r.rest()
            measured["parked visit"] = r.peer.readTotal - start
        }
        run("read budget: foreground ride without Start ride") { r in
            r.verified()
            let start = r.peer.readTotal
            var ticks: UInt32 = 0x009c4000
            for minute in 1...10 {
                ticks += 1384  // about 0.05 mi on a stock Mini X
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(82 - minute)])
                r.advance(60)
            }
            r.rest()
            measured["foreground ride"] = r.peer.readTotal - start
        }
        run("read budget: recorded ride") { r in
            r.riding()
            let start = r.peer.readTotal
            r.advance(300)
            r.s.requestBoundary(.finish)
            r.respond()
            r.advance(10)
            r.rest()
            measured["recorded ride"] = r.peer.readTotal - start
        }
        for (name, count) in measured.sorted(by: { $0.key < $1.key }) {
            FileHandle.standardOutput.write(Data("READS \(name) = \(count)\n".utf8))
            if let expected = readBudget[name], expected >= 0 { precondition(count == expected, "\(name): \(count) reads, budget \(expected)") }
        }
    }
}
