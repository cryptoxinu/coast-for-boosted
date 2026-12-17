import CoreLocation
import Foundation

/// Usable Boosted pack energy, from published pack ratings and cell specifications.
/// SR (12S1P, Mini S): 99 Wh published, 2.5 Ah × 39.6 V. XR (13S2P, Mini X, Plus, Stealth):
/// 199 Wh published but 4.002 Ah × 46.8 V ≈ 187 Wh, so Coast uses about 190 Wh.
/// An unreported pack is the one the model shipped with, and XR for V2, which sold with either.
enum PackCapacity {
    static let standardRange = 99.0
    static let extendedRange = 190.0
    /// Percent readings move in 1% steps, so energy is shown only from this much use.
    static let minimumPercent = 5

    /// `reported` is false when the pack size is assumed.
    static func wattHours(pack: Int?, model: BoardModel = .miniX) -> (wattHours: Double, reported: Bool) {
        switch pack {
        case 1: (standardRange, true)
        case 2: (extendedRange, true)
        default: (model.stockPack == 1 ? standardRange : extendedRange, false)
        }
    }
}

enum EnergyMethod: String, Equatable, Sendable {
    /// Weighted by the raw motor output over time.
    case power
    /// Each 1% drop spread over the distance travelled since the previous drop.
    case batterySteps
    /// Distance, with extra weight for climbing.
    case distance
}

/// A stretch of the route, about 1/250 of the ride and at least 100 m.
struct RouteSegment: Identifiable, Equatable, Sendable {
    let id: Int
    let coordinates: [CLLocationCoordinate2D]
    let startMeters: Double
    let meters: Double
    let seconds: Double
    let wattHours: Double?
    /// Relative energy per meter, available even when total energy isn't.
    let intensity: Double
    let elevationChange: Double?
    let altitude: Double?
    /// Board readings were missing for part of this stretch, so it gets no energy.
    let boardGap: Bool
    /// Mean Watch heart rate over this stretch, when there was any.
    var heartRate: Double?

    var mph: Double? { seconds > 0 && meters > 0 ? meters / seconds * RideAnalysis.mphPerMetersPerSecond : nil }
    var whPerMile: Double? {
        guard let wattHours, meters >= 20 else { return nil }
        return wattHours / (meters / RideAnalysis.metersPerMile)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.startMeters == rhs.startMeters && lhs.meters == rhs.meters &&
            lhs.wattHours == rhs.wattHours && lhs.intensity == rhs.intensity && lhs.boardGap == rhs.boardGap
    }
}

/// One chart sample, plotted against distance along the route.
struct TracePoint: Identifiable, Sendable {
    let id: Int
    let miles: Double
    let mph: Double?
    let battery: Int?
    let altitude: Double?
    let coordinate: CLLocationCoordinate2D
}

struct RideAnalysis: Sendable {
    static let metersPerMile = 1609.344
    static let mphPerMetersPerSecond = 3600 / 1609.344
    /// Equivalent flat meters per meter climbed: 1 / effective rolling-and-air resistance (≈0.02).
    static let climbWeight = 50.0
    static let maximumIntervalSeconds = 30.0
    static let movingMetersPerSecond = 0.8

    let boardMiles: Double
    let gpsMiles: Double?
    let duration: Double
    let movingTime: Double?
    let averageMPH: Double?
    let movingMPH: Double?
    let maxMPH: Double?
    let batteryUsed: Int?
    let packWattHours: Double
    let packReported: Bool
    let energyWh: Double?
    let whPerMile: Double?
    let elevationGain: Double?
    let elevationLoss: Double?
    let method: EnergyMethod?
    let segments: [RouteSegment]
    let trace: [TracePoint]
    let partialRoute: Bool
    let behavior: RideBehavior?
    /// Seconds in each reported ride mode slot.
    let modeSeconds: [Int: Double]
    let chargingSeen: Bool
    let remainingPercent: Int
    let gpsCheck: GPSCheck?
    /// Up to two high-drain and two efficient stretches. Computed once.
    let stretches: [Stretch]
    let gradeEnergy: [GradeEnergy]
    /// Watch heart rate lined up with the route. Nil without usable readings.
    let heart: RideHeartRate?
    private let routeTimes: [Date]
    private let routeCoordinates: [CLLocationCoordinate2D]

    var hasRoute: Bool { !segments.isEmpty }

    /// Imperial speed bands in mph; metric bands are 8/16/24/32 km/h.
    static func bandEdges(metric: Bool) -> [Double] {
        metric ? [8, 16, 24, 32].map { $0 / 1.609344 } : [5, 10, 15, 20]
    }

    /// `heartRate` comes from the ride's heart rate file, when it has one.
    init(ride: Ride, route: RideRoute?, log: RideLog? = nil, heartRate: HeartRateTrace? = nil,
         bandEdges: [Double] = RideAnalysis.bandEdges(metric: false)) {
        remainingPercent = ride.remaining
        gpsCheck = ride.gpsCheck
        behavior = RideBehavior.timeline(log: log, factor: ride.setup.factor)
            .map { RideBehavior($0.0, source: $0.1, bandEdges: bandEdges) }
        let modes = Self.modes(log)
        modeSeconds = modes.seconds
        chargingSeen = modes.charging
        routeTimes = route?.points.map(\.time) ?? []
        routeCoordinates = route?.points.map(\.coordinate) ?? []
        boardMiles = ride.miles
        duration = ride.duration
        averageMPH = ride.duration > 0 && ride.miles > 0 ? ride.miles * 3600 / ride.duration : nil
        batteryUsed = ride.spent >= 0 ? ride.spent : nil
        let pack = PackCapacity.wattHours(pack: ride.pack, model: ride.setup.model)
        packWattHours = pack.wattHours
        packReported = pack.reported
        let energy = ride.spent >= PackCapacity.minimumPercent ? Double(ride.spent) / 100 * packWattHours : nil
        energyWh = energy
        partialRoute = route?.partial ?? false

        let points = route?.points ?? []
        guard points.count >= 2 else {
            gpsMiles = ride.gpsMiles
            movingTime = nil
            movingMPH = nil
            maxMPH = ride.peak > 0 ? ride.peak : nil
            elevationGain = nil
            elevationLoss = nil
            method = nil
            segments = []
            trace = []
            stretches = []
            gradeEnergy = []
            heart = RideHeartRate(trace: heartRate, rideStart: ride.start, route: [], along: [])
            whPerMile = Self.efficiency(energy, boardMiles: ride.miles, gpsMiles: ride.gpsMiles)
            return
        }

        let altitudes = Self.smoothedAltitudes(points)
        let n = points.count
        var meters = [Double](repeating: 0, count: n)
        var seconds = [Double](repeating: 0, count: n)
        var along = [Double](repeating: 0, count: n)
        var moving = 0.0, movingMeters = 0.0
        for i in 1..<n {
            meters[i] = points[i].meters(to: points[i - 1])
            seconds[i] = max(0, points[i].time.timeIntervalSince(points[i - 1].time))
            along[i] = along[i - 1] + meters[i]
            if seconds[i] > 0, seconds[i] <= Self.maximumIntervalSeconds,
               meters[i] / seconds[i] >= Self.movingMetersPerSecond {
                moving += seconds[i]
                movingMeters += meters[i]
            }
        }
        let routeMiles = along[n - 1] / Self.metersPerMile
        let gps = ride.gpsMiles ?? routeMiles
        gpsMiles = gps
        movingTime = moving
        movingMPH = moving > 0 ? movingMeters / moving * Self.mphPerMetersPerSecond : nil
        let gpsPeak = points.compactMap(\.gpsSpeed).max().map { $0 * Self.mphPerMetersPerSecond }
        maxMPH = ride.peak > 0 ? ride.peak : gpsPeak
        let climb = Self.climb(altitudes)
        elevationGain = climb.0
        elevationLoss = climb.1
        whPerMile = Self.efficiency(energy, boardMiles: ride.miles, gpsMiles: gps)

        let (weights, chosen) = Self.weights(points, meters: meters, seconds: seconds, altitudes: altitudes)
        method = chosen
        let total = weights.reduce(0, +)
        segments = Self.segments(points, meters: meters, seconds: seconds, along: along, altitudes: altitudes,
                                 weights: weights, total: total, energy: energy, heartRate: heartRate)
        heart = RideHeartRate(trace: heartRate, rideStart: ride.start, route: points, along: along)
        trace = Self.trace(points, along: along, altitudes: altitudes)
        stretches = Self.stretches(segments)
        gradeEnergy = Self.gradeEnergy(segments)
    }

    private static func efficiency(_ energy: Double?, boardMiles: Double, gpsMiles: Double?) -> Double? {
        guard let energy else { return nil }
        if boardMiles >= 0.1 { return energy / boardMiles }
        if let gpsMiles, gpsMiles >= 0.1 { return energy / gpsMiles }
        return nil
    }

    // MARK: Attribution

    /// Per-interval weights (index i covers point i-1 → i; index 0 is unused).
    static func weights(_ points: [RoutePoint], meters: [Double], seconds: [Double],
                        altitudes: [Double?]) -> ([Double], EnergyMethod) {
        if let power = powerWeights(points, seconds: seconds) { return (power, .power) }
        if let steps = batteryStepWeights(points, meters: meters, seconds: seconds) { return (steps, .batterySteps) }
        return (distanceWeights(meters: meters, seconds: seconds, altitudes: altitudes), .distance)
    }

    static func powerWeights(_ points: [RoutePoint], seconds: [Double]) -> [Double]? {
        let covered = points.filter { $0.power != nil }.count
        guard covered * 5 >= points.count * 4 else { return nil }
        var weights = [Double](repeating: 0, count: points.count)
        for i in 1..<points.count {
            guard let a = points[i - 1].power, let b = points[i].power else { continue }
            let average = max(0, Double(a)) / 2 + max(0, Double(b)) / 2
            weights[i] = average * min(seconds[i], maximumIntervalSeconds)
        }
        return weights.reduce(0, +) > 0 ? weights : nil
    }

    /// A rise in charge (regen downhill or a noisy reading) never counts: only drops
    /// below the lowest charge so far add energy.
    static func batteryStepWeights(_ points: [RoutePoint], meters: [Double], seconds: [Double]) -> [Double]? {
        let covered = points.filter { $0.battery != nil }.count
        guard covered * 5 >= points.count * 4, var floor = points.first(where: { $0.battery != nil })?.battery
        else { return nil }
        var weights = [Double](repeating: 0, count: points.count)
        var lastDrop = 0
        var units = 0.0
        var spanMeters = 0.0
        for i in 1..<points.count {
            guard let charge = points[i].battery, charge < floor else { continue }
            let drop = Double(floor - charge)
            spread(drop, over: (lastDrop + 1)...i, meters: meters, seconds: seconds, into: &weights)
            units += drop
            spanMeters += meters[(lastDrop + 1)...i].reduce(0, +)
            floor = charge
            lastDrop = i
        }
        guard units >= 2 else { return nil }
        if lastDrop < points.count - 1 {
            // Less than 1% was used after the last drop, so cap that tail below one step.
            let tail = meters[(lastDrop + 1)...].reduce(0, +)
            let rate = spanMeters > 0 ? units / spanMeters : 0
            spread(min(0.99, tail * rate), over: (lastDrop + 1)...(points.count - 1),
                   meters: meters, seconds: seconds, into: &weights)
        }
        return weights
    }

    private static func spread(_ amount: Double, over range: ClosedRange<Int>, meters: [Double],
                               seconds: [Double], into weights: inout [Double]) {
        guard amount > 0 else { return }
        let distance = meters[range].reduce(0, +)
        let time = seconds[range].reduce(0, +)
        for j in range {
            if distance > 0 { weights[j] += amount * meters[j] / distance }
            else if time > 0 { weights[j] += amount * seconds[j] / time }
            else { weights[j] += amount / Double(range.count) }
        }
    }

    static func distanceWeights(meters: [Double], seconds: [Double], altitudes: [Double?]) -> [Double] {
        var weights = [Double](repeating: 0, count: meters.count)
        for i in 1..<meters.count {
            var weight = meters[i]
            if let a = altitudes[i - 1], let b = altitudes[i] { weight += climbWeight * (b - a) }
            weights[i] = max(0, weight)
        }
        if weights.reduce(0, +) <= 0 {
            for i in 1..<meters.count { weights[i] = max(seconds[i], 0) }
        }
        return weights
    }

    // MARK: Elevation

    /// Moving average over five usable altitudes. Points without a good altitude stay nil.
    static func smoothedAltitudes(_ points: [RoutePoint]) -> [Double?] {
        let usable = points.filter { $0.altitude != nil }.count
        guard usable * 2 >= points.count else { return Array(repeating: nil, count: points.count) }
        return points.indices.map { i in
            guard points[i].altitude != nil else { return nil }
            let window = points[max(0, i - 2)...min(points.count - 1, i + 2)].compactMap(\.altitude)
            return window.reduce(0, +) / Double(window.count)
        }
    }

    /// Gain and loss with a 2 m dead band, so GPS noise on flat ground doesn't add up.
    static func climb(_ altitudes: [Double?], deadBand: Double = 2) -> (Double?, Double?) {
        let values = altitudes.compactMap { $0 }
        guard var reference = values.first else { return (nil, nil) }
        var gain = 0.0, loss = 0.0
        for value in values.dropFirst() {
            if value - reference >= deadBand { gain += value - reference; reference = value }
            else if reference - value >= deadBand { loss += reference - value; reference = value }
        }
        return (gain, loss)
    }

    // MARK: Segments and charts

    static func segments(_ points: [RoutePoint], meters: [Double], seconds: [Double], along: [Double],
                         altitudes: [Double?], weights: [Double], total: Double, energy: Double?,
                         heartRate: HeartRateTrace? = nil) -> [RouteSegment] {
        let target = max(100, along[points.count - 1] / 250)
        var result: [RouteSegment] = []
        var start = 0
        var i = 1
        while i < points.count {
            let length = along[i] - along[start]
            if length >= target || i == points.count - 1 {
                let range = (start + 1)...i
                let gap = range.contains { boardGap(points, at: $0) }
                let distance = meters[range].reduce(0, +)
                let weight = weights[range].reduce(0, +)
                let heights = altitudes[start...i].compactMap { $0 }
                let change = altitudes[i].flatMap { end in altitudes[start].map { end - $0 } }
                result.append(RouteSegment(
                    id: result.count,
                    coordinates: points[start...i].map(\.coordinate),
                    startMeters: along[start], meters: distance,
                    seconds: seconds[range].reduce(0, +),
                    wattHours: gap ? nil : energy.map { total > 0 ? $0 * weight / total : 0 },
                    intensity: !gap && distance > 0 ? weight / distance : 0,
                    elevationChange: change,
                    altitude: heights.isEmpty ? nil : heights.reduce(0, +) / Double(heights.count),
                    boardGap: gap,
                    heartRate: heartRate?.average(from: points[start].time, to: points[i].time)))
                start = i
            }
            i += 1
        }
        return result
    }

    /// The interval ending at `index` had no board readings at either end (a Bluetooth gap).
    static func boardGap(_ points: [RoutePoint], at index: Int) -> Bool {
        func board(_ p: RoutePoint) -> Bool { p.battery != nil || p.boardMPH != nil }
        return !board(points[index - 1]) && !board(points[index])
    }

    var hasBoardGap: Bool { segments.contains(where: \.boardGap) }

    static func trace(_ points: [RoutePoint], along: [Double], altitudes: [Double?], limit: Int = 500) -> [TracePoint] {
        let stride = max(1, Int((Double(points.count) / Double(limit)).rounded(.up)))
        var indices = Array(Swift.stride(from: 0, to: points.count, by: stride))
        if indices.last != points.count - 1 { indices.append(points.count - 1) }
        return indices.map { i in
            let point = points[i]
            return TracePoint(id: i, miles: along[i] / metersPerMile,
                              mph: point.boardMPH ?? point.gpsSpeed.map { $0 * mphPerMetersPerSecond },
                              battery: point.battery, altitude: altitudes[i], coordinate: point.coordinate)
        }
    }

    /// The segment with the most energy per mile, ignoring very short ones.
    var hardestSegment: RouteSegment? {
        segments.filter { $0.meters >= 50 && !$0.boardGap }.max { $0.intensity < $1.intensity }
    }

    // MARK: Insights

    static func modes(_ log: RideLog?) -> (seconds: [Int: Double], charging: Bool) {
        let board = log?.board ?? []
        var seconds: [Int: Double] = [:]
        for i in board.indices.dropFirst() {
            let dt = board[i].time.timeIntervalSince(board[i - 1].time)
            guard dt > 0, dt <= RideBehavior.maximumGap, let mode = board[i - 1].mode else { continue }
            seconds[mode, default: 0] += dt
        }
        return (seconds, board.contains { $0.charging == true })
    }

    /// The route position at `time`, from the nearest fix within 15 s.
    func coordinate(at time: Date) -> CLLocationCoordinate2D? {
        routeIndex(at: time).map { routeCoordinates[$0] }
    }

    /// The index of the route point nearest `time`, within 15 s.
    private func routeIndex(at time: Date) -> Int? {
        guard !routeTimes.isEmpty else { return nil }
        var low = 0, high = routeTimes.count - 1
        while low < high {
            let mid = (low + high) / 2
            if routeTimes[mid] < time { low = mid + 1 } else { high = mid }
        }
        let candidates = [low - 1, low].filter { routeTimes.indices.contains($0) }
        guard let best = candidates.min(by: {
            abs(routeTimes[$0].timeIntervalSince(time)) < abs(routeTimes[$1].timeIntervalSince(time))
        }), abs(routeTimes[best].timeIntervalSince(time)) <= 15 else { return nil }
        return best
    }

    /// Distance along the route at `time`, for placing events on the charts. Found by time, not by
    /// nearest coordinate, so a return leg never lands on the outbound mile.
    func miles(at time: Date) -> Double? {
        guard let index = routeIndex(at: time) else { return nil }
        return trace.min { abs($0.id - index) < abs($1.id - index) }?.miles
    }

    var batteryPerMile: Double? {
        guard let used = batteryUsed, used > 0, boardMiles >= 0.1 else { return nil }
        return Double(used) / boardMiles
    }

    /// Range on a full charge and on the charge left, at this ride's efficiency.
    var projectedRange: (full: Double, left: Double)? {
        guard let whPerMile, whPerMile > 0 else { return nil }
        let full = packWattHours / whPerMile
        return (full, full * Double(remainingPercent) / 100)
    }

    struct Stretch: Identifiable, Equatable, Sendable {
        enum Kind: String, Sendable { case highDrain = "High drain", efficient = "Efficient" }
        let kind: Kind
        let startMeters: Double
        let meters: Double
        let intensity: Double
        let whPerMile: Double?
        let coordinate: CLLocationCoordinate2D
        var id: String { kind.rawValue + String(startMeters) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind == rhs.kind && lhs.startMeters == rhs.startMeters && lhs.meters == rhs.meters
        }
    }

    /// Up to two high-drain and two efficient stretches that don't overlap.
    /// Each covers at least 300 m or an eighth of the ride. Short rides have none.
    static func stretches(_ segments: [RouteSegment]) -> [Stretch] {
        let total = segments.reduce(0) { $0 + $1.meters }
        let window = max(300, total / 8)
        guard total >= window * 3, segments.count >= 4 else { return [] }
        var windows: [(start: Int, end: Int, meters: Double, weight: Double, wh: Double?)] = []
        for start in segments.indices {
            var meters = 0.0, weight = 0.0, wh: Double? = 0
            for end in start..<segments.count {
                if segments[end].boardGap { break }
                meters += segments[end].meters
                weight += segments[end].intensity * segments[end].meters
                wh = wh.flatMap { sum in segments[end].wattHours.map { sum + $0 } }
                if meters >= window { windows.append((start, end, meters, weight, wh)); break }
            }
        }
        guard !windows.isEmpty else { return [] }
        var taken: [ClosedRange<Int>] = []
        var result: [Stretch] = []
        func pick(_ kind: Stretch.Kind, _ ordered: [(start: Int, end: Int, meters: Double, weight: Double, wh: Double?)]) {
            var picked = 0
            for candidate in ordered where picked < 2 {
                let range = candidate.start...candidate.end
                guard !taken.contains(where: { $0.overlaps(range) }) else { continue }
                taken.append(range)
                picked += 1
                let middle = segments[(candidate.start + candidate.end) / 2]
                result.append(Stretch(
                    kind: kind, startMeters: segments[candidate.start].startMeters, meters: candidate.meters,
                    intensity: candidate.weight / candidate.meters,
                    whPerMile: candidate.wh.map { $0 / (candidate.meters / Self.metersPerMile) },
                    coordinate: middle.coordinates[middle.coordinates.count / 2]))
            }
        }
        let byIntensity = windows.sorted { $0.weight / $0.meters > $1.weight / $1.meters }
        pick(.highDrain, byIntensity)
        pick(.efficient, byIntensity.reversed())
        return result
    }

    struct GradeEnergy: Identifiable, Equatable, Sendable {
        enum Kind: String, CaseIterable, Sendable { case uphill = "Uphill", flat = "Flat", downhill = "Downhill" }
        let kind: Kind
        let miles: Double
        let whPerMile: Double
        var id: Kind { kind }
    }

    /// Energy per mile split by grade: above +2% is uphill, below −2% downhill.
    static func gradeEnergy(_ segments: [RouteSegment]) -> [GradeEnergy] {
        var miles: [GradeEnergy.Kind: Double] = [:], energy: [GradeEnergy.Kind: Double] = [:]
        for segment in segments where segment.meters >= 20 {
            guard let change = segment.elevationChange, let wh = segment.wattHours else { continue }
            let grade = change / segment.meters
            let kind: GradeEnergy.Kind = grade > 0.02 ? .uphill : (grade < -0.02 ? .downhill : .flat)
            miles[kind, default: 0] += segment.meters / Self.metersPerMile
            energy[kind, default: 0] += wh
        }
        let result = GradeEnergy.Kind.allCases.compactMap { kind -> GradeEnergy? in
            guard let distance = miles[kind], distance >= 0.05, let wh = energy[kind] else { return nil }
            return GradeEnergy(kind: kind, miles: distance, whPerMile: wh / distance)
        }
        return result.count >= 2 ? result : []
    }
}

enum RideInsights {
    /// Median Wh/mi of other completed rides with the same wheel and pulley. Nil under two rides.
    static func typicalWhPerMile(_ rides: [Ride], like ride: Ride) -> Double? {
        let values = rides.filter {
            $0.id != ride.id && $0.setup.sameParts(as: ride.setup) && !$0.interrupted && $0.spent >= PackCapacity.minimumPercent && $0.miles >= 0.5
        }.map { Double($0.spent) / 100 * PackCapacity.wattHours(pack: $0.pack, model: $0.setup.model).wattHours / $0.miles }.sorted()
        guard values.count >= 2 else { return nil }
        return GPSCalibration.median(values)
    }

    /// Positive when this ride used more energy per mile than usual.
    static func comparedToTypical(_ whPerMile: Double?, typical: Double?) -> Double? {
        guard let whPerMile, let typical, typical > 0 else { return nil }
        return whPerMile / typical - 1
    }
}
