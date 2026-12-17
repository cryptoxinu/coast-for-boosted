import XCTest

final class OfflineTests: XCTestCase {
    @MainActor
    func testDetectionNeedsNoManualCountAndCanStayOffline() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Offline"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["5"].exists)
        XCTAssertFalse(app.staticTexts["Hyper"].exists)
        XCTAssertTrue(app.buttons["Scan for boards"].exists)
        XCTAssertTrue(app.staticTexts["Scanning uses Bluetooth. Coast Check connects only after you choose a board and confirm."].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(app.buttons["Connect and read"].exists)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .textClipped])
    }
}
