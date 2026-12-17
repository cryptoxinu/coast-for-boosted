import XCTest
@testable import Coast

final class DiscoveryTests: XCTestCase {
    func testServiceAndPairingHintBeatNameGuess() throws {
        let frame: [UInt8] = [2, 0, 2, 5, 1, 255, 255, 255]
        let device = try XCTUnwrap(BoardAdvertisement(name: "Preview deck", services: [Field.vehicle], manufacturer: frame))
        XCTAssertEqual(device.source, .vehicle)
        XCTAssertEqual(device.pairingHint, true)
        XCTAssertEqual(device.versionHint, "1.5.2")
        XCTAssertNil(BoardAdvertisement(name: "Preview", services: [], manufacturer: frame))
        XCTAssertNil(BoardAdvertisement(name: "Boosted", services: [Field.vehicle], connectable: false))
    }

    func testFallbacksAndExclusions() {
        XCTAssertEqual(BoardAdvertisement(name: "Boosted Mini X", services: [])?.source, .name)
        XCTAssertEqual(BoardAdvertisement(name: "", services: [], remembered: true)?.source, .remembered)
        XCTAssertNil(BoardAdvertisement(name: "Boosted Remote", services: [Field.vehicle]))
        XCTAssertNil(BoardAdvertisement(name: "Boosted Rev", services: [Field.vehicle]))
        XCTAssertNil(BoardAdvertisement(name: "Boosted Rev123", services: []))
        XCTAssertNil(BoardAdvertisement(name: "Boosted Remote123", services: []))
        XCTAssertEqual(BoardAdvertisement(name: "BoostedBoard123", services: [])?.source, .name)
        XCTAssertNil(BoardAdvertisement(name: "Boosted", services: ["F4C4772C-0056-11E6-8D22-5E5517507C66"]))
        XCTAssertNil(BoardAdvertisement(name: "Boosted", services: ["DA2B84F1-6279-48DE-BDC0-AFBEA0226079"]))
        XCTAssertNil(BoardAdvertisement(name: "Boosted", services: [], manufacturer: [2,0,2,5,1,255,255,255])?.versionHint)
    }

    func testMalformedScanResponseNeverBecomesFirmware() throws {
        for bytes: [UInt8] in [[], [2], [2,0,2], [1,42,10,161,105,255,255], [2,0,0,0,0,0,0,0], [2,0,255,255,255,0,0,0]] {
            let ad = try XCTUnwrap(BoardAdvertisement(name: "", services: [Field.vehicle], manufacturer: bytes))
            XCTAssertNil(ad.versionHint)
            XCTAssertNil(ad.pairingHint)
        }
        let ad = try XCTUnwrap(BoardAdvertisement(name: "", services: [Field.vehicle], manufacturer: [0,0,2,7,2,255,255,255]))
        XCTAssertEqual(ad.pairingHint, false)
        XCTAssertEqual(ad.versionHint, "2.7.2")
        XCTAssertFalse(Snapshot().knownBeamsFirmware)
    }

    func testBatteryAndUnitsDecoders() {
        var board = Snapshot()
        board.ingest(.packModel, [2])
        XCTAssertEqual(board.display(.packModel), "XR (reported code 2)")
        board.ingest(.packModel, [1])
        XCTAssertEqual(board.display(.packModel), "SR (reported code 1)")
        board.ingest(.packModel, Array("B2XR".utf8))
        XCTAssertEqual(board.display(.packModel), "B2XR")
        board.ingest(.packModel, [3])
        XCTAssertEqual(board.display(.packModel), "03")
        board.ingest(.capacity, [0, 159, 36, 0])
        XCTAssertEqual(board.capacityCount, 2_400_000)
        board.ingest(.capacity, [255,255,255,255])
        XCTAssertEqual(board.capacityCount, UInt32.max)
        board.ingest(.capacity, [1,2,3])
        XCTAssertNil(board.capacityCount)
        for (value, label) in [(0, "Miles"), (1, "Kilometers"), (2, "Kilometers")] {
            board.ingest(.boardUnits, [UInt8(value)])
            XCTAssertEqual(board.display(.boardUnits), label)
        }
        XCTAssertFalse(Snapshot.demo.permits(.boardUnits, [1]))
    }

    func testMissingChargeAllowsInspectionButLocksControls() {
        var board = Snapshot.demo
        board.ingest(.battery, [])
        XCTAssertTrue(board.canShowDashboard)
        XCTAssertFalse(board.hasLiveCharge)
        XCTAssertFalse(board.canUseBeams(at: .now))
        XCTAssertNil(ControllerRecord(Snapshot()))
        board.ingest(.modeCount, [1])
        XCTAssertFalse(board.canShowDashboard)
        board.ingest(.battery, [0])
        XCTAssertTrue(board.hasLiveCharge)
        XCTAssertTrue(board.canShowDashboard)
        board.ingest(.model, [7])
        XCTAssertFalse(board.canShowDashboard)
    }
}

extension DiscoveryTests {
    func testStatusAndRedactedExportDoNotDiscloseIdentifiers() {
        var board = Snapshot.demo
        let access = FieldAccess(readable: true, updates: true, acknowledgedWrite: false)
        var capabilities: [Field: FieldAccess] = [.mode: access]
        for field in [Field.name, .motorID, .packID, .serial, .packModel, .firmware, .hardware, .product, .maker, .power, .motorFirmware] {
            board.ingest(field, Array("private-id".utf8))
            capabilities[field] = access
        }
        let report = board.report(access: capabilities, simulated: false)
        XCTAssertFalse(report.contains("private-id"))
        XCTAssertFalse(report.contains("70726976617465"))
        XCTAssertFalse(report.contains("Battery ID"))
        XCTAssertTrue(report.contains("Expert"))
        XCTAssertTrue(report.contains("Not discovered"))
        XCTAssertEqual(access.status(.mode, on: board), "Received")
        board.expireTelemetry(at: Date.now.addingTimeInterval(40))
        XCTAssertEqual(access.status(.mode, on: board), "Stale")
        var failed = access
        failed.readFailed = true
        XCTAssertEqual(failed.status(.mode, on: board), "Read failed")
        var invalid = access
        invalid.invalid = true
        XCTAssertEqual(invalid.status(.mode, on: board), "Unexpected data")
    }
}
