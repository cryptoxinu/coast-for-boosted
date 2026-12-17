import XCTest
@testable import Coast

final class RideEnergyTests: XCTestCase {
    private typealias F = RouteFixture

    private func route(_ points: [RoutePoint], ride: Ride) -> RideRoute {
        RideRoute(rideID: ride.id, start: ride.start, points: points, finished: true)
    }

    private func weights(_ points: [RoutePoint]) -> ([Double], EnergyMethod) {
        var meters = [0.0], seconds = [0.0]
        for i in 1..<points.count {
            meters.append(points[i].meters(to: points[i - 1]))
            seconds.append(points[i].time.timeIntervalSince(points[i - 1].time))
        }
        return RideAnalysis.weights(points, meters: meters, seconds: seconds,
                                    altitudes: RideAnalysis.smoothedAltitudes(points))
    }

    func testPackCapacityAndTotalEnergy() {
        XCTAssertEqual(PackCapacity.wattHours(pack: 1).wattHours, 99)
        XCTAssertEqual(PackCapacity.wattHours(pack: 2).wattHours, 190)
        XCTAssertFalse(PackCapacity.wattHours(pack: nil).reported)
        let xr = RideAnalysis(ride: F.ride(initial: 80, remaining: 70, miles: 2), route: nil)
        XCTAssertEqual(try XCTUnwrap(xr.energyWh), 19, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(xr.whPerMile), 9.5, accuracy: 0.01)
        let sr = RideAnalysis(ride: F.ride(initial: 80, remaining: 70, pack: 1), route: nil)
        XCTAssertEqual(try XCTUnwrap(sr.energyWh), 9.9, accuracy: 0.0001)
        XCTAssertNil(RideAnalysis(ride: F.ride(initial: 80, remaining: 77), route: nil).energyWh, "Under 5% is too coarse")
        XCTAssertNil(RideAnalysis(ride: F.ride(initial: 70, remaining: 72), route: nil).energyWh, "Charge rose")
    }

    func testRideWithoutRouteKeepsBoardStats() {
        var ride = F.ride(seconds: 1200, miles: 3)
        ride.peak = 17
        let a = RideAnalysis(ride: ride, route: nil)
        XCTAssertFalse(a.hasRoute)
        XCTAssertNil(a.movingTime)
        XCTAssertNil(a.method)
        XCTAssertEqual(try XCTUnwrap(a.averageMPH), 9, accuracy: 0.05)
        XCTAssertEqual(a.maxMPH, 17)
        XCTAssertEqual(a.batteryUsed, 10)
        XCTAssertTrue(a.stretches.isEmpty)
        XCTAssertNil(a.coordinate(at: ride.start))
    }

    func testPowerWeightsIgnoreRegen() {
        let points = [F.point(0, at: 0, power: 0), F.point(50, at: 10, power: 100), F.point(100, at: 20, power: 300),
                      F.point(150, at: 30, power: -500), F.point(200, at: 40, power: -500)]
        let (w, method) = weights(points)
        XCTAssertEqual(method, .power)
        XCTAssertEqual(w[1], 500, accuracy: 0.001)     // (0 + 100) / 2 × 10 s
        XCTAssertEqual(w[2], 2000, accuracy: 0.001)
        XCTAssertEqual(w[3], 1500, accuracy: 0.001)    // negative counts as zero
        XCTAssertEqual(w[4], 0)
        XCTAssertTrue(w.allSatisfy { $0 >= 0 })
    }

    func testSparsePowerFallsBackToBatterySteps() {
        var points = (0..<10).map { F.point(Double($0) * 100, at: Double($0) * 20, battery: 80 - $0 / 3) }
        points[0].power = 50
        let (_, method) = weights(points)
        XCTAssertEqual(method, .batterySteps)
    }

    func testBatteryStepsSpreadEachDropOverItsDistance() {
        // Drop at point 2 after 300 m, then at point 4 after 100 m more.
        let points = [F.point(0, at: 0, battery: 80), F.point(100, at: 10, battery: 80), F.point(300, at: 20, battery: 79),
                      F.point(350, at: 30, battery: 79), F.point(400, at: 40, battery: 78)]
        let (w, method) = weights(points)
        XCTAssertEqual(method, .batterySteps)
        XCTAssertEqual(w[1], 1.0 / 3, accuracy: 0.01)
        XCTAssertEqual(w[2], 2.0 / 3, accuracy: 0.01)
        XCTAssertEqual(w[3] + w[4], 1, accuracy: 0.01)
        XCTAssertEqual(w.reduce(0, +), 2, accuracy: 0.01)
    }

    func testRegenRiseDoesNotCreateExtraOrNegativeEnergy() {
        let points = [F.point(0, at: 0, battery: 80), F.point(100, at: 10, battery: 79), F.point(200, at: 20, battery: 80),
                      F.point(300, at: 30, battery: 79), F.point(400, at: 40, battery: 78)]
        let (w, _) = weights(points)
        XCTAssertEqual(w.reduce(0, +), 2, accuracy: 0.01, "The recovered 1% is not counted twice")
        XCTAssertTrue(w.allSatisfy { $0 >= 0 })
        XCTAssertEqual(w[1], 1, accuracy: 0.0001)
        XCTAssertEqual(w[2] + w[3] + w[4], 1, accuracy: 0.0001, "The next real drop spreads over the regen stretch")
    }

    func testTailAfterLastDropStaysBelowOnePercent() {
        let points = [F.point(0, at: 0, battery: 80), F.point(100, at: 10, battery: 79), F.point(200, at: 20, battery: 78),
                      F.point(2200, at: 300, battery: 78)]
        let (w, _) = weights(points)
        XCTAssertLessThan(w[3], 1)
    }

    func testDistanceWeightsAddClimbAndNeverGoNegative() {
        let flat = (0..<12).map { F.point(Double($0) * 50, at: Double($0) * 10, battery: nil, altitude: 10) }
        var hill = flat
        for i in 6..<12 { hill[i].altitude = 10 + Double(i - 5) * 3 }
        let (w, method) = weights(hill)
        XCTAssertEqual(method, .distance)
        XCTAssertGreaterThan(w[8], w[2])
        var down = flat
        for i in 0..<12 { down[i].altitude = 100 - Double(i) * 10 }
        let (dw, _) = weights(down)
        XCTAssertTrue(dw.allSatisfy { $0 >= 0 })
        let still = (0..<4).map { F.point(0, at: Double($0) * 10, battery: nil) }
        let (sw, _) = weights(still)
        XCTAssertGreaterThan(sw.reduce(0, +), 0, "No movement falls back to time")
    }

    func testRouteStatsAndSegmentsAddUpToTotal() throws {
        let ride = F.ride(seconds: 400, initial: 80, remaining: 70, miles: 1)
        var points: [RoutePoint] = []
        for i in 0...30 { points.append(F.point(Double(i) * 50, at: Double(i) * 10, battery: 80 - i / 3, altitude: 10 + Double(i))) }
        // A 60 s stop at the end.
        points.append(F.point(1500, at: 360, battery: 70, altitude: 40))
        let a = RideAnalysis(ride: ride, route: route(points, ride: ride))
        XCTAssertEqual(a.method, .batterySteps)
        XCTAssertEqual(try XCTUnwrap(a.gpsMiles), 1500 / RideAnalysis.metersPerMile, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(a.movingTime), 300, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(a.movingMPH), 5 * RideAnalysis.mphPerMetersPerSecond, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(a.elevationGain), 30, accuracy: 4)
        XCTAssertEqual(try XCTUnwrap(a.elevationLoss), 0, accuracy: 0.01)
        let energy = try XCTUnwrap(a.energyWh)
        XCTAssertEqual(a.segments.compactMap(\.wattHours).reduce(0, +), energy, accuracy: 0.001)
        XCTAssertTrue(a.segments.allSatisfy { ($0.wattHours ?? 0) >= 0 })
        XCTAssertEqual(a.segments.reduce(0) { $0 + $1.meters }, try XCTUnwrap(a.gpsMiles) * RideAnalysis.metersPerMile, accuracy: 0.01)
        XCTAssertFalse(a.trace.isEmpty)
        XCTAssertNotNil(a.coordinate(at: ride.start.addingTimeInterval(95)))
        XCTAssertNil(a.coordinate(at: ride.start.addingTimeInterval(3000)))
    }

    func testBoardGapSegmentsGetNoEnergy() throws {
        let ride = F.ride(seconds: 400, initial: 80, remaining: 70, miles: 1)
        var points = (0...30).map { F.point(Double($0) * 50, at: Double($0) * 10, battery: 80 - $0 / 3) }
        for i in 12...18 { points[i].battery = nil; points[i].boardMPH = nil }
        let a = RideAnalysis(ride: ride, route: route(points, ride: ride))
        XCTAssertTrue(a.hasBoardGap)
        let gaps = a.segments.filter(\.boardGap)
        XCTAssertFalse(gaps.isEmpty)
        XCTAssertTrue(gaps.allSatisfy { $0.wattHours == nil && RouteMetric.energy.value($0) == nil })
        XCTAssertLessThan(a.segments.compactMap(\.wattHours).reduce(0, +), try XCTUnwrap(a.energyWh) + 0.001)
    }

    func testStretchesFindHighDrainAndEfficientParts() throws {
        let ride = F.ride(seconds: 1200, initial: 90, remaining: 60, miles: 2)
        // 4 km flat with a steep climb in the middle and a descent near the end.
        var points: [RoutePoint] = []
        for i in 0...80 {
            var altitude = 20.0
            if (30..<40).contains(i) { altitude += Double(i - 30) * 4 }
            if i >= 40 { altitude = 60 - min(40, Double(i - 40) * 4) }
            points.append(F.point(Double(i) * 50, at: Double(i) * 10, battery: nil, altitude: altitude, board: 11))
        }
        let a = RideAnalysis(ride: ride, route: route(points, ride: ride))
        XCTAssertEqual(a.method, .distance)
        let high = try XCTUnwrap(a.stretches.first { $0.kind == .highDrain })
        XCTAssertGreaterThan(high.startMeters + high.meters, 1400)
        XCTAssertLessThan(high.startMeters, 2000)
        let efficient = try XCTUnwrap(a.stretches.first { $0.kind == .efficient })
        XCTAssertLessThan(efficient.intensity, high.intensity)
        XCTAssertLessThanOrEqual(a.stretches.filter { $0.kind == .highDrain }.count, 2)
        XCTAssertFalse(a.gradeEnergy.isEmpty)
        let up = try XCTUnwrap(a.gradeEnergy.first { $0.kind == .uphill })
        let flat = try XCTUnwrap(a.gradeEnergy.first { $0.kind == .flat })
        XCTAssertGreaterThan(up.whPerMile, flat.whPerMile)
    }

    func testProjectedRangeAndTypicalComparison() throws {
        let ride = F.ride(initial: 80, remaining: 60, miles: 4)   // 38 Wh over 4 mi = 9.5 Wh/mi
        let a = RideAnalysis(ride: ride, route: nil)
        let range = try XCTUnwrap(a.projectedRange)
        XCTAssertEqual(range.full, 20, accuracy: 0.01)
        XCTAssertEqual(range.left, 12, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(a.batteryPerMile), 5, accuracy: 0.001)
        let others = [F.ride(initial: 90, remaining: 70, miles: 5), F.ride(initial: 90, remaining: 70, miles: 3),
                      F.ride(initial: 90, remaining: 88, miles: 5)]   // last one is under 5% and ignored
        let typical = try XCTUnwrap(RideInsights.typicalWhPerMile(others + [ride], like: ride))
        XCTAssertEqual(typical, (7.6 + 38.0 / 3) / 2, accuracy: 0.01)
        XCTAssertNil(RideInsights.typicalWhPerMile([others[0], ride], like: ride), "Needs two other rides")
        let compared = try XCTUnwrap(RideInsights.comparedToTypical(a.whPerMile, typical: typical))
        XCTAssertEqual(compared, 9.5 / typical - 1, accuracy: 0.0001)
    }

    func testModeShareAndCharging() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var log = RideLog(rideID: UUID(), start: start)
        for i in 0..<10 {
            log.board.append(BoardSample(time: start.addingTimeInterval(Double(i)), stockMPH: 5, battery: 80,
                                         mode: i < 7 ? 3 : 2, charging: i == 9))
        }
        let modes = RideAnalysis.modes(log)
        XCTAssertEqual(modes.seconds[3] ?? 0, 7, accuracy: 0.001)
        XCTAssertEqual(modes.seconds[2] ?? 0, 2, accuracy: 0.001)
        XCTAssertTrue(modes.charging)
    }

    func testDemoRouteRendersEveryMetric() throws {
        var ride = F.ride(seconds: 1300, initial: 82, remaining: 44, miles: 3)
        ride.mode = 2
        let a = RideAnalysis(ride: ride, route: DemoRoute.make(for: ride), log: DemoRoute.log(for: ride),
                             heartRate: DemoRoute.heartRate(for: ride))
        XCTAssertTrue(a.hasRoute)
        XCTAssertNotNil(a.elevationGain)
        XCTAssertFalse(a.stretches.isEmpty)
        XCTAssertFalse(a.trace.compactMap(\.battery).isEmpty)
        let behavior = try XCTUnwrap(a.behavior)
        XCTAssertEqual(behavior.source, .board)
        XCTAssertGreaterThanOrEqual(behavior.count(.hardBrake), 1)
        XCTAssertGreaterThanOrEqual(behavior.count(.hardStart), 1)
        XCTAssertEqual(behavior.count(.stop), 2)
        for metric in RouteMetric.allCases {
            XCTAssertFalse(a.segments.compactMap(metric.value).isEmpty, metric.rawValue)
        }
    }
}
