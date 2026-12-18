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
        XCTAssertTrue(label(app, "live, in").exists, "The countdown names its source")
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

    /// S21 §3.7.3 items 1 and 2 at the default size and at accessibility XXXL: the plan's departure line and the guide's
    /// steps read "Board the … at …", "Get off at … · N stops" and "scheduled", agree on the first departure, and
    /// nothing is clipped at the right edge (F2: "About every 4 min from Bedford Av" was cut off at AX5).
    @MainActor
    func testTransitStepsAndLargestText() {
        for large in [false, true] { transitSteps(large: large) }
    }

    /// Drags the sheet a little at a time until `element` sits in the lower middle of the screen, fully shown.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let window = app.windows.firstMatch.frame
        for _ in 0..<10 {
            let frame = element.frame
            let target = window.height * 0.62
            guard frame.minY < window.height * 0.45 || frame.maxY > window.height - 110 else { return }
            let move = max(-250, min(250, target - frame.midY))
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: move)), withVelocity: .slow,
                       thenHoldForDuration: 0.3)
        }
    }

    /// At the largest text, each of the trip's other ways stacks its lines, its first time with that
    /// time's source, and its minutes, so none is cut off, and VoiceOver reads the way, the time, the source and the
    /// minutes as one element. Live sample times, so the source words are the longest ones.
    @MainActor
    func testOtherWaysReadWholeAtTheLargestText() {
        let app = XCUIApplication()
        app.launchArguments = ["-plan", "-plan-sample", "-plan-offline", "-plan-live-sample", "-plan-clock", "13:00", "-trip-no-location",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let start = app.buttons["startTrip"]
        XCTAssertTrue(start.waitForExistence(timeout: 40))
        reveal(start, in: app)
        start.tap()
        let coast = app.buttons["followInCoast"]
        XCTAssertTrue(coast.waitForExistence(timeout: 5))
        coast.tap()
        XCTAssertTrue(app.buttons["tripNext"].waitForExistence(timeout: 8))
        let ways = app.buttons.matching(identifier: "tripOtherWay")
        let way = ways.firstMatch
        for _ in 0..<16 where !(way.exists && way.isHittable) { app.swipeUp() }
        XCTAssertTrue(way.exists, "The sample trip has other ways")
        let window = app.windows.firstMatch.frame
        for index in 0..<ways.count {
            let row = ways.element(boundBy: index)
            guard row.exists, row.frame.height > 0 else { continue }
            let label = row.label
            XCTAssertTrue(label.hasPrefix("Skate") || label.hasPrefix("Walk"), "The way first: \(label)")
            XCTAssertTrue(label.contains(" train") || label.contains(" bus"), "Its lines: \(label)")
            XCTAssertTrue(label.contains("live time") || label.contains("scheduled time") || label.contains("no times known"),
                          "Its time's source: \(label)")
            XCTAssertTrue(label.hasSuffix(" minutes"), "Its minutes: \(label)")
            XCTAssertLessThanOrEqual(row.frame.maxX, window.maxX + 0.5, "Not cut at the right edge: \(label)")
            XCTAssertGreaterThanOrEqual(row.frame.minX, window.minX - 0.5)
        }
        reveal(way, in: app)
        shot(app, "trip-other-ways-xxxl")
        app.terminate()
    }

    @MainActor
    private func transitSteps(large: Bool) {
        let app = XCUIApplication()
        let size = large ? "xxxl" : "default"
        app.launchArguments = ["-plan", "-plan-sample", "-plan-offline", "-plan-clock", "13:00", "-trip-no-location"]
            + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : [])
        app.launch()
        let start = app.buttons["startTrip"]
        XCTAssertTrue(start.waitForExistence(timeout: 40))
        let window = app.windows.firstMatch.frame
        let departures = app.descendants(matching: .any)["tripDepartures"].firstMatch
        XCTAssertTrue(departures.waitForExistence(timeout: 10))
        reveal(departures, in: app)
        XCTAssertTrue(departures.label.contains("scheduled") || departures.label.contains("Scheduled"),
                      "Offline, the plan says its times are scheduled: \(departures.label)")
        XCTAssertLessThanOrEqual(departures.frame.maxX, window.maxX + 0.5, "The departure line isn't cut at the right edge")
        XCTAssertGreaterThanOrEqual(departures.frame.minX, window.minX - 0.5)
        shot(app, "transit-plan-\(size)")

        reveal(start, in: app)
        start.tap()
        let coast = app.buttons["followInCoast"]
        XCTAssertTrue(coast.waitForExistence(timeout: 5))
        XCTAssertTrue(coast.isSelected, "Coast guides its own trains by default")
        coast.tap()
        let next = app.buttons["tripNext"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        let countdown = app.descendants(matching: .any)["tripCountdown"].firstMatch
        XCTAssertTrue(countdown.waitForExistence(timeout: 4))
        XCTAssertTrue(countdown.label.contains("scheduled"), "VoiceOver hears the source word: \(countdown.label)")
        XCTAssertLessThanOrEqual(countdown.frame.maxX, window.maxX + 0.5)
        shot(app, "transit-step-1-\(size)")

        reveal(next, in: app)
        next.tap()
        XCTAssertTrue(label(app, "Board the ").waitForExistence(timeout: 4), "The ride step says what to do")
        XCTAssertTrue(label(app, "Get off at ").exists)
        XCTAssertTrue(label(app, " stops").exists || label(app, " stop").exists)
        // Checked every run, not only when a child's identifier happens to show.
        let onBoard = app.descendants(matching: .any)["tripOnBoard"].firstMatch
        XCTAssertTrue(onBoard.waitForExistence(timeout: 4))
        XCTAssertTrue(onBoard.label.contains("Get off at "), "Where to get off: \(onBoard.label)")
        XCTAssertTrue(onBoard.label.contains("scheduled") || onBoard.label.contains("live"), "Read with its source: \(onBoard.label)")
        for element in [label(app, "Board the "), onBoard] {
            XCTAssertLessThanOrEqual(element.frame.maxX, window.maxX + 0.5, "Not cut at the right edge: \(element.label)")
            XCTAssertGreaterThanOrEqual(element.frame.minX, window.minX - 0.5)
        }
        for _ in 0..<3 { app.swipeDown() }
        shot(app, "transit-step-2-\(size)")
        app.terminate()
    }
}
