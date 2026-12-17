import XCTest

/// Walks the screens the release review looks at. Set `TEST_RUNNER_COAST_SHOTS` to a folder to
/// save each screen as a PNG; without it the test only checks that each screen opens.
final class ReviewScreens: XCTestCase {
    private var folder: URL? {
        ProcessInfo.processInfo.environment["COAST_SHOTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: folder.appendingPathComponent(name + ".png"))
    }

    @MainActor
    func testReviewScreens() {
        let app = XCUIApplication()
        app.launchArguments = ["-uitest"]
        app.launch()
        let demo = app.buttons["Try the demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 8))
        demo.tap()
        app.buttons["Start ride"].tap()
        sleep(3)
        app.buttons["Finish ride"].tap()
        XCTAssertTrue(app.buttons["Start ride"].waitForExistence(timeout: 4))
        capture(app, "Board-after-ride")

        app.tabBars.buttons["Rides"].tap()
        XCTAssertTrue(app.staticTexts["Ride history"].firstMatch.waitForExistence(timeout: 4))
        capture(app, "Rides")
        app.swipeUp()
        capture(app, "Rides-bottom")
        app.tabBars.buttons["Garage"].tap()
        app.buttons["Leave demo"].tap()

        app.terminate()
        app.launchArguments = ["-demo", "-rides"]
        app.launch()
        let rows = app.buttons.matching(identifier: "rideRow")
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 8))
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(app.descendants(matching: .any)["rideMap"].firstMatch.waitForExistence(timeout: 8))
        capture(app, "Ride-detail")
        app.swipeUp()
        capture(app, "Ride-detail-2")
        app.swipeUp()
        capture(app, "Ride-detail-3")

        app.terminate()
        app.launchArguments = ["-garage"]
        app.launch()
        let watch = app.buttons["Apple Watch"]
        XCTAssertTrue(watch.waitForExistence(timeout: 8))
        watch.tap()
        XCTAssertTrue(app.navigationBars["Apple Watch"].waitForExistence(timeout: 4))
        capture(app, "Watch-settings")
        app.swipeUp()
        capture(app, "Watch-settings-2")
    }
}
