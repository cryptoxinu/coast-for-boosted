import CoreBluetooth
import Foundation

/// Passive range calibration on the real session: points come only from reads Coast already makes.
extension Replay {
    static let demoTicks: UInt32 = 0x009c4000

    static func ticks(miles: Double, setup: Setup) -> UInt32 { UInt32(setup.ticks(miles: miles).rounded()) }

    static func passive() {
        run("passive: grace snapshot, ride away, reconnect counts one trip") { r in
            r.verified()
            r.advance(5)
            let first = r.s.prefs.calibration?.chains[r.peer.identifier.uuidString]
            precondition(first?.last.battery == 82 && first?.anchor == first?.last, "The first fresh point on the link")
            r.rest()
            precondition(r.peer.state == .disconnected && r.s.state != .live)
            r.now += 30 * 60
            r.set(.odometer, odometer(demoTicks + ticks(miles: 2, setup: r.s.prefs.setup)))
            r.set(.battery, [62])
            r.open()
            r.discover()
            r.respond()
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.count == 1 && trips[0].spent == 20 && abs(trips[0].miles - 2) < 0.01, "\(trips)")
            precondition(trips[0].hidden > 0, "Two links: a charge could have hidden in the idle time")
            precondition(r.s.rangeModel.rates[2].origin == .rides(1))
        }
        run("passive: a readable pack ID answered in request order keeps the trip") { r in
            // Core Bluetooth answers one request at a time, so the pack ID lands before the
            // firmware read that completes trust. Its late, out-of-order twin is passive M1.
            addPackID(r, [0x11, 0x22, 0x33, 0x44])
            r.verified()
            r.advance(5)
            r.rest()
            r.now += 20 * 60
            r.set(.odometer, odometer(demoTicks + ticks(miles: 2, setup: r.s.prefs.setup)))
            r.set(.battery, [62])
            r.open()
            r.discover()
            r.respond()
            let chain = r.s.prefs.calibration?.chains[r.peer.identifier.uuidString]
            precondition(chain?.last.source.hasSuffix("/—") == false, "\(String(describing: chain))")
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.count == 1 && trips[0].spent == 20 && !trips[0].source.hasSuffix("/—"), "\(trips)")
        }
        run("passive: a higher battery on reconnect is a charge, not a trip") { r in
            r.verified()
            r.advance(5)
            r.rest()
            r.now += 30 * 60
            r.set(.odometer, odometer(demoTicks + ticks(miles: 2, setup: r.s.prefs.setup)))
            r.set(.battery, [90])
            r.open()
            r.discover()
            r.respond()
            precondition(r.s.prefs.calibration?.trips.isEmpty == true)
            precondition(r.s.prefs.calibration?.charges.last?.kind == .between)
        }
        run("passive: one long foreground link without Start ride counts the ride") { r in
            r.verified()
            r.advance(5)
            var ticks = demoTicks
            for minute in 1...20 {
                ticks += Self.ticks(miles: 0.15, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(82 - minute)])
                r.advance(60)
            }
            precondition(r.s.prefs.calibration?.trips.isEmpty == true, "Counted when the link closes")
            r.rest()
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.count == 1 && trips[0].hidden == 0 && trips[0].spent >= 18 && trips[0].miles > 2.6, "\(trips)")
        }
        run("passive: a Start ride recording in between is never counted twice") { r in
            r.riding()
            var ticks = demoTicks
            for minute in 1...10 {
                ticks += Self.ticks(miles: 0.2, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(82 - 2 * minute)])
                r.advance(60)
            }
            r.s.requestBoundary(.finish)
            r.respond()
            precondition(r.s.active == nil && r.s.prefs.rides.count == 1)
            r.advance(40)
            r.rest()
            precondition(r.s.prefs.calibration?.trips.isEmpty == true, "The recorded ride already holds this battery")
            precondition(r.s.rangeModel.trips == 0)
        }
        run("passive: charging seen on a link splits the session and learns the charger") { r in
            r.verified()
            r.advance(5)
            r.set(.charging, [1])
            for minute in 1...10 {
                r.set(.battery, [UInt8(82 + minute)])
                r.advance(60)
            }
            r.set(.charging, [0])
            r.advance(40)
            r.rest()
            let store = r.s.prefs.calibration
            precondition(store?.charges.last?.kind == .seen && store?.trips.isEmpty == true, "\(String(describing: store?.charges))")
            let board = r.peer.identifier.uuidString
            precondition(store?.chargeRates?[board] != nil && store?.rate(for: board) != ChargeRate(), "Watched charging teaches this board's rate")
        }
        run("passive R20 R5: Forget board takes what it taught, charger and trips, and writes nothing") { r in
            r.verified()
            r.advance(5)
            r.set(.charging, [1])
            for minute in 1...10 {
                r.set(.battery, [UInt8(82 + minute)])
                r.advance(60)
            }
            r.set(.charging, [0])
            var ticks = demoTicks
            for minute in 1...20 {
                ticks += Self.ticks(miles: 0.15, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(92 - minute)])
                r.advance(60)
            }
            r.rest()
            let board = r.peer.identifier.uuidString
            let before = r.s.prefs.calibration
            precondition(before?.trips.count == 1 && before?.charges.isEmpty == false && before?.rate(for: board) != ChargeRate(),
                         "\(String(describing: before))")
            r.s.disconnect(forget: true)
            let after = r.s.prefs.calibration
            precondition(after?.trips.isEmpty == true && after?.charges.isEmpty == true && after?.chains[board] == nil,
                         "\(String(describing: after))")
            precondition(after?.rate(for: board) == ChargeRate(), "The charger it taught goes too")
            precondition(r.s.rangeModel.trips == 0)
        }
        run("passive: two charges on one link never hide inside a trip") { r in
            r.verified()
            r.advance(5)
            r.set(.charging, [1])
            r.set(.battery, [90])
            r.advance(60)
            r.set(.charging, [0])
            r.advance(30)
            precondition(r.s.prefs.calibration?.charges.last?.kind == .seen, "Split as soon as a fresh point follows the charge")
            var ticks = demoTicks
            for minute in 1...15 {
                ticks += Self.ticks(miles: 4.0 / 15, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(90 - 2 * minute)])
                r.advance(60)
            }
            r.set(.charging, [1])
            r.advance(30)
            r.leave()
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.count == 1 && trips[0].initial == 90 && trips[0].spent == 30 && trips[0].hidden == 0, "\(trips)")
            r.now += 31
            r.s.releaseLink()
            if r.peer.state == .disconnecting { r.closed() }
            precondition(r.s.prefs.calibration?.chains[r.peer.identifier.uuidString]?.charge != nil, "The second charge waits for the next point")
        }
        run("passive M1: a pack ID that answers after the first point keeps the passive trip") { r in
            addPackID(r, [0x11, 0x22, 0x33, 0x44])
            r.verified()
            r.advance(5)
            let key = r.peer.identifier.uuidString
            precondition(r.s.prefs.calibration?.chains[key]?.last.source.hasSuffix("/—") == false, "The first link knows its pack")
            r.rest()
            r.now += 20 * 60
            r.set(.odometer, odometer(demoTicks + ticks(miles: 2, setup: r.s.prefs.setup)))
            r.set(.battery, [62])
            r.open()
            r.discover()
            r.respond(except: [.packID])
            let unknown = r.s.prefs.calibration?.chains[key]?.last.source.hasSuffix("/—") == true
            r.reply(.packID)
            r.advance(2)
            r.rest()
            let trips = r.s.prefs.calibration?.trips ?? []
                        precondition(!unknown && trips.count == 1 && trips[0].spent == 20, "unknown pack point: \(unknown), \(trips)")
        }
        run("passive M2: plugging in on the same link keeps the discharge before it") { r in
            r.verified()
            r.advance(5)
            var ticks = demoTicks
            for minute in 1...10 {
                ticks += Self.ticks(miles: 0.2, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(82 - 2 * minute)])
                r.advance(60)
            }
            r.set(.charging, [1])
            for minute in 1...10 {
                r.set(.battery, [UInt8(62 + minute)])
                r.advance(60)
            }
            r.set(.charging, [0])
            r.advance(40)
            r.rest()
            let store = r.s.prefs.calibration
            let trips = store?.trips ?? []
            let charge = store?.charges.last
            precondition(trips.count == 1 && trips[0].spent == 20 && charge?.from == 62 && charge?.to == 72, "\(trips)")
        }
        run("passive M3: a mode change on one link never trains the first mode with the other's miles") { r in
            r.verified()
            r.advance(5)
            var ticks = demoTicks
            @MainActor func ride(_ minutes: Int, mode: UInt8, battery: inout Int) {
                r.set(.mode, [mode])
                for _ in 0..<minutes {
                    ticks += Self.ticks(miles: 0.2, setup: r.s.prefs.setup)
                    battery -= 1
                    r.set(.odometer, odometer(ticks))
                    r.set(.battery, [UInt8(battery)])
                    r.advance(60)
                }
            }
            var battery = 82
            ride(2, mode: 2, battery: &battery)   // Expert
            ride(16, mode: 1, battery: &battery)  // Eco for most of the ride
            ride(2, mode: 2, battery: &battery)   // Expert again before leaving the app
            r.rest()
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.allSatisfy { $0.mode != 2 || $0.miles < 1 }, "Eco miles trained Expert: \(trips)")
            precondition(trips.contains { $0.mode == 1 && $0.miles > 2.5 }, "The Eco stretch trains Eco: \(trips)")
        }
        run("passive M1: a late pack ID for another pack starts a new stretch and keeps no trip") { r in
            addPackID(r, [0x11, 0x22, 0x33, 0x44])
            r.verified()
            r.advance(5)
            let key = r.peer.identifier.uuidString
            r.rest()
            r.now += 20 * 60
            r.set(.odometer, odometer(demoTicks + ticks(miles: 2, setup: r.s.prefs.setup)))
            r.set(.battery, [62])
            r.set(.packID, [0x55, 0x66, 0x77, 0x88])
            r.open()
            r.discover()
            r.respond(except: [.packID])
            precondition(r.s.prefs.calibration?.chains[key]?.last.battery == 82, "No point while the pack ID is pending")
            r.reply(.packID)
            r.advance(2)
            let chain = r.s.prefs.calibration?.chains[key]
            precondition(chain?.last.battery == 62 && chain?.anchor == chain?.last && chain?.last.source.hasSuffix("/—") == false)
            precondition(r.s.prefs.calibration?.trips.isEmpty == true)
        }
        run("passive M1: a pack ID read that fails settles as unknown and still builds points") { r in
            addPackID(r, [0x11, 0x22, 0x33, 0x44])
            r.verified()
            r.advance(5)
            let key = r.peer.identifier.uuidString
            r.rest()
            r.now += 20 * 60
            r.set(.battery, [80])
            r.open()
            r.discover()
            r.respond(except: [.packID])
            precondition(r.s.prefs.calibration?.chains[key]?.last.battery == 82)
            r.reply(.packID, error: att(.unlikelyError))
            r.advance(2)
            let last = r.s.prefs.calibration?.chains[key]?.last
            precondition(last?.battery == 80 && last?.source.hasSuffix("/—") == true, "\(String(describing: last))")
        }
        run("passive S2: charging on a link whose controller changed teaches nothing") { r in
            r.verified()
            r.advance(5)
            let key = r.peer.identifier.uuidString
            r.rest()
            let before = r.s.prefs.calibration
            r.now += 20 * 60
            r.set(.firmware, Array("v2.7.1".utf8))
            r.set(.charging, [1])
            r.open()
            r.discover()
            r.respond()
            precondition(r.s.trust == .inspection, "\(r.s.trust)")
            for percent in 83...90 {
                r.set(.battery, [UInt8(percent)])
                r.advance(60)
            }
            r.rest()
            let after = r.s.prefs.calibration
            precondition(after?.chains[key] == before?.chains[key] && after?.charges.isEmpty == true, "\(String(describing: after?.charges))")
            precondition(after?.rate(for: key) == ChargeRate(), "Another controller's charging never trains the rate")
        }
        run("range N7: two minutes of unchanged board readings never refit the range model") { r in
            r.verified()
            r.advance(5)
            let first = r.s.rangeModel
            let fits = r.s.rangeFits
            let reads = r.peer.readTotal
            for _ in 0..<120 {
                r.advance(1)
                precondition(r.s.rangeModel == first)
            }
            precondition(r.peer.readTotal > reads + 40, "Readings kept arriving")
            precondition(r.s.rangeFits == fits, "\(r.s.rangeFits - fits) refits")
            r.set(.battery, [80])
            r.advance(40)
            precondition(r.s.rangeFits == fits, "A new charge isn't a model input")
        }
    }
}
