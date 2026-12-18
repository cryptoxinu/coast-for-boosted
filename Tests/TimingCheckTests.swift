import XCTest
@testable import Coast

final class SkateFitTests: XCTestCase {
    private func leg(base: Double, exposure: Double, slower: Double, scale: Double = 1, share: Double = 0.5) -> TimingCheck {
        let predicted = scale * base + share * exposure
        return TimingCheck(base: base, exposure: exposure, actual: predicted * slower, predicted: predicted, date: .now, setup: Setup(parts: Parts(mm: 105, teeth: 56)))
    }

    func testAnExposedSlowLegRaisesTheShareOnly() {
        let fit = SkateFit.fit([leg(base: 600, exposure: 180, slower: 1.3)], scale: 1)
        XCTAssertEqual(fit.scale, 1, "One leg doesn't replace the all-ride scale")
        XCTAssertGreaterThan(fit.share, 0.5)
        XCTAssertLessThanOrEqual(fit.share, 1)
    }

    func testUnexposedSlowLegsMoveTheScaleNotTheShare() {
        let legs = (0..<5).map { _ in leg(base: 600, exposure: 0, slower: 1.1) }
        let fit = SkateFit.fit(legs, scale: 1)
        XCTAssertEqual(fit.share, 0.5, accuracy: 1e-12)
        XCTAssertGreaterThan(fit.scale, 1.03)
        XCTAssertLessThan(fit.scale, 1.1)
        XCTAssertEqual(SkateFit.fit(Array(legs.prefix(4)), scale: 1).scale, 1)
    }

    func testFitsStayInBounds() {
        let wild = (0..<8).map { _ in leg(base: 300, exposure: 200, slower: 4) }
        let fit = SkateFit.fit(wild, scale: 1)
        XCTAssertTrue(SkateFit.scales.contains(fit.scale))
        XCTAssertTrue(SkateFit.shares.contains(fit.share))
    }

    func testAccuracyNeedsFiveLegs() {
        let legs = (0..<8).map { index in
            TimingCheck(base: 600, exposure: 0, actual: 600 + Double(index * 20), predicted: 600, date: .now, setup: Setup(parts: Parts(mm: 105, teeth: 56)))
        }
        XCTAssertNil(TimingCheck.accuracy(Array(legs.prefix(4))))
        XCTAssertEqual(TimingCheck.accuracy(legs), "Skate times within 2 min lately (8 trips)")
    }
}

final class TimingCheckTests: XCTestCase {
    private let setup = Setup(parts: Parts(mm: 105, teeth: 68))
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    private func ride(miles: Double, minutes: Double, mode: Int = 2) throws -> Ride {
        var board = Snapshot.demo
        board.ingest(.modeCount, [5])
        board.ingest(.mode, [UInt8(mode)])
        var ride = try XCTUnwrap(Ride(board: board, source: "board/pack", setup: setup, at: start))
        ride.ticks += UInt32(setup.ticks(miles: miles).rounded())
        ride.remaining = ride.initial - 5
        ride.end = start.addingTimeInterval(minutes * 60)
        return ride
    }

    private func leg(miles: Double = 2, predicted: Double = 600) -> LegPrediction {
        LegPrediction(miles: miles, base: 560, exposure: 80, predicted: predicted, mode: 2, setup: setup)
    }

    func testAPlannedLegBecomesOneCheck() throws {
        let check = try XCTUnwrap(leg().check(try ride(miles: 2.1, minutes: 13)))
        XCTAssertEqual(check.actual, 13 * 60, accuracy: 1e-6)
        XCTAssertEqual(check.base, 560)
        XCTAssertEqual(check.exposure, 80)
        XCTAssertEqual(check.predicted, 600)
    }

    func testOtherRidesAreNotChecks() throws {
        XCTAssertNil(leg().check(try ride(miles: 2.1, minutes: 13, mode: 3)), "Another mode")
        XCTAssertNil(leg().check(try ride(miles: 2.6, minutes: 13)), "30% farther than planned")
        XCTAssertNil(leg().check(try ride(miles: 2.0, minutes: 0.9)), "Under a minute")
        var stopped = try ride(miles: 2.0, minutes: 13)
        stopped.interrupted = true
        XCTAssertNil(leg().check(stopped), "Interrupted")
        var switched = try ride(miles: 2.0, minutes: 13)
        switched.segments = [ModeSegment(mode: 2, ticks: 100, battery: 95), ModeSegment(mode: 4, ticks: 200, battery: 92)]
        XCTAssertNil(leg().check(switched), "Mode changed during the ride")
        var otherWheels = try ride(miles: 2.0, minutes: 13)
        otherWheels.setup = Setup(parts: Parts(mm: 105, teeth: 56))
        XCTAssertNil(leg().check(otherWheels), "Another setup")
    }

    func testGuidedLegsCheckOnlyTheirBoundRides() throws {
        var promise = TripPromise(start: start, miles: 3, mode: 2, usage: TripUsage(percent: 10, spread: 0.1), minutes: 18)
        promise.legs = [leg(miles: 1, predicted: 300), leg(miles: 2, predicted: 600)]
        let first = try ride(miles: 1, minutes: 6), second = try ride(miles: 2, minutes: 11), stray = try ride(miles: 2, minutes: 11)
        promise.bind(ride: first.id, leg: 0)
        promise.bind(ride: second.id, leg: 1)
        let checks = promise.timing([second, stray, first])
        XCTAssertEqual(checks.map(\.predicted), [300, 600], "In leg order; the unbound ride adds nothing")
        XCTAssertEqual(checks.map(\.actual), [360, 660])
        // A plain ride is its only leg, bound by the ride id the promise already holds.
        var plain = TripPromise(start: start, miles: 2, mode: 2, usage: TripUsage(percent: 8, spread: 0.1), minutes: 10)
        plain.ride = second.id
        plain.legs = [leg()]
        XCTAssertEqual(plain.timing([stray, second]).map(\.actual), [660])
        // Promises saved before legs existed still decode.
        let old = try JSONEncoder().encode(TripPromise(start: start, miles: 2, mode: 2, usage: TripUsage(percent: 8, spread: 0.1), minutes: 10))
        XCTAssertNil(try JSONDecoder().decode(TripPromise.self, from: old).legs)
    }

    func testCheckedLegsTuneThePace() throws {
        let rides: [Ride] = []
        let plain = SkatePace(history: rides, source: "board/pack", setup: setup)
        XCTAssertEqual(SkatePace(history: rides, source: "board/pack", setup: setup, timing: []), plain, "No legs, no change")
        let slow = TimingCheck(base: 600, exposure: 180, actual: 1.3 * 690, predicted: 690, date: start, setup: setup)
        let exposed = SkatePace(history: rides, source: "board/pack", setup: setup, timing: [slow])
        XCTAssertGreaterThan(exposed.alpha, 0.5)
        XCTAssertEqual(exposed.scale, plain.scale)
        let elsewhere = TimingCheck(base: 600, exposure: 180, actual: 1.3 * 690, predicted: 690, date: start, setup: Setup(parts: Parts(mm: 105, teeth: 56)))
        XCTAssertEqual(SkatePace(history: rides, source: "board/pack", setup: setup, timing: [elsewhere]).alpha, 0.5, "Other wheels don't count")
    }
}
