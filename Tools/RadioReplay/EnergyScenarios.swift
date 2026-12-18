import CoreBluetooth
import CoreLocation
import Foundation

/// Board range, the trip meter and mode learning on the real session. Every scenario still writes nothing.
extension Replay {
    /// Ride `miles` in the board's current mode over six minutes, spending `points`. The board notifies every 5 s.
    static func ride(_ r: Scenario, miles: Double, points: Int, ticks: inout UInt32, battery: inout Int) {
        let steps = 72, first = ticks
        for step in 1...steps {
            r.advance(5)
            ticks = first + Self.ticks(miles: miles * Double(step) / Double(steps), setup: r.s.prefs.setup)
            let now = battery - points * step / steps
            for (field, bytes) in [(Field.odometer, odometer(ticks)), (.battery, [UInt8(now)]), (.speed, [0x28, 0x0a])] {
                r.set(field, bytes)
                r.notify(field, bytes)
            }
        }
        battery -= points
    }

    static func finishRide(_ r: Scenario) {
        r.s.requestBoundary(.finish)
        r.respond()
        r.set(.speed, [0, 0])
        r.advance(5)
        precondition(r.s.active == nil)
    }

    /// A forecast that answers at once. Records what it was asked.
    final class FixedWeather: RideWeatherSource {
        var start: RideStartWeather?
        var trip: Double?
        var starts: [Bool] = []
        /// The ride's own fixes each lookup was given. Nil for Core Location's cached fix.
        var fixes: [CLLocation?] = []
        init(start: RideStartWeather? = nil, trip: Double? = nil) { self.start = start; self.trip = trip }
        func start(at now: Date, fetch: Bool, from fix: CLLocation?, found: @escaping @MainActor (RideStartWeather?) -> Void) {
            starts.append(fetch)
            fixes.append(fix)
            found(start)
        }
        func temperature(from start: Date, to end: Date, at now: Date, found: @escaping @MainActor (Double?) -> Void) {
            found(trip)
        }
    }

    static func energy() {
        run("energy: a Watch start in the background keeps the weather it started in") { r in
            let weather = FixedWeather(start: RideStartWeather(celsius: 2))
            r.s.weather = weather
            r.verified()
            r.rest()
            precondition(r.s.startRideFromWatch() == .connecting)
            r.discover()
            r.respond()
            precondition(r.s.active?.celsius == 2 && weather.starts == [true], "\(String(describing: r.s.active?.celsius))")
            r.s.noteTemperature(15, ride: r.s.active!.id)
            precondition(r.s.active?.celsius == 2, "Kept once")
        }
        run("energy: a ride started on the board keeps its weather and Board's note") { r in
            let rain = RideWeatherNote(text: "Rain likely within the hour.", symbol: "cloud.rain.fill")
            r.s.weather = FixedWeather(start: RideStartWeather(celsius: 6, note: rain))
            r.riding()
            let ride = r.s.active!.id
            precondition(r.s.active?.celsius == 6 && r.s.startNote == StartNote(ride: ride, note: rain))
            finishRide(r)
            precondition(r.s.prefs.rides.first?.celsius == 6)
            r.s.startWeatherFound(RideStartWeather(celsius: -3), ride: ride)
            precondition(r.s.prefs.rides.first?.celsius == 6, "A late answer for a finished ride changes nothing")
        }
        run("energy: a passive trip keeps the temperature of a forecast Coast already has") { r in
            r.s.weather = FixedWeather(trip: 1)
            r.verified()
            r.advance(5)
            var ticks = demoTicks
            for minute in 1...20 {
                ticks += Self.ticks(miles: 0.15, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.set(.battery, [UInt8(82 - minute)])
                r.advance(60)
            }
            r.rest()
            let trips = r.s.prefs.calibration?.trips ?? []
            precondition(trips.count == 1 && trips[0].celsius == 1, "\(trips)")
            precondition(RangeModel.samples([], trips: trips).first?.celsius == 1)
            r.s.noteTemperature(9, trip: trips[0])
            precondition(r.s.prefs.calibration?.trips.first?.celsius == 1, "Only once")
        }
        run("energy: a hand-set range keeps its mode when the board switches to Hyper") { r in
            r.set(.modeCount, [5]) // Simulate a controller with Pro and Hyper.
            r.verified()
            r.advance(5)
            precondition(r.s.lastMode == 2 && r.s.rangeModel.modeCount == 5)
            r.s.prefs.choose(ChosenRange(miles: 9, mode: 2))
            let hyper = r.s.rangeModel.rates[4].miles
            precondition(abs(r.s.rangeModel.rates[2].miles - 9) < 0.01 && hyper < 9)
            r.set(.mode, [4])
            r.advance(40)
            precondition(r.s.lastMode == 4, "\(String(describing: r.s.lastMode))")
            let rates = r.s.rangeModel.rates
            precondition(abs(rates[2].miles - 9) < 0.01 && abs(rates[4].miles - hyper) < 0.01,
                         "Expert \(rates[2].miles), Hyper \(rates[4].miles)")
        }
        run("energy: an explicit 7 is honoured, not read as automatic") { r in
            r.verified()
            r.advance(5)
            let automatic = r.s.rangeModel.rates[2].miles
            r.s.prefs.choose(ChosenRange(miles: 7, mode: 2))
            precondition(abs(automatic - 7) > 1 && abs(r.s.rangeModel.rates[2].miles - 7) < 0.01, "\(automatic)")
            r.s.prefs.choose(nil)
            precondition(abs(r.s.rangeModel.rates[2].miles - automatic) < 0.01)
        }
        run("energy: the trip meter reads true miles on 85 mm wheels and the odometer stays stock") { r in
            r.s.prefs.parts = Parts(mm: 85, teeth: 68)
            precondition(abs(r.s.prefs.setup.factor - 0.875) < 1e-9)
            r.verified()
            r.advance(5)
            r.s.requestBoundary(.restartTrip)
            r.respond()
            let start = r.s.currentMileage?.total ?? 0
            precondition(r.s.currentMileage?.shownTrip(on: r.s.prefs.setup)?.miles == 0)
            var ticks = demoTicks
            for _ in 1...12 {
                ticks += Self.ticks(miles: 2.0 / 12, setup: r.s.prefs.setup)
                r.set(.odometer, odometer(ticks))
                r.advance(60)
            }
            let reading = r.s.currentMileage
            let trip = reading?.shownTrip(on: r.s.prefs.setup)
            precondition(abs((trip?.miles ?? 0) - 2) < 0.01 && trip?.stock == false, "\(String(describing: trip))")
            precondition(abs((reading?.total ?? 0) - start - 2.2857) < 0.01, "Odometer moved \((reading?.total ?? 0) - start)")
            var tuned = r.s.prefs.setup
            tuned.calibration = 1.01
            r.s.prefs.setup = tuned
            let sharper = r.s.currentMileage?.shownTrip(on: r.s.prefs.setup)
            precondition(abs((sharper?.miles ?? 0) - 2.02) < 0.01, "A calibration tweak keeps the trip: \(String(describing: sharper))")
            r.s.prefs.parts = Parts(mm: 105, teeth: 68)
            precondition(r.s.currentMileage?.shownTrip(on: r.s.prefs.setup) == nil, "New wheels: reset the trip")
        }
        run("energy: a trip meter saved before wheels were kept survives a calibration tweak after its next save") { r in
            r.verified()
            r.advance(5)
            r.s.requestBoundary(.restartTrip)
            r.respond()
            r.rest()
            // As an earlier build saved it: the factor without the wheels and pulley.
            let key = r.s.savedID!.uuidString
            var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(r.s.prefs.mileage![key]!)) as! [String: Any]
            json.removeValue(forKey: "originSetup")
            r.s.prefs.mileage![key] = try! JSONDecoder().decode(Mileage.self, from: JSONSerialization.data(withJSONObject: json))
            precondition(r.s.prefs.mileage![key]!.originSetup == nil && r.s.prefs.mileage![key]!.originFactor != nil)
            r.now += 20 * 60
            r.set(.odometer, odometer(demoTicks + Self.ticks(miles: 2, setup: r.s.prefs.setup)))
            r.open()
            r.discover()
            r.respond()
            let saved = r.s.prefs.mileage![key]!
            precondition(saved.originSetup?.sameParts(as: r.s.prefs.setup) == true, "Filled in on the next save: \(saved)")
            var tuned = r.s.prefs.setup
            tuned.calibration = 1.01
            r.s.prefs.setup = tuned
            let trip = r.s.prefs.mileage![key]!.shownTrip(on: r.s.prefs.setup)
            precondition(abs((trip?.miles ?? 0) - 2.02) < 0.01 && trip?.stock == false, "\(String(describing: trip))")
            r.s.prefs.parts = Parts(mm: 85, teeth: 68)
            precondition(r.s.prefs.mileage![key]!.shownTrip(on: r.s.prefs.setup) == nil, "New wheels still reset it")
        }
        run("energy: away from the board, Board shows the range from the last reading") { r in
            r.verified()
            r.advance(5)
            precondition(r.s.shownRange?.live == true)
            r.rest()
            r.s.disconnect()
            precondition(!r.s.connected)
            let last = r.s.lastReading!
            let away = r.s.shownRange
            let expected = r.s.rangeModel.range(mode: last.mode ?? 2, charge: last.battery, reserve: r.s.prefs.reserve)
            precondition(away?.live == false && away?.estimate == expected && expected != nil, "\(String(describing: away))")
        }
        run("energy: a ride that switches from Expert to Hyper teaches both modes") { r in
            r.set(.modeCount, [5])
            r.riding()
            var ticks = demoTicks, battery = 82
            ride(r, miles: 1, points: 12, ticks: &ticks, battery: &battery)
            r.set(.mode, [4])
            r.notify(.mode, [4])
            ride(r, miles: 1, points: 16, ticks: &ticks, battery: &battery)
            finishRide(r)
            let saved = r.s.prefs.rides.first!
            precondition(saved.clean && !saved.interrupted && saved.segments?.map(\.mode) == [2, 4], "\(saved)")
            let rates = r.s.rangeModel.rates
            precondition(rates[2].origin == .rides(1) && rates[4].origin == .rides(1), "\(rates.map(\.origin))")
            precondition(rates[4].miles < rates[2].miles)
        }
        run("energy: a controller sending an impossible mode mid-ride teaches nothing") { r in
            r.riding()
            var ticks = demoTicks, battery = 82
            ride(r, miles: 1, points: 12, ticks: &ticks, battery: &battery)
            r.set(.mode, [7])
            r.notify(.mode, [7])
            r.notify(.battery, [140])
            ride(r, miles: 1, points: 12, ticks: &ticks, battery: &battery)
            finishRide(r)
            let saved = r.s.prefs.rides.first!
            precondition(!saved.clean && saved.segments == nil && !saved.eligible, "\(saved)")
            precondition(r.s.rangeModel.rates.allSatisfy { $0.origin != .rides(1) })
        }
    }
}
