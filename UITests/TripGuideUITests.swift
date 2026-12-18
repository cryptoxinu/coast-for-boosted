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
        XCTAssertEqual(app.buttons["Open Apple Maps"].label, "Open Apple Maps", "The transit part opens in Maps, named like every handoff")
        start.tap()
        let coast = app.buttons["followInCoast"]
        XCTAssertTrue(coast.waitForExistence(timeout: 5), "Start asks who navigates")
        XCTAssertTrue(label(app, "No street directions for ").exists, "Offline, the chooser names the legs without turns")
        coast.tap()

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

    /// Demo board, so the first leg records; sample live times.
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
        let coast = app.buttons["followInCoast"]
        XCTAssertTrue(coast.waitForExistence(timeout: 5), "Start asks who navigates")
        coast.tap()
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

    /// S22: a trip two hours past its 6 min plan ends on its own and says why, with Resume for 10 min, at the default
    /// size and the largest text.
    @MainActor
    func testATripThatEndsOnItsOwnOffersResume() {
        for large in [false, true] {
            let app = XCUIApplication()
            app.launchArguments = ["-trip-sample", "-trip-overdue"]
                + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
            app.launch()
            // The ended card's identifier, `tripEnded`, is what its parts carry.
            let reason = app.staticTexts.matching(identifier: "tripEnded").matching(NSPredicate(format: "label == %@", "Trip ran too long."))
                .firstMatch
            XCTAssertTrue(reason.waitForExistence(timeout: 15), "Says why it ended")
            let resume = app.buttons.matching(identifier: "tripEnded").matching(NSPredicate(format: "label == %@", "Resume")).firstMatch
            XCTAssertTrue(resume.exists, "Resume is offered")
            XCTAssertTrue(app.windows.firstMatch.frame.contains(resume.frame), "and on screen")
            shot(app, "trip-ended-\(large ? "xxxl" : "default")")
            app.terminate()
        }
    }

    /// Owner setting (S18): "Track trips as Watch workouts", On by default, with its footer whole at the largest text,
    /// also in its longest variant, with saving workouts denied.
    @MainActor
    func testTripWorkoutSettingReadsWholeAtLargestText() {
        let onFooter = "On: your Watch keeps directions on screen and taps you at turns, even with your wrist down, and each trip is saved to Apple Health as a workout. Off: no workout is saved, and Watch turns arrive only while the Coast Watch app is open. Taps are best effort: one can come late or not at all. Changes apply from your next trip."
        let deniedFooter = "Apple Health doesn’t allow Coast to save workouts, so trips can’t run as Watch workouts, and Watch turns arrive only while the Coast Watch app is open. Allow it in Settings › Privacy & Security › Health › Coast. Changes apply from your next trip."
        for (large, state) in [(false, "ready"), (true, "ready"), (true, "denied")] {
            let app = XCUIApplication()
            // A paired Watch with Coast and Health allowed, or saving workouts denied, whatever the simulator has.
            app.launchArguments = ["-garage", "-trip-watch", state]
                + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
            app.launch()
            let watch = app.buttons["Apple Watch"].firstMatch
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 8))
            // At the largest text the row is built only once scrolled near.
            for _ in 0..<14 where !(watch.exists && watch.isHittable) { app.swipeUp() }
            XCTAssertTrue(watch.exists)
            watch.tap()
            XCTAssertTrue(app.navigationBars["Apple Watch"].waitForExistence(timeout: 5))
            let window = app.windows.firstMatch.frame
            /// On screen below the navigation bar and above the home indicator.
            func shown(_ element: XCUIElement) -> Bool {
                element.exists && element.frame.minY > window.minY + 100 && element.frame.maxY < window.maxY - 40
            }
            let toggle = app.switches["watchTripWorkouts"].firstMatch
            for _ in 0..<12 where !shown(toggle) { app.swipeUp() }
            XCTAssertTrue(shown(toggle))
            XCTAssertEqual(toggle.label, "Track trips as Watch workouts")
            XCTAssertEqual(toggle.value as? String, "1", "On by default")
            let footer = app.staticTexts["watchTripWorkoutsFooter"].firstMatch
            XCTAssertEqual(footer.label, state == "denied" ? deniedFooter : onFooter)
            if !large {
                // With "Save rides to Health" off the Watch saves nothing, so the footer promises no Health workout.
                let saves = app.switches["watchSavesToHealth"].firstMatch
                for _ in 0..<6 where !shown(saves) { app.swipeDown() }
                XCTAssertTrue(shown(saves))
                saves.switches.firstMatch.tap()
                XCTAssertEqual(saves.value as? String, "0")
                XCTAssertEqual(footer.label, "On: your Watch keeps directions on screen and taps you at turns, even with your wrist down; trips aren’t saved to Apple Health because “Save rides to Health” is off. Off: no workout is saved, and Watch turns arrive only while the Coast Watch app is open. Taps are best effort: one can come late or not at all. Changes apply from your next trip.")
                saves.switches.firstMatch.tap()
                XCTAssertEqual(saves.value as? String, "1", "Back on, as found")
                XCTAssertEqual(footer.label, onFooter)
            }
            XCTAssertGreaterThanOrEqual(footer.frame.minX, window.minX)
            XCTAssertLessThanOrEqual(footer.frame.maxX, window.maxX, "No line runs off the side")
            // At the largest text the footer is taller than the screen: its first line and its last
            // line must each scroll fully into view, so no part of it is clipped.
            // Below the navigation bar, and above the floating tab bar, which covers the list's last points.
            let top = window.minY + 100, bottom = min(window.maxY - 40, app.tabBars.firstMatch.frame.minY)
            drag(footer, edge: \.minY, to: top + 20, in: app)
            XCTAssertGreaterThan(footer.frame.minY, top, "The footer's first line shows")
            let name = "watch-trip-workouts-\(large ? "xxxl" : "default")\(state == "denied" ? "-denied" : "")"
            shot(app, name)
            drag(footer, edge: \.maxY, to: bottom - 20, in: app)
            XCTAssertLessThan(footer.frame.maxY, bottom, "The footer's last line shows")
            if large { shot(app, name + "-end") }
            app.terminate()
        }
    }

    /// Drags slowly until the given edge of `element` sits near `y`.
    @MainActor
    private func drag(_ element: XCUIElement, edge: KeyPath<CGRect, CGFloat>, to y: CGFloat, in app: XCUIApplication) {
        for _ in 0..<16 {
            let move = y - element.frame[keyPath: edge]
            guard abs(move) > 15 else { return }
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: max(-300, min(300, move)))),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }
}
