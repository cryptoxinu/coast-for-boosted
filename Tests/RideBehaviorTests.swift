import XCTest
@testable import Coast

final class RideBehaviorTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let edges = RideAnalysis.bandEdges(metric: false)

    private func timeline(_ speeds: [Double], interval: Double = 1) -> [SpeedPoint] {
        speeds.enumerated().map { SpeedPoint(time: start.addingTimeInterval(Double($0.offset) * interval), mph: $0.element) }
    }

    private func behavior(_ speeds: [Double], interval: Double = 1) -> RideBehavior {
        RideBehavior(timeline(speeds, interval: interval), source: .board, bandEdges: edges)
    }

    func testHardBrakeNeedsRateDurationAndChange() throws {
        let b = behavior([12, 12, 12, 12, 6, 1, 0, 0, 0])
        XCTAssertEqual(b.count(.hardBrake), 1)
        let brake = try XCTUnwrap(b.events.first { $0.kind == .hardBrake })
        XCTAssertEqual(brake.fromMPH, 12)
        XCTAssertEqual(brake.toMPH, 1, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(brake.peak, RideBehavior.brakeEnter)
        XCTAssertEqual(behavior([12, 12, 10, 8, 6, 4, 2, 0, 0]).count(.hardBrake), 0, "2 mph/s is normal braking")
    }

    func testHardStartUsesHysteresis() {
        // 5 mph/s, then 2.5 mph/s keeps the event open (exit is 2 mph/s), then cruise.
        let b = behavior([0, 0, 5, 10, 12.5, 15, 15, 15, 15])
        XCTAssertEqual(b.count(.hardStart), 1)
        XCTAssertEqual(b.events.first { $0.kind == .hardStart }?.toMPH, 15)
        XCTAssertEqual(behavior([0, 0, 3, 6, 9, 12, 12, 12]).count(.hardStart), 0, "3 mph/s is below the threshold")
    }

    func testSingleNoisyReadingIsIgnored() {
        let b = behavior([12, 12, 12, 24, 12, 12, 12, 1, 12, 12])
        XCTAssertTrue(b.events.filter { $0.kind == .hardStart || $0.kind == .hardBrake }.isEmpty)
    }

    func testStaleGapSplitsTheTimeline() {
        // 15 mph, then a 10 s gap, then stopped. Not a hard brake.
        var points = timeline([15, 15, 15])
        points += [SpeedPoint(time: start.addingTimeInterval(12), mph: 0), SpeedPoint(time: start.addingTimeInterval(13), mph: 0)]
        let b = RideBehavior(points, source: .board, bandEdges: edges)
        XCTAssertEqual(b.count(.hardBrake), 0)
        XCTAssertEqual(RideBehavior.runs(points).count, 2)
        let total = b.bands.reduce(0) { $0 + $1.seconds }
        XCTAssertEqual(total, 3, accuracy: 0.001, "The gap isn't counted as time at any speed")
    }

    func testStopsIdleTimeAndBands() throws {
        // Ride at 8 mph, stop 10 s, ride at 18 mph.
        let speeds = Array(repeating: 8.0, count: 10) + Array(repeating: 0, count: 10) + Array(repeating: 18, count: 10)
        let b = behavior(speeds)
        XCTAssertEqual(b.count(.stop), 1)
        XCTAssertEqual(b.idleSeconds, 9, accuracy: 0.001)
        let total = b.bands.reduce(0) { $0 + $1.seconds }
        XCTAssertEqual(total, 29, accuracy: 0.001)
        XCTAssertEqual(b.bands.count, edges.count + 2)
        XCTAssertEqual(try XCTUnwrap(b.bands.first { $0.lower == 5 }).seconds, 10, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(b.bands.first { $0.lower == 15 }).seconds, 9, accuracy: 0.5)
        XCTAssertEqual(behavior(Array(repeating: 0, count: 20)).count(.stop), 0, "Never moved")
        XCTAssertEqual(behavior([8, 8, 8, 0, 0, 0, 8, 8]).count(.stop), 0, "Under 5 s")
    }

    func testTopSpeedBurst() throws {
        let speeds = Array(repeating: 12.0, count: 5) + [16, 19, 20, 20, 19.5, 14] + Array(repeating: 12.0, count: 5)
        let b = behavior(speeds)
        XCTAssertEqual(b.count(.topSpeed), 1)
        XCTAssertEqual(try XCTUnwrap(b.events.first { $0.kind == .topSpeed }).peak, 20)
        XCTAssertEqual(behavior(Array(repeating: 9.0, count: 20)).count(.topSpeed), 0, "Below 12 mph is never a burst")
    }

    func testSummaryIsShort() {
        let b = behavior([0, 0, 5, 10, 15, 15, 15, 15, 9, 3, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(b.summary, "1 hard brake · 1 hard start · 1 stop")
    }

    func testTimelinePrefersBoardAndFallsBackToGPS() throws {
        var log = RideLog(rideID: UUID(), start: start)
        for i in 0..<12 {
            log.gps.append(GPSSpeedSample(time: start.addingTimeInterval(Double(i)), speed: 4, speedAccuracy: 0.3, horizontalAccuracy: 5))
        }
        let gps = try XCTUnwrap(RideBehavior.timeline(log: log, factor: 1.3125))
        XCTAssertEqual(gps.1, .gps)
        XCTAssertEqual(gps.0.first?.mph ?? 0, 4 * RideAnalysis.mphPerMetersPerSecond, accuracy: 0.001)
        for i in 0..<12 {
            log.board.append(BoardSample(time: start.addingTimeInterval(Double(i)), stockMPH: -8, battery: 80))
        }
        let board = try XCTUnwrap(RideBehavior.timeline(log: log, factor: 1.3125))
        XCTAssertEqual(board.1, .board)
        XCTAssertEqual(board.0.first?.mph ?? 0, 10.5, accuracy: 0.001, "Calibrated and unsigned")
        XCTAssertNil(RideBehavior.timeline(log: nil, factor: 1))
    }
}
