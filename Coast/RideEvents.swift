import Foundation

/// Calibrated speed at a moment, from the board or (without board readings) GPS.
struct SpeedPoint: Equatable, Sendable {
    let time: Date
    let mph: Double
}

enum RideEventKind: String, Sendable, CaseIterable {
    case hardStart, hardBrake, topSpeed, stop

    var label: String {
        switch self {
        case .hardStart: "Hard start"
        case .hardBrake: "Hard brake"
        case .topSpeed: "Top speed"
        case .stop: "Stop"
        }
    }

    var symbol: String {
        switch self {
        case .hardStart: "bolt.fill"
        case .hardBrake: "exclamationmark"
        case .topSpeed: "hare.fill"
        case .stop: "pause.fill"
        }
    }
}

struct RideEvent: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: RideEventKind
    let start: Date
    let end: Date
    let fromMPH: Double
    let toMPH: Double
    /// mph/s for starts and brakes, top mph for a burst, seconds for a stop.
    let peak: Double
}

struct SpeedBand: Identifiable, Equatable, Sendable {
    let lower: Double
    let upper: Double?
    let seconds: Double
    var id: Double { lower }
}

/// Riding behaviour from a speed timeline. Thresholds use hysteresis and a minimum
/// duration, and a three-point median removes single noisy readings.
struct RideBehavior: Sendable {
    enum Source: String, Sendable { case board, gps }

    static let maximumGap = 3.0
    static let startEnter = 3.5, startExit = 2.0      // mph/s
    static let brakeEnter = 4.5, brakeExit = 2.5      // mph/s
    static let minimumEventSeconds = 0.8
    static let minimumEventChange = 3.0               // mph
    static let burstFraction = 0.9, burstFloor = 12.0, burstSeconds = 2.0
    static let movingMPH = 3.0, stoppedMPH = 1.0, stopSeconds = 5.0

    let source: Source
    let events: [RideEvent]
    let idleSeconds: Double
    let bands: [SpeedBand]

    func count(_ kind: RideEventKind) -> Int { events.filter { $0.kind == kind }.count }

    var summary: String {
        let parts: [(RideEventKind, String, String)] = [
            (.hardBrake, "hard brake", "hard brakes"), (.hardStart, "hard start", "hard starts"), (.stop, "stop", "stops"),
        ]
        let text = parts.map { kind, one, many in
            let n = count(kind)
            return "\(n) \(n == 1 ? one : many)"
        }
        return text.joined(separator: " · ")
    }

    /// Board speed when there are enough readings, otherwise GPS speed.
    static func timeline(log: RideLog?, factor: Double) -> ([SpeedPoint], Source)? {
        let board = (log?.board ?? []).compactMap { sample in
            sample.stockMPH.map { SpeedPoint(time: sample.time, mph: abs($0) * factor) }
        }
        if board.count >= 10 { return (board, .board) }
        let gps = (log?.gps ?? []).map { SpeedPoint(time: $0.time, mph: $0.speed * RideAnalysis.mphPerMetersPerSecond) }
        if gps.count >= 10 { return (gps, .gps) }
        return nil
    }

    init(_ raw: [SpeedPoint], source: Source, bandEdges: [Double]) {
        self.source = source
        let runs = Self.runs(raw.sorted { $0.time < $1.time })
        var events: [RideEvent] = []
        var idle = 0.0
        var bandSeconds = [Double](repeating: 0, count: bandEdges.count + 2)
        let peak = runs.flatMap { $0 }.map(\.mph).max() ?? 0
        let burstLevel = max(Self.burstFloor, peak * Self.burstFraction)

        for run in runs where run.count >= 2 {
            for i in 1..<run.count {
                let dt = run[i].time.timeIntervalSince(run[i - 1].time)
                let a = run[i - 1].mph, b = run[i].mph
                if a < Self.stoppedMPH && b < Self.stoppedMPH { idle += dt }
                let mean = (a + b) / 2
                let band = mean < Self.stoppedMPH ? 0 : 1 + (bandEdges.firstIndex { mean < $0 } ?? bandEdges.count)
                bandSeconds[band] += dt
            }
            events += Self.accelerations(run, kind: .hardStart, enter: Self.startEnter, exit: Self.startExit)
            events += Self.accelerations(run, kind: .hardBrake, enter: Self.brakeEnter, exit: Self.brakeExit)
            events += Self.bursts(run, level: burstLevel)
            events += Self.stops(run)
        }
        self.events = events.sorted { $0.start < $1.start }.enumerated().map { index, event in
            RideEvent(id: index, kind: event.kind, start: event.start, end: event.end,
                      fromMPH: event.fromMPH, toMPH: event.toMPH, peak: event.peak)
        }
        idleSeconds = idle
        var bands = [SpeedBand(lower: 0, upper: Self.stoppedMPH, seconds: bandSeconds[0])]
        var lower = Self.stoppedMPH
        for (index, edge) in bandEdges.enumerated() {
            bands.append(SpeedBand(lower: lower, upper: edge, seconds: bandSeconds[index + 1]))
            lower = edge
        }
        bands.append(SpeedBand(lower: lower, upper: nil, seconds: bandSeconds[bandEdges.count + 1]))
        self.bands = bands
    }

    /// Splits at stale gaps and applies a three-point median within each run.
    static func runs(_ points: [SpeedPoint]) -> [[SpeedPoint]] {
        var runs: [[SpeedPoint]] = []
        var current: [SpeedPoint] = []
        for point in points {
            if let last = current.last, point.time.timeIntervalSince(last.time) > maximumGap || point.time <= last.time {
                if point.time <= last.time { continue }
                runs.append(current)
                current = []
            }
            current.append(point)
        }
        if !current.isEmpty { runs.append(current) }
        return runs.map { run in
            guard run.count >= 3 else { return run }
            return run.indices.map { i in
                guard i > 0, i < run.count - 1 else { return run[i] }
                let window = [run[i - 1].mph, run[i].mph, run[i + 1].mph].sorted()
                return SpeedPoint(time: run[i].time, mph: window[1])
            }
        }
    }

    private static func accelerations(_ run: [SpeedPoint], kind: RideEventKind, enter: Double, exit: Double) -> [RideEvent] {
        let sign = kind == .hardStart ? 1.0 : -1.0
        var events: [RideEvent] = []
        var startIndex: Int?
        var strongest = 0.0
        func close(at end: Int) {
            guard let s = startIndex else { return }
            let duration = run[end].time.timeIntervalSince(run[s].time)
            let change = (run[end].mph - run[s].mph) * sign
            if duration >= minimumEventSeconds && change >= minimumEventChange {
                events.append(RideEvent(id: 0, kind: kind, start: run[s].time, end: run[end].time,
                                        fromMPH: run[s].mph, toMPH: run[end].mph, peak: strongest))
            }
            startIndex = nil
            strongest = 0
        }
        for i in 1..<run.count {
            let dt = run[i].time.timeIntervalSince(run[i - 1].time)
            guard dt > 0 else { continue }
            let rate = (run[i].mph - run[i - 1].mph) / dt * sign
            if startIndex == nil {
                if rate >= enter { startIndex = i - 1; strongest = rate }
            } else if rate >= exit {
                strongest = max(strongest, rate)
            } else {
                close(at: i - 1)
            }
        }
        close(at: run.count - 1)
        return events
    }

    private static func bursts(_ run: [SpeedPoint], level: Double) -> [RideEvent] {
        var events: [RideEvent] = []
        var start: Int?
        var top = 0.0
        func close(at end: Int) {
            guard let s = start else { return }
            if run[end].time.timeIntervalSince(run[s].time) >= burstSeconds {
                events.append(RideEvent(id: 0, kind: .topSpeed, start: run[s].time, end: run[end].time,
                                        fromMPH: run[s].mph, toMPH: run[end].mph, peak: top))
            }
            start = nil
            top = 0
        }
        for i in run.indices {
            let v = run[i].mph
            if start == nil { if v >= level { start = i; top = v } }
            else if v >= level - 1 { top = max(top, v) }
            else { close(at: i - 1) }
        }
        close(at: run.count - 1)
        return events
    }

    private static func stops(_ run: [SpeedPoint]) -> [RideEvent] {
        var events: [RideEvent] = []
        var moving = false
        var stillSince: Int?
        var counted = false
        for i in run.indices {
            let v = run[i].mph
            if v >= movingMPH {
                moving = true
                stillSince = nil
                counted = false
            } else if v < stoppedMPH, moving {
                if stillSince == nil { stillSince = i }
                if let s = stillSince, !counted, run[i].time.timeIntervalSince(run[s].time) >= stopSeconds {
                    counted = true
                    moving = false
                    var end = i
                    while end + 1 < run.count && run[end + 1].mph < movingMPH { end += 1 }
                    events.append(RideEvent(id: 0, kind: .stop, start: run[s].time, end: run[end].time,
                                            fromMPH: run[s].mph, toMPH: run[end].mph,
                                            peak: run[end].time.timeIntervalSince(run[s].time)))
                }
            }
        }
        return events
    }
}
