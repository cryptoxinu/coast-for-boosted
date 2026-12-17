import XCTest

/// Opens the trip view from the sample plan. Offline routes, no location, no board unless `-demo`.
final class TripGuideUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = name
        capture.lifetime = .keepAlways
        add(capture)
    }

    private func label(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The planner's clock is pinned, because scheduled waits and darkness change with the hour. Day and night both.
    @MainActor
    func testStartTripFromASampleMixedTrip() { startTripFromTheSample(at: "13:00") }

    @MainActor
    func testStartTripFromASampleMixedTripAtNight() { startTripFromTheSample(at: "02:30") }

    @MainActor
    private func startTripFromTheSample(at time: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-plan", "-plan-sample", "-plan-offline", "-plan-clock", time, "-trip-no-location"]
        app.launch()
        let start = app.buttons["startTrip"]
        XCTAssertTrue(start.waitForExistence(timeout: 40))
        XCTAssertTrue(app.descendants(matching: .any)["tripDepartures"].firstMatch.exists)
        XCTAssertTrue(label(app, "Scheduled").exists, "No relay, so times are marked scheduled")
        XCTAssertTrue(app.buttons["Transit directions in Apple Maps"].exists)
        start.tap()

        let next = app.buttons["tripNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        XCTAssertTrue(label(app, "Step 1 of").exists)
        XCTAssertTrue(app.descendants(matching: .any)["tripNotice"].firstMatch.label.contains("Board not connected"))
        XCTAssertTrue(app.descendants(matching: .any)["tripCountdown"].firstMatch.exists)
        XCTAssertTrue(label(app, "Tap the button at each step.").exists)
        XCTAssertEqual(next.label, "I’m at the station")
        next.tap()
        XCTAssertTrue(label(app, "Step 2 of").waitForExistence(timeout: 4))
        XCTAssertEqual(next.label, "I’m off the train")
        XCTAssertTrue(label(app, "Get off at").exists)

        app.buttons["endTrip"].tap()
        app.buttons["End trip"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8), "Back on the plan")
    }

    /// The trip screens with a demo board, so the first leg records; sample live times.
    @MainActor
    func testTripScreensWithADemoBoard() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-plan", "-plan-sample", "-plan-offline", "-plan-live-sample", "-plan-clock", "13:00", "-trip-no-location"]
        app.launch()
        let start = app.buttons["startTrip"]
        XCTAssertTrue(start.waitForExistence(timeout: 40))
        XCTAssertTrue(label(app, "Leave").waitForExistence(timeout: 10), "Live times give a leave-by")
        shot(app, "trip-1-plan")
        start.tap()
        let next = app.buttons["tripNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        XCTAssertTrue(label(app, "Recording this leg").waitForExistence(timeout: 8))
        XCTAssertTrue(label(app, "Next in").exists)
        shot(app, "trip-2-skate-to-station")
        next.tap()
        XCTAssertTrue(label(app, "Get off at").waitForExistence(timeout: 4))
        XCTAssertFalse(label(app, "Recording this leg").exists, "Boarding finished the ride")
        shot(app, "trip-3-on-the-train")
        next.tap()
        XCTAssertTrue(label(app, "Recording this leg").waitForExistence(timeout: 8), "Getting off starts the next ride")
        shot(app, "trip-4-skate-to-destination")
        next.tap()
        XCTAssertTrue(label(app, "You’ve arrived").waitForExistence(timeout: 8))
        shot(app, "trip-5-arrived")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
    }
}
