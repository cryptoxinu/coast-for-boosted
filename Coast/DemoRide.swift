import Foundation

/// Made-up telemetry for demo rides, so the ride screen can be explored without a board or GPS.
/// Deterministic per ride day. Never written to disk.
enum DemoRoute {
    /// GPS in the demo reads this much faster than the board, to show a calibration suggestion.
    static let gpsRatio = 1.06

    private struct Profile {
        let start: Date
        let speeds: [Double]        // calibrated mph, one per second
        let battery: [Int]
        let noise: [Double]
    }

    private static func profile(for ride: Ride) -> Profile {
        var random = SeededRandom(seed: UInt64(abs(Int(ride.start.timeIntervalSince1970 / 86400))) &+ 7)
        let seconds = max(240, Int(ride.duration))
        // Two stops with a hard brake in and a hard start out, one burst of speed.
        let stops = [Int(Double(seconds) * 0.3), Int(Double(seconds) * 0.62)]
        let burst = Int(Double(seconds) * 0.8)
        // Cruise so the distance matches the ride's board miles, allowing for stops.
        let average = max(6, ride.miles * 3600 / Double(seconds))
        let cruise = average * 1.12
        var speeds: [Double] = []
        var v = 0.0
        for t in 0..<seconds {
            let phase = Double(t) / Double(seconds)
            var target = cruise + cruise * 0.2 * sin(phase * .pi * 6)
            var rise = 1.4, fall = 2.0
            for stop in stops {
                if (stop - 2..<stop + 10).contains(t) { target = 0; fall = 6.5 }
                if (stop + 10..<stop + 14).contains(t) { rise = 5.5 }
            }
            if (burst..<burst + 7).contains(t) { target = max(13, cruise * 1.6); rise = 2.2 }
            if t >= seconds - 4 { target = 0 }
            v = target > v ? min(target, v + rise) : max(target, v - fall)
            speeds.append(v)
        }
        let total = speeds.reduce(0, +)
        let drop = max(1, ride.initial - ride.remaining)
        var used = 0.0, battery: [Int] = []
        for (t, speed) in speeds.enumerated() {
            let climb = max(0, cos(Double(t) / Double(seconds) * .pi * 3))
            used += speed * (1 + climb) / (total * 1.5) * Double(drop)
            battery.append(max(ride.remaining, ride.initial - Int(used)))
        }
        return Profile(start: ride.start, speeds: speeds, battery: battery,
                       noise: speeds.map { _ in random.next() - 0.5 })
    }

    static func make(for ride: Ride) -> RideRoute {
        let profile = profile(for: ride)
        var latitude = 37.7694, longitude = -122.4862
        var heading = 80.0
        var sampler = RouteSampler()
        let count = profile.speeds.count
        for (t, mph) in profile.speeds.enumerated() {
            let phase = Double(t) / Double(count)
            let altitude = 40 + 22 * sin(phase * .pi * 3) + 6 * sin(phase * .pi * 11)
            sampler.consider(RoutePoint(
                time: profile.start.addingTimeInterval(Double(t)), latitude: latitude, longitude: longitude,
                altitude: altitude, verticalAccuracy: 4, horizontalAccuracy: 5,
                gpsSpeed: mph * gpsRatio / RideAnalysis.mphPerMetersPerSecond, battery: profile.battery[t],
                boardMPH: mph, power: nil, mode: ride.mode))
            heading += 360 / Double(count) + profile.noise[t] * 4
            let meters = mph * gpsRatio / RideAnalysis.mphPerMetersPerSecond
            let radians = heading * .pi / 180
            latitude += meters * cos(radians) / 111_320
            longitude += meters * sin(radians) / (111_320 * cos(latitude * .pi / 180))
        }
        return RideRoute(rideID: ride.id, start: ride.start, points: sampler.kept, finished: true, interrupted: false)
    }

    static func log(for ride: Ride) -> RideLog {
        let profile = profile(for: ride)
        var log = RideLog(rideID: ride.id, start: ride.start, finished: true)
        var heading = 80.0
        for (t, mph) in profile.speeds.enumerated() {
            let time = profile.start.addingTimeInterval(Double(t))
            // One noisy reading mid-ride shows the filter ignoring single spikes.
            let spike = t == profile.speeds.count / 2 ? 9.0 : 0
            log.board.append(BoardSample(time: time, stockMPH: (mph + spike) / ride.setup.factor,
                                         battery: profile.battery[t], mode: ride.mode, charging: false, power: nil))
            heading += 360 / Double(profile.speeds.count) + profile.noise[t] * 4
            log.gps.append(GPSSpeedSample(
                time: time.addingTimeInterval(0.3),
                speed: (mph * gpsRatio + profile.noise[t] * 0.2) / RideAnalysis.mphPerMetersPerSecond,
                speedAccuracy: 0.3, horizontalAccuracy: 5,
                course: (heading + 360).truncatingRemainder(dividingBy: 360), courseAccuracy: 5))
        }
        return log
    }

    /// A Watch heart rate that follows effort with a lag, with an adrenaline rise after the
    /// burst of speed, recorded the way the Watch records it.
    static func heartRate(for ride: Ride) -> HeartRateTrace? {
        let profile = profile(for: ride)
        let count = profile.speeds.count
        let burst = Int(Double(count) * 0.8)
        var recorder = HeartRateRecorder(start: profile.start)
        var bpm = 96.0
        for (t, mph) in profile.speeds.enumerated() {
            var target = 92 + mph * 2.4
            if (burst..<burst + 40).contains(t) { target += 24 }
            // Heart rate settles over about 15 seconds.
            bpm += (target - bpm) / 15
            recorder.add(bpm + profile.noise[t] * 3, at: profile.start.addingTimeInterval(Double(t)))
        }
        return recorder.trace
    }
}

/// Deterministic values so each demo ride keeps the same shape.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9 : seed }
    mutating func next() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state % 10_000) / 10_000
    }
}
