import XCTest
@testable import CoastCheck

final class CheckTests: XCTestCase {
    func testReadListIsClosed() {
        XCTAssertEqual(Reading.service, "7DC55A86-C61F-11E5-9912-BA0BE0483C18")
        XCTAssertEqual(Reading.allCases.map(\.rawValue), ["7DC59643", "7DC55DEC", "7DC55F22"])
    }

    func testStealthAndMiniUseReportedCount() throws {
        for model in [UInt8(4), 6] {
            var sample = Sample()
            try sample.accept(.model, [model])
            try sample.accept(.count, [5])
            try sample.accept(.selected, [4])
            XCTAssertNil(sample.next)
            XCTAssertEqual(sample.selectedName, "Hyper")
            XCTAssertThrowsError(try sample.accept(.selected, [4]))
        }
    }

    func testStockExpertAndPartialReport() throws {
        var sample = Sample()
        try sample.accept(.model, [6])
        try sample.accept(.count, [3])
        XCTAssertNil(sample.selectedName)
        try sample.accept(.selected, [2])
        XCTAssertEqual(sample.selectedName, "Expert")
    }

    func testRejectsUnsupportedAndInconsistentValues() throws {
        for bytes: [UInt8] in [[], [0], [6,0], [7], [255]] {
            var sample = Sample()
            XCTAssertThrowsError(try sample.accept(.model, bytes))
            XCTAssertNil(sample.model)
        }
        var sample = Sample()
        XCTAssertThrowsError(try sample.accept(.count, [3]))
        try sample.accept(.model, [4])
        for count: UInt8 in [0, 6, 255] { XCTAssertThrowsError(try sample.accept(.count, [count])) }
        try sample.accept(.count, [2])
        XCTAssertThrowsError(try sample.accept(.selected, [2]))
        XCTAssertNil(sample.selectedName)
    }

    func testTwoModesIsFlaggedEvenWithoutReference() throws {
        var sample = Sample()
        try sample.accept(.model, [6])
        try sample.accept(.count, [2])
        try sample.accept(.selected, [1])
        XCTAssertTrue(sample.needsReview(previous: nil))
        XCTAssertEqual(sample.selectedName, "Eco")
    }

    func testNeverAutomaticallyLearnsLostModesAsNormal() throws {
        var sample = Sample()
        try sample.accept(.model, [6])
        try sample.accept(.count, [3])
        try sample.accept(.selected, [0])
        XCTAssertFalse(sample.needsReview(previous: 3))
        XCTAssertTrue(sample.needsReview(previous: 5))
    }
}

extension CheckTests {
    func testFourModesAreDetectedOnMiniWithoutAssumingHyper() throws {
        var sample = Sample()
        try sample.accept(.model, [6])
        XCTAssertTrue(sample.modeNames.isEmpty)
        try sample.accept(.count, [4])
        try sample.accept(.selected, [3])
        XCTAssertEqual(sample.modeNames, ["Beginner", "Eco", "Expert", "Pro"])
        XCTAssertEqual(sample.selectedName, "Pro")
    }
}

extension CheckTests {
    func testDiscoveryDoesNotConfuseEmbeddedRevWithScooter() {
        let match = BoardAdvertisement(name: "Preview", services: [Reading.service])
        XCTAssertEqual(match?.source, .vehicle)
        XCTAssertNil(BoardAdvertisement(name: "Boosted Rev", services: [Reading.service]))
        XCTAssertNil(BoardAdvertisement(name: "Boosted Remote", services: [Reading.service]))
        XCTAssertNil(BoardAdvertisement(name: "", services: [Reading.service], connectable: false))
    }
}

extension CheckTests {
    func testPromptDefersEachNextStepExactlyOnce() {
        let start = ContinuousClock.now
        for step in CheckWindow.Step.allCases {
            var window = CheckWindow(deadline: start + .seconds(12))
            XCTAssertEqual(window.advance(.inactive, at: start), .wait)
            XCTAssertEqual(window.advance(.inactive, next: step, at: start + .seconds(15)), .wait)
            XCTAssertEqual(window.advance(.active, at: start + .seconds(20)), .run(step))
            XCTAssertEqual(window.deadline, start + .seconds(32))
            XCTAssertEqual(window.advance(.active, at: start + .seconds(21)), .wait)
        }
    }

    func testInFlightReadIsNotReissuedWhenPromptEnds() {
        let start = ContinuousClock.now
        var window = CheckWindow(deadline: start + .seconds(12))
        XCTAssertEqual(window.advance(.active, next: .reading, at: start), .run(.reading))
        XCTAssertEqual(window.advance(.inactive, at: start + .seconds(1)), .wait)
        XCTAssertEqual(window.advance(.active, at: start + .seconds(3)), .wait)
    }

    func testBackgroundAndExpiredPromptsDiscardDeferredRequests() {
        let start = ContinuousClock.now
        var window = CheckWindow(deadline: start + .seconds(12))
        XCTAssertEqual(window.advance(.inactive, next: .fields, at: start), .wait)
        XCTAssertEqual(window.advance(.background, at: start + .seconds(1)), .stop)
        XCTAssertEqual(window.advance(.active, at: start + .seconds(2)), .stop)

        window = CheckWindow(deadline: start + .seconds(12))
        XCTAssertEqual(window.advance(.inactive, at: start), .wait)
        XCTAssertEqual(window.advance(.active, at: start + .seconds(40)), .wait)
        XCTAssertEqual(window.advance(.inactive, next: .reading, at: start + .seconds(41)), .wait)
        XCTAssertEqual(window.deadline, start + .seconds(57))
        XCTAssertEqual(window.advance(.active, at: start + .seconds(57)), .expired)
    }
}

extension CheckTests {
    func testInvalidationBeforeFirstDiscoveryWaitsForConnection() {
        var discovery = ControllerDiscovery<NSObject>()
        let old = NSObject()
        XCTAssertEqual(discovery.invalidate([old]), .ignore)
        XCTAssertEqual(discovery.complete([old]), .ignore)
        XCTAssertTrue(discovery.begin())
        let current = NSObject()
        XCTAssertEqual(discovery.complete([current]), .inspect)
        XCTAssertTrue(discovery.service === current)
    }

    func testDiscoveryDrainsOldCallbackBeforeOneRefresh() {
        var discovery = ControllerDiscovery<NSObject>()
        let old = NSObject()
        XCTAssertTrue(discovery.begin())
        XCTAssertEqual(discovery.invalidate([old]), .wait)
        XCTAssertFalse(discovery.begin())
        XCTAssertEqual(discovery.complete([old]), .rediscover)
        XCTAssertNil(discovery.service)
        XCTAssertEqual(discovery.complete([old]), .ignore)
        XCTAssertTrue(discovery.begin())
        XCTAssertEqual(discovery.complete([old]), .stop)
    }

    func testServiceChangeRejectsStaleFieldsAndResetsPartialSample() throws {
        var discovery = ControllerDiscovery<NSObject>()
        let old = NSObject(), current = NSObject()
        XCTAssertTrue(discovery.begin())
        XCTAssertEqual(discovery.complete([old]), .inspect)
        try discovery.partial.accept(.model, [6])
        XCTAssertEqual(discovery.invalidate([]), .ignore)
        XCTAssertEqual(discovery.invalidate([NSObject()]), .ignore)
        XCTAssertEqual(discovery.partial.next, .count)
        XCTAssertEqual(discovery.invalidate([old]), .rediscover)
        XCTAssertEqual(discovery.partial.next, .model)
        XCTAssertNil(discovery.service)
        XCTAssertTrue(discovery.begin())
        XCTAssertEqual(discovery.invalidate([old]), .ignore)
        XCTAssertEqual(discovery.complete([current]), .inspect)
        XCTAssertFalse(discovery.service === old)
        XCTAssertEqual(discovery.invalidate([current]), .stop)
    }

    func testRediscoverySupersedesDeferredReadWithoutExtendingCheck() {
        let start = ContinuousClock.now
        var window = CheckWindow(deadline: start + .seconds(12))
        XCTAssertEqual(window.advance(.inactive, next: .reading, at: start), .wait)
        XCTAssertEqual(window.advance(.inactive, next: .services, at: start + .seconds(5)), .wait)
        XCTAssertEqual(window.advance(.active, at: start + .seconds(7)), .run(.services))
        XCTAssertEqual(window.deadline, start + .seconds(19))
        XCTAssertEqual(window.advance(.active, at: start + .seconds(8)), .wait)
        XCTAssertEqual(window.advance(.active, next: .services, at: start + .seconds(19)), .expired)
    }

    @MainActor
    func testEveryReportedModelHasItsPicture() {
        let names = ["Dual": "dual-plus", "Dual+": "dual-plus", "Plus": "plus", "Stealth": "stealth",
                     "Mini S": "mini-s", "Mini X": "mini-x"]
        for (model, stem) in names {
            XCTAssertEqual(CheckView.artwork(model), stem)
            for side in ["top", "under"] { XCTAssertNotNil(UIImage(named: "Board-\(stem)-\(side)"), "\(stem) \(side)") }
        }
        XCTAssertEqual(CheckView.artwork(nil), "mini-x")
    }
}
