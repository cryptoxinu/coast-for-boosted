import XCTest
@testable import Coast

/// The Watch app's packet decoder from build 20: a Watch not yet updated decodes with this.
private struct OldWatchNav: Codable {
    struct Point: Codable { let lat: Double; let lon: Double }
    struct Transit: Codable {
        let line: String
        let board: String
        let exit: String
        let stops: Int
        let stopsLeft: Int?
    }
    struct Tap: Codable {
        enum Kind: String, Codable { case turn, alert }
        let id: String
        let kind: Kind
    }
    var version = 1
    let trip: UUID
    let sequence: Int
    let sentAt: Date
    let validUntil: Date
    var ended = false
    var leg: String
    var title: String
    var symbol: String
    var distance: String?
    var text: String
    var status: String?
    var progress: Double
    var path: [Point] = []
    var position: Point?
    var transit: Transit?
    var tap: Tap?
}

final class WatchTests: XCTestCase {
    private func packet(at time: Date, connected: Bool = true, rideStart: Date? = nil,
                        readings: [WatchMetric: WatchReading]? = nil,
                        dashboard: WatchDashboard = WatchDashboard()) -> WatchPacket {
        let values = readings ?? [
            .speed: WatchReading(value: "12.0", unit: "mph", validUntil: time.addingTimeInterval(3)),
            .battery: WatchReading(value: "82", unit: "%", validUntil: time.addingTimeInterval(35)),
            .range: WatchReading(value: "6.8", unit: "mi", validUntil: time.addingTimeInterval(35)),
            .odometer: WatchReading(value: "327.4", unit: "mi", validUntil: time.addingTimeInterval(10)),
        ]
        return WatchPacket(sentAt: time, connected: connected, recording: connected && rideStart != nil,
                           dashboard: dashboard, setup: "80 mm · 68T", readings: connected ? values : [:],
                           rideStart: rideStart)
    }

    // MARK: Commands

    func testCommandRoundTripAndRejectsStaleFutureOrForeignData() throws {
        let now = Date.now
        for kind in [WatchCommandKind.startRide, .endRide] {
            let command = WatchCommand(kind: kind, issuedAt: now)
            XCTAssertEqual(WatchCommand.decode(try command.encoded(), now: now.addingTimeInterval(2)), command)
        }
        let old = try WatchCommand(kind: .startRide, issuedAt: now.addingTimeInterval(-31)).encoded()
        XCTAssertNil(WatchCommand.decode(old, now: now))
        let future = try WatchCommand(kind: .startRide, issuedAt: now.addingTimeInterval(31)).encoded()
        XCTAssertNil(WatchCommand.decode(future, now: now))
        XCTAssertNil(WatchCommand.decode(WatchPacket.refresh, now: now))
        XCTAssertNil(WatchCommand.decode(Data("coast.command:{\"kind\":\"lights\",\"issuedAt\":0}".utf8), now: now))
        let body = try JSONEncoder().encode(WatchCommand(kind: .startRide, issuedAt: now))
        XCTAssertNil(WatchCommand.decode(body, now: now), "A command needs its prefix")
        XCTAssertNil(WatchCommand.decode(WatchCommand.prefix + Data(repeating: 32, count: 400), now: now))
    }

    func testRideNoticeRoundTripsAndOlderPacketsStillDecode() throws {
        let now = Date.now
        var failed = packet(at: now, connected: false)
        failed.rideNotice = "No ride. Board didn’t answer"
        let data = try JSONEncoder().encode(failed)
        XCTAssertEqual(try JSONDecoder().decode(WatchPacket.self, from: data), failed)
        XCTAssertTrue(failed.stateChanged(since: packet(at: now, connected: false)),
                      "A failed start must reach the Watch even when nothing else changed")
        // An iPhone that hasn't updated yet sends no notice.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["rideNotice"] = nil
        let older = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(try JSONDecoder().decode(WatchPacket.self, from: older).rideNotice)
        XCTAssertEqual(WatchCommandReply.cancelled.outcome, .idle)
    }

    func testReplyDecodingIsBoundedAndRoundTrips() throws {
        let reply = WatchCommandReply.refused("Connect board on iPhone")
        XCTAssertEqual(WatchCommandReply.decode(try JSONEncoder().encode(reply)), reply)
        XCTAssertNil(WatchCommandReply.decode(Data()))
        XCTAssertNil(WatchCommandReply.decode(Data(repeating: 1, count: 2000)))
    }

    /// Release20-Rides L6: a request the Watch couldn't send yet says it's waiting while it will still be retried, and
    /// only says iPhone isn't reachable once it's too old to send.
    func testAnUnsentCommandWaitsUntilItIsTooOld() {
        let issued = Date(timeIntervalSince1970: 1_800_000_000)
        let command = WatchCommand(kind: .startRide, issuedAt: issued)
        XCTAssertEqual(command.unsent(at: issued + 5), .waiting)
        XCTAssertEqual(command.unsent(at: issued + WatchCommand.maxAge - 1), .waiting)
        XCTAssertEqual(command.unsent(at: issued + WatchCommand.maxAge), .refused("iPhone not reachable"))
        XCTAssertEqual(WatchCommandReply.waiting.message, "Waiting for iPhone…")
    }

    func testCommandPolicyNeverStartsWithoutAReadyBoard() {
        func decide(_ kind: WatchCommandKind, _ context: WatchRideContext) -> WatchCommandDecision {
            WatchCommandPolicy.decide(kind, context: context)
        }
        XCTAssertEqual(decide(.startRide, WatchRideContext()), .reply(.refused("Connect board on iPhone")))
        XCTAssertEqual(decide(.startRide, WatchRideContext(live: true)), .requestStart)
        XCTAssertEqual(decide(.startRide, WatchRideContext(live: true, recording: true)), .reply(.recording))
        XCTAssertEqual(decide(.startRide, WatchRideContext(live: true, busy: true)),
                       .reply(.refused("iPhone is busy. Try again.")))
        XCTAssertEqual(decide(.startRide, WatchRideContext(busy: true)),
                       .reply(.refused("iPhone is busy. Try again.")))
        XCTAssertEqual(decide(.endRide, WatchRideContext(live: true)), .reply(.idle))
        XCTAssertEqual(decide(.endRide, WatchRideContext(live: true, recording: true)), .requestFinish)
        XCTAssertEqual(decide(.endRide, WatchRideContext(recording: true)), .requestFinish,
                       "A ride can be finished while the board link is down")
        XCTAssertEqual(decide(.endRide, WatchRideContext(live: true, recording: true, busy: true)), .reply(.finishing))
        for kind in [WatchCommandKind.startRide, .endRide] {
            XCTAssertEqual(decide(kind, WatchRideContext(demo: true, live: true, recording: true)),
                           .reply(.refused("Demo mode on iPhone")))
        }
    }

    // MARK: Ride link

    func testWatchJoinsPhoneRideOnlyWhenEnabledRecentAndInForeground() {
        let now = Date.now
        var settings = WatchDashboard()
        let ride = now.addingTimeInterval(-20)
        var link = WatchRideLink()
        XCTAssertEqual(link.observe(packet(at: now, rideStart: ride), at: now, workoutRunning: false, foreground: true),
                       .none, "Auto-start is off by default")
        settings.startsWithPhoneRide = true
        let enabled = packet(at: now, rideStart: ride, dashboard: settings)
        XCTAssertEqual(link.observe(enabled, at: now, workoutRunning: false, foreground: false), .none)
        XCTAssertEqual(link.observe(enabled, at: now.addingTimeInterval(9), workoutRunning: false, foreground: true),
                       .none, "Cached packets never start a workout")
        let old = packet(at: now, rideStart: now.addingTimeInterval(-700), dashboard: settings)
        XCTAssertEqual(link.observe(old, at: now, workoutRunning: false, foreground: true), .none)
        XCTAssertEqual(link.observe(enabled, at: now, workoutRunning: false, foreground: true), .startWorkout)
        XCTAssertEqual(link.observe(enabled, at: now, workoutRunning: false, foreground: true), .none,
                       "The same ride is joined once")
    }

    func testEndingOnEitherDeviceEndsBothButNotAWatchOnlyRide() {
        let now = Date.now
        let ride = now.addingTimeInterval(-60)
        var link = WatchRideLink()
        XCTAssertEqual(link.observe(packet(at: now), at: now, workoutRunning: true, foreground: true), .none,
                       "A watch-only ride keeps going when the phone has no ride")
        XCTAssertEqual(link.observe(packet(at: now, rideStart: ride), at: now, workoutRunning: true, foreground: false), .none)
        XCTAssertEqual(link.linkedRide, ride)
        let stale = packet(at: now.addingTimeInterval(-20))
        XCTAssertEqual(link.observe(stale, at: now, workoutRunning: true, foreground: false), .none)
        let offline = packet(at: now, connected: false, rideStart: ride)
        XCTAssertEqual(link.observe(offline, at: now, workoutRunning: true, foreground: false), .none,
                       "A board link drop is not the end of the phone ride")
        XCTAssertEqual(link.observe(packet(at: now.addingTimeInterval(1)), at: now.addingTimeInterval(1),
                                    workoutRunning: true, foreground: false), .endWorkout)
        XCTAssertNil(link.linkedRide)

        var late = WatchRideLink()
        XCTAssertEqual(late.observe(packet(at: now, rideStart: ride), at: now, workoutRunning: true, foreground: false), .none)
        XCTAssertEqual(late.observe(packet(at: now.addingTimeInterval(1)), at: now.addingTimeInterval(90),
                                    workoutRunning: true, foreground: false), .endWorkout,
                       "A ride-ended packet sent after the link ends the workout even when delivered late")
        var unlinked = WatchRideLink()
        XCTAssertEqual(unlinked.observe(packet(at: now.addingTimeInterval(1)), at: now.addingTimeInterval(90),
                                        workoutRunning: true, foreground: false), .none)

        var settings = WatchDashboard()
        settings.startsWithPhoneRide = true
        var ended = WatchRideLink()
        ended.workoutEnded(phoneRide: ride)
        XCTAssertEqual(ended.observe(packet(at: now, rideStart: ride, dashboard: settings), at: now,
                                     workoutRunning: false, foreground: true), .none,
                       "A ride the rider ended on the watch is not rejoined")
    }

    func testPhoneLaunchesWatchWorkoutOncePerPhoneStartedRide() {
        let now = Date.now
        var auto = WatchAutoStart()
        XCTAssertFalse(auto.observe(rideStart: nil, enabled: true, at: now))
        XCTAssertFalse(auto.observe(rideStart: now, enabled: false, at: now))
        XCTAssertFalse(auto.observe(rideStart: now, enabled: true, at: now), "Already seen while disabled")
        let second = now.addingTimeInterval(600)
        XCTAssertTrue(auto.observe(rideStart: second, enabled: true, at: second))
        XCTAssertFalse(auto.observe(rideStart: second, enabled: true, at: second))
        let third = now.addingTimeInterval(1200)
        auto.watchRequestedStart(at: third)
        XCTAssertFalse(auto.observe(rideStart: third, enabled: true, at: third.addingTimeInterval(4)),
                       "The watch already runs a workout for its own ride")
        let fourth = now.addingTimeInterval(1800)
        XCTAssertTrue(auto.observe(rideStart: fourth, enabled: true, at: fourth))
    }

    // MARK: Settings

    func testOlderDashboardDecodesWithDefaultsAndResetStaysEqual() throws {
        let saved = Data("""
        {"main":"battery","left":"speed","right":"trip","accent":"mint","showIcons":false,
         "showSetup":true,"firstPage":"gps","rightIcon":"star.fill"}
        """.utf8)
        var layout = try JSONDecoder().decode(WatchDashboard.self, from: saved)
        XCTAssertEqual(layout.main, .battery)
        XCTAssertEqual(layout.openingPage, .gps)
        XCTAssertEqual(layout.pages, WatchDashboard.defaultPages)
        XCTAssertFalse(layout.startsWithPhoneRide)
        XCTAssertTrue(layout.savesToHealth)
        XCTAssertTrue(layout.showsHeartRate)
        XCTAssertEqual(layout.complication, .battery)
        layout.startsWithPhoneRide = true
        layout.savesToHealth = false
        layout.showsHeartRate = false
        layout.complication = .range
        layout.pages = [.dashboard, .ride]
        let round = try JSONDecoder().decode(WatchDashboard.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(round, layout)

        var reset = WatchDashboard()
        reset.startsWithPhoneRide = true
        reset.startsWithPhoneRide = false
        reset.savesToHealth = false
        reset.savesToHealth = true
        reset.complication = .odometer
        reset.complication = .battery
        reset.pages = [.board]
        reset.pages = WatchDashboard.defaultPages
        XCTAssertEqual(reset, WatchDashboard())
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(reset), as: UTF8.self).contains("pageOrder"))
    }

    /// An older Watch app's schema. Its WatchPage has no Ride case and
    /// its receiver drops a packet that fails to decode.
    private struct OlderDashboard: Decodable {
        enum Page: String, Decodable { case board, gps, dashboard }
        var firstPage: Page?
        var main: WatchMetric
        var left: WatchMetric
        var right: WatchMetric
        var mainIcon: String?
        var leftIcon: String?
        var rightIcon: String?
        var accent: WatchAccent
        var showIcons: Bool
        var showSetup: Bool
    }

    private struct OlderPacket: Decodable {
        let sentAt: Date
        let connected: Bool
        let recording: Bool
        let dashboard: OlderDashboard
        let setup: String
        let readings: [WatchMetric: WatchReading]
        var gpsSpeed: WatchReading?
        var gpsAccuracy: String?
        var gpsHint: String?
    }

    func testRideOpeningPageStillDecodesOnAnOlderWatch() throws {
        let now = Date.now
        for page in WatchPage.allCases {
            var layout = WatchDashboard()
            layout.openingPage = page
            let data = try JSONEncoder().encode(packet(at: now, dashboard: layout))
            let old = try JSONDecoder().decode(OlderPacket.self, from: data)
            XCTAssertEqual(old.dashboard.firstPage?.rawValue, page == .ride || page == .board ? nil : page.rawValue)
            XCTAssertEqual(old.readings[.battery]?.value, "82", "The old Watch keeps its readings")
            let current = try JSONDecoder().decode(WatchPacket.self, from: data)
            XCTAssertEqual(current.dashboard.openingPage, page)
            XCTAssertEqual(current.dashboard, layout)
        }
        // A dashboard saved by an earlier version kept Ride in the old key. It still opens on
        // Ride, and is written back in the form older Watches accept.
        let early = Data(#"{"main":"speed","left":"battery","right":"odometer","accent":"orange","showIcons":true,"showSetup":true,"firstPage":"ride"}"#.utf8)
        let migrated = try JSONDecoder().decode(WatchDashboard.self, from: early)
        XCTAssertEqual(migrated.openingPage, .ride)
        let rewritten = try JSONEncoder().encode(migrated)
        XCTAssertNil(try JSONDecoder().decode(OlderDashboard.self, from: rewritten).firstPage)
        XCTAssertEqual(try JSONDecoder().decode(WatchDashboard.self, from: rewritten).openingPage, .ride)
    }

    func testPagesKeepRideControlsAndOpenToAVisiblePage() {
        var layout = WatchDashboard()
        layout.pages = [.gps, .gps, .board]
        XCTAssertEqual(layout.pages, [.gps, .board, .ride])
        layout.pages = []
        XCTAssertEqual(layout.pages, WatchDashboard.defaultPages)
        layout.pages = [.dashboard]
        XCTAssertEqual(layout.pages, [.dashboard, .ride])
        XCTAssertEqual(layout.startPage, .dashboard, "Board is hidden, so open to the first reading page")
        layout.openingPage = .ride
        XCTAssertEqual(layout.startPage, .ride)
        layout.pages = [.ride]
        layout.openingPage = .gps
        XCTAssertEqual(layout.startPage, .ride)
    }

    func testPreferencesCarryWatchSettingsAcrossSaves() throws {
        var prefs = Preferences()
        prefs.watchLayout.startsWithPhoneRide = true
        prefs.watchLayout.pages = [.board, .ride, .dashboard]
        prefs.watchLayout.complication = .odometer
        let saved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs))
        XCTAssertEqual(saved.watchLayout, prefs.watchLayout)
        XCTAssertTrue(saved.valid)
    }

    // MARK: Packets and persistence

    func testOlderPacketsDecodeAndStaleSpeedNeverShows() throws {
        let now = Date.now
        let current = packet(at: now, rideStart: now.addingTimeInterval(-30))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
        json["rideStart"] = nil
        let legacy = try JSONDecoder().decode(WatchPacket.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(legacy.rideStart)

        XCTAssertEqual(current.reading(.speed, at: now).value, "12.0")
        XCTAssertEqual(current.reading(.speed, at: now.addingTimeInterval(3)), .missing)
        XCTAssertNil(current.lastKnown(.speed), "Speed is never shown as last known")
        XCTAssertNil(current.lastKnown(.ride))
        XCTAssertEqual(current.lastKnown(.battery)?.value, "82")
        XCTAssertEqual(current.lastKnown(.odometer)?.value, "327.4")
        XCTAssertNil(packet(at: now, connected: false).lastKnown(.battery))
        XCTAssertTrue(current.isRecent(at: now.addingTimeInterval(7)))
        XCTAssertFalse(current.isRecent(at: now.addingTimeInterval(8)))
        XCTAssertFalse(current.isRecent(at: now.addingTimeInterval(-6)))
    }

    func testWatchStoreRestoresLastPacketsAndThrottlesLiveWrites() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date.now
        var store = WatchPacketStore(defaults: defaults)
        XCTAssertNil(store.load().latest)
        let first = packet(at: now)
        store.save(first, readings: first, at: now)
        let second = packet(at: now.addingTimeInterval(1))
        XCTAssertFalse(store.needsSave(second, at: now.addingTimeInterval(1)))
        store.save(second, readings: second, at: now.addingTimeInterval(1))
        XCTAssertEqual(WatchPacketStore(defaults: defaults).load().latest, first)
        let offline = packet(at: now.addingTimeInterval(2), connected: false)
        XCTAssertTrue(store.needsSave(offline, at: now.addingTimeInterval(2)), "State changes save at once")
        store.save(offline, readings: second, at: now.addingTimeInterval(2))
        let restored = WatchPacketStore(defaults: defaults).load()
        XCTAssertEqual(restored.latest, offline)
        XCTAssertEqual(restored.readings, second)
        XCTAssertEqual(restored.latest?.reading(.speed, at: .now), .missing)
        XCTAssertTrue(store.needsSave(offline, at: now.addingTimeInterval(17)))

        defaults.set(Data("not json".utf8), forKey: WatchPacketStore.latestKey)
        XCTAssertNil(WatchPacketStore(defaults: defaults).load().latest)
        defaults.set(try JSONEncoder().encode(offline), forKey: WatchPacketStore.readingsKey)
        XCTAssertNil(WatchPacketStore(defaults: defaults).load().readings, "Readings need a connected packet")
    }

    // MARK: Complications

    func testComplicationSummaryComesFromLastConnectedReadings() throws {
        let now = Date.now
        var settings = WatchDashboard()
        settings.accent = .blue
        settings.complication = .range
        let summary = try XCTUnwrap(WatchComplication(readings: packet(at: now, rideStart: now), settings: settings))
        XCTAssertEqual(summary.battery, 82)
        XCTAssertEqual(summary.range, "6.8")
        XCTAssertEqual(summary.odometer, "327.4")
        XCTAssertEqual(summary.unit, "mi")
        XCTAssertEqual(summary.asOf, now)
        XCTAssertTrue(summary.riding)
        XCTAssertEqual(summary.focus, .range)
        XCTAssertEqual(summary.accent, .blue)
        XCTAssertFalse(summary.isStale(at: now.addingTimeInterval(29 * 60)))
        XCTAssertTrue(summary.isStale(at: now.addingTimeInterval(30 * 60)))
        XCTAssertNil(WatchComplication(readings: packet(at: now, connected: false), settings: settings))
        XCTAssertNil(WatchComplication(readings: packet(at: now, readings: [:]), settings: settings))
        XCTAssertNil(WatchComplication(readings: nil, settings: settings))
        XCTAssertEqual(WatchComplication(battery: 140, range: nil, odometer: nil, unit: "", asOf: now, riding: false,
                                         accent: .orange, focus: .battery).battery, 100)

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        summary.save(to: defaults)
        XCTAssertEqual(WatchComplication.load(from: defaults), summary)
        XCTAssertNil(WatchComplication.load(from: nil))
    }

    func testComplicationReloadsStayWithinWidgetBudget() {
        let now = Date.now
        func summary(_ battery: Int, riding: Bool = false, focus: WatchComplicationFocus = .battery,
                     at time: Date) -> WatchComplication {
            WatchComplication(battery: battery, range: "6.8", odometer: "327.4", unit: "mi", asOf: time,
                              riding: riding, accent: .orange, focus: focus)
        }
        var policy = ComplicationReloadPolicy()
        XCTAssertTrue(policy.shouldReload(summary(82, at: now), at: now, foreground: false))
        XCTAssertFalse(policy.shouldReload(summary(82, at: now.addingTimeInterval(5)), at: now.addingTimeInterval(5),
                                           foreground: false), "Only the time changed")
        XCTAssertFalse(policy.shouldReload(summary(81, at: now.addingTimeInterval(60)), at: now.addingTimeInterval(60),
                                           foreground: false))
        XCTAssertTrue(policy.shouldReload(summary(77, at: now.addingTimeInterval(90)), at: now.addingTimeInterval(90),
                                          foreground: false), "A five point drop reloads")
        XCTAssertTrue(policy.shouldReload(summary(77, riding: true, at: now.addingTimeInterval(91)),
                                          at: now.addingTimeInterval(91), foreground: false))
        XCTAssertFalse(policy.shouldReload(summary(76, riding: true, at: now.addingTimeInterval(120)),
                                           at: now.addingTimeInterval(120), foreground: true))
        XCTAssertTrue(policy.shouldReload(summary(76, riding: true, at: now.addingTimeInterval(160)),
                                          at: now.addingTimeInterval(160), foreground: true))
        XCTAssertTrue(policy.shouldReload(summary(76, riding: true, focus: .range, at: now.addingTimeInterval(161)),
                                          at: now.addingTimeInterval(161), foreground: false))

        // A two hour ride losing one point every two minutes reloads at most every 20 minutes
        // or each five points: far below WidgetKit's 40 to 70 daily refreshes.
        var ride = ComplicationReloadPolicy()
        var reloads = 0
        for minute in stride(from: 0, through: 120, by: 2) {
            let time = now.addingTimeInterval(Double(minute) * 60)
            if ride.shouldReload(summary(100 - minute / 2, riding: true, at: time), at: time, foreground: false) {
                reloads += 1
            }
        }
        XCTAssertLessThanOrEqual(reloads, 14)
    }

    func testComplicationTransfersKeepAReserveAndSendTheDisconnectSnapshot() {
        let now = Date.now
        func summary(_ battery: Int, at time: Date) -> WatchComplication {
            WatchComplication(battery: battery, range: nil, odometer: "10", unit: "mi", asOf: time,
                              riding: false, accent: .orange, focus: .battery)
        }
        var policy = ComplicationTransferPolicy()
        XCTAssertFalse(policy.shouldSend(summary(80, at: now), at: now, enabled: false, remaining: 50))
        XCTAssertFalse(policy.shouldSend(summary(80, at: now), at: now, enabled: true, remaining: 5))
        XCTAssertTrue(policy.shouldSend(summary(80, at: now), at: now, enabled: true, remaining: 50))
        XCTAssertFalse(policy.shouldSend(summary(79, at: now.addingTimeInterval(60)), at: now.addingTimeInterval(60),
                                         enabled: true, remaining: 49))
        XCTAssertTrue(policy.shouldSend(summary(79, at: now.addingTimeInterval(61)), at: now.addingTimeInterval(61),
                                        enabled: true, remaining: 49, force: true))
        XCTAssertFalse(policy.shouldSend(summary(78, at: now.addingTimeInterval(120)), at: now.addingTimeInterval(120),
                                         enabled: true, remaining: 48))
        XCTAssertTrue(policy.shouldSend(summary(78, at: now.addingTimeInterval(1900)), at: now.addingTimeInterval(1900),
                                        enabled: true, remaining: 48))
        XCTAssertTrue(policy.shouldSend(summary(70, at: now.addingTimeInterval(1910)), at: now.addingTimeInterval(1910),
                                        enabled: true, remaining: 47))
        XCTAssertFalse(policy.shouldSend(summary(60, at: now.addingTimeInterval(1920)), at: now.addingTimeInterval(1920),
                                         enabled: true, remaining: 5, force: true))
    }

    // MARK: Delivery

    func testLiveDeliveryResetsWhenUnreachableAndSendsRideChangesAtOnce() {
        let now = Date.now
        let start = ContinuousClock.now
        var live = WatchLiveDelivery()
        let idle = packet(at: now)
        XCTAssertEqual(live.next(idle, at: start, reachable: true, requested: false, lowPower: true), .send)
        let next = packet(at: now.addingTimeInterval(0.5))
        XCTAssertEqual(live.next(next, at: start + .milliseconds(500), reachable: true, requested: false, lowPower: true),
                       .schedule(start + .seconds(2)), "Low Power Mode spaces live sends two seconds apart")
        let riding = packet(at: now.addingTimeInterval(0.6), rideStart: now)
        XCTAssertEqual(live.next(riding, at: start + .milliseconds(600), reachable: true, requested: false, lowPower: true),
                       .send, "A ride starting is sent at once")
        XCTAssertEqual(live.next(riding, at: start + .milliseconds(700), reachable: false, requested: true, lowPower: false),
                       .idle)
        XCTAssertEqual(live.next(riding, at: start + .milliseconds(800), reachable: true, requested: false, lowPower: false),
                       .send, "After reachability returns the latest packet goes at once")
    }

    // MARK: Transit packet (S21 §3.7.3 item 5)

    /// The largest transit packet the phone can send, with every new field full, fits 8 KiB at version 1. A Watch
    /// still on the decoder from build 20 reads it and ignores the new fields; today's decoder reads an old phone's packet.
    func testTransitPacketFitsAndOldDecoderIgnoresNewFields() throws {
        let long = WatchNav.clip(String(repeating: "Wwwwwwww ", count: 20))
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        var nav = WatchNav(trip: UUID(), sequence: Int64(Int32.max), sentAt: at, validUntil: at + 30, ended: false, leg: .transit,
                           title: long, symbol: "tram.fill", distance: long, text: long, status: long, progress: 1,
                           tap: .init(id: long, kind: .alert))
        nav.path = (0..<WatchNav.maximumPoints).map { WatchNav.Point(lat: 40.123456789 + Double($0) / 1e4, lon: -73.987654321) }
        nav.position = nav.path.last
        nav.transit = .init(line: long, board: long, exit: long, stops: 99, stopsLeft: 98, action: "Board", toward: long,
                            departs: at + 360, source: "live boarding", next: long)
        nav.transit?.arrives = at + 2400
        let data = try nav.encoded()
        XCTAssertLessThanOrEqual(data.count, WatchNav.maximumBytes)
        XCTAssertEqual(WatchNav.version, 1, "Still version 1: only optional fields were added")

        let old = try JSONDecoder().decode(OldWatchNav.self, from: data)
        XCTAssertEqual(old.version, 1)
        XCTAssertEqual(old.transit?.line, long)
        XCTAssertEqual(old.transit?.stops, 99)
        XCTAssertEqual(old.transit?.stopsLeft, 98)
        XCTAssertEqual(old.tap?.kind, .alert)

        var inbox = WatchNavInbox()
        XCTAssertEqual(inbox.receive(data, now: at + 1), .alert, "Today’s Watch takes it and taps once")
        XCTAssertEqual(inbox.current?.transit?.source, "live boarding")

        // A phone from before S21 sends none of the new fields.
        let older = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: older, as: UTF8.self).contains("action"))
        let decoded = try JSONDecoder().decode(WatchNav.self, from: older)
        XCTAssertEqual(decoded.transit, WatchNav.Transit(line: long, board: long, exit: long, stops: 99, stopsLeft: 98))
    }

    /// The Watch shows what to do first, then the line and where it goes, then the time with its source word, where to
    /// get off and stops left. A phone from before S21 sends no action and the line leads as before.
    func testWatchShowsActionFirstAndSourceWord() {
        let departs = Date(timeIntervalSince1970: 1_797_000_000)
        let time = departs.formatted(date: .omitted, time: .shortened)
        let transit = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: nil, action: "Board",
                                       toward: "8 Av", departs: departs, source: "scheduled", next: "1 Av")
        XCTAssertEqual(transit.rows(stopsLeft: nil),
                       ["Board", "L toward 8 Av", "\(time) · scheduled", "Get off at 14 St–Union Sq", "3 stops total", "Next: 1 Av"])
        var live = transit
        live.action = "Exit"
        live.source = "live"
        XCTAssertEqual(live.rows(stopsLeft: 1), ["Exit", "L toward 8 Av", "\(time) · live", "Get off at 14 St–Union Sq", "1 stop left", "Next: 1 Av"])
        // Aboard, the useful time is the arrival, in the phone's words for its source.
        let arrives = departs + 30 * 60
        let arrival = arrives.formatted(date: .omitted, time: .shortened)
        live.arrives = arrives
        XCTAssertEqual(live.rows(stopsLeft: 1)[2], "Arrive \(arrival) · live")
        var boarding = live
        boarding.source = "live boarding"
        XCTAssertEqual(boarding.rows(stopsLeft: 1)[2], "Arrive \(arrival) · scheduled", "The feed had no arrival time")
        boarding.action = "Board"
        XCTAssertEqual(boarding.rows(stopsLeft: nil)[2], "\(time) · live · arrival scheduled", "Before boarding, the departure")
        // A next stop from the timetable alone is an estimate; a swapped line goes "to".
        var estimate = transit
        estimate.next = nil
        estimate.nextAbout = "1 Av"
        XCTAssertEqual(estimate.rows(stopsLeft: nil).last, "Next stop about 1 Av")
        var swapped = transit
        swapped.toward = nil
        swapped.to = "14 St–Union Sq"
        XCTAssertEqual(swapped.rows(stopsLeft: nil)[1], "L to 14 St–Union Sq")
        let old = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: 2)
        XCTAssertEqual(old.rows(stopsLeft: 2), ["L", "Get off at 1 Av", "2 stops left"])
    }

    /// The card as NavigationPage lays it out: beside the line's badge goes where it heads, "toward" its terminal or,
    /// for a line the feed swapped in, "to" the stop to get off.
    /// The time stays under it, and VoiceOver reads every row as words.
    func testTheTransitCardSaysWhereTheLineGoes() {
        let departs = Date(timeIntervalSince1970: 1_797_000_000)
        let time = departs.formatted(date: .omitted, time: .shortened)
        var transit = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: nil, action: "Board",
                                       toward: "8 Av", departs: departs, source: "scheduled")
        XCTAssertEqual(transit.card(stopsLeft: nil),
                       .init(action: "Board", beside: "toward 8 Av", details: ["\(time) · scheduled", "Get off at 14 St–Union Sq", "3 stops total"],
                             spoken: "Board, L toward 8 Av, \(time), scheduled, Get off at 14 St–Union Sq, 3 stops total"))
        transit.toward = nil
        transit.to = "14 St–Union Sq"
        XCTAssertEqual(transit.card(stopsLeft: nil).beside, "to 14 St–Union Sq")
        XCTAssertEqual(transit.card(stopsLeft: nil).details.first, "\(time) · scheduled")
        // A phone from before S21 names neither: the stop to get off goes beside the badge, as before.
        let old = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "1 Av", stops: 3, stopsLeft: 2)
        XCTAssertEqual(old.card(stopsLeft: 2), .init(action: nil, beside: "Get off at 1 Av", details: ["2 stops left"],
                                                     spoken: "L, Get off at 1 Av, 2 stops left"))
    }

    /// An aged card aboard with no arrival shows no time at all, never the departure already past; before boarding it
    /// says when the run leaves, in the phone's words.
    func testAnAgedCardAboardNeverShowsThePastDeparture() {
        let departs = Date(timeIntervalSince1970: 1_797_000_000)
        let ride = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: nil, action: "Ride",
                                    toward: "8 Av", departs: departs, source: "live boarding")
        XCTAssertEqual(ride.aged(asOf: departs + 60, now: departs + 400).rows(stopsLeft: nil),
                       ["L toward 8 Av", "Get off at 14 St–Union Sq", "3 stops total"])
        var board = ride
        board.action = "Board"
        let clock = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
        XCTAssertEqual(board.aged(asOf: departs - 420, now: departs - 60).rows(stopsLeft: nil)[1],
                       "about \(clock(departs)) · last seen 6 min ago")
    }

    /// With the phone suspended or out of reach, the Watch's live time expires as the phone's would.
    /// After that it shows an aged estimate in the phone's words, "about" the time and when it was last seen, counting
    /// on by the minute, and no action, source or next stop, so an old "Exit" or "live" is never taken as current. A
    /// phone silent as long ages scheduled times too.
    func testTheWatchShowsAnAgedEstimateOnceItsTimesExpire() throws {
        XCTAssertEqual(WatchNav.Transit.feedLife, LiveTransit.staleAfter)
        let sent = Date(timeIntervalSince1970: 1_797_000_000)
        let fetched = sent - 60
        let arrives = sent + 10 * 60
        let clock = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
        var aboard = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: 2, action: "Exit",
                                      toward: "8 Av", departs: sent - 5 * 60, source: "live", next: "1 Av", arrives: arrives)
        aboard.fetched = fetched
        var nav = WatchNav(trip: UUID(), sequence: 1, sentAt: sent, validUntil: sent + 30, leg: .transit, title: "Ride the L",
                           symbol: "tram.fill", text: "Ride the L", progress: 0.5, transit: aboard)
        let expires = fetched + LiveTransit.staleAfter
        XCTAssertEqual(nav.transitExpires, expires)
        XCTAssertEqual(nav.shownTransit(at: expires - 1), aboard, "Live until the feed expires")
        let aged = try XCTUnwrap(nav.shownTransit(at: expires))
        XCTAssertNil(aged.action, "No Exit from an old time")
        XCTAssertEqual(aged.rows(stopsLeft: nil),
                       ["L toward 8 Av", "Arrive about \(clock(arrives)) · last seen 5 min ago", "Get off at 14 St–Union Sq", "3 stops total"])
        XCTAssertEqual(nav.shownTransit(at: fetched + 7 * 60 + 59)?.rows(stopsLeft: nil)[1],
                       "Arrive about \(clock(arrives)) · last seen 7 min ago")
        // The card redraws when the distance ages, when the times expire, and each minute after.
        let redraws = nav.redraws
        XCTAssertEqual(Array(redraws.prefix(4)), [sent + 30, expires, fetched + 6 * 60, fetched + 7 * 60])
        XCTAssertEqual(redraws, redraws.sorted())

        // Before boarding, the departure; scheduled times age with the phone's silence.
        var waiting = aboard
        waiting.action = "Board"
        waiting.source = "scheduled"
        waiting.fetched = nil
        nav.transit = waiting
        XCTAssertEqual(nav.transitExpires, sent + LiveTransit.staleAfter)
        XCTAssertEqual(nav.shownTransit(at: sent + LiveTransit.staleAfter - 1), waiting)
        XCTAssertEqual(nav.shownTransit(at: sent + LiveTransit.staleAfter)?.rows(stopsLeft: nil),
                       ["L toward 8 Av", "about \(clock(sent - 5 * 60)) · last seen 5 min ago", "Get off at 14 St–Union Sq", "3 stops total"])
    }

    /// Once the phone's own live time is too old, it sends no source word, the time and when it was
    /// fetched. The Watch shows that as an aged estimate at once, never with a bare time that reads as current.
    func testAPhonesAgedTimeShowsAsAnEstimateOnTheWatch() throws {
        let sent = Date(timeIntervalSince1970: 1_797_000_000)
        let fetched = sent - 6 * 60
        let arrives = sent + 10 * 60
        var transit = WatchNav.Transit(line: "L", board: "Bedford Av", exit: "14 St–Union Sq", stops: 3, stopsLeft: nil, action: "Ride",
                                       toward: "8 Av", departs: sent - 9 * 60, source: nil, arrives: arrives)
        transit.fetched = fetched
        let nav = WatchNav(trip: UUID(), sequence: 1, sentAt: sent, validUntil: sent + 30, leg: .transit, title: "Ride the L",
                           symbol: "tram.fill", text: "Ride the L", progress: 0.5, transit: transit)
        XCTAssertEqual(try XCTUnwrap(nav.shownTransit(at: sent)).card(stopsLeft: nil).details.first,
                       "Arrive about \(arrives.formatted(date: .omitted, time: .shortened)) · last seen 6 min ago")
    }
}

#if DEBUG && targetEnvironment(simulator)
extension WatchTests {
    @MainActor
    private func session() throws -> (BoardSession, () -> Void) {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (BoardSession(defaults: store), { store.removePersistentDomain(forName: suite) })
    }

    /// Release20-Rides L1: the answer a Watch start gets is the one the app gives, through the ride connection, not a
    /// branch the app never reached.
    @MainActor
    func testAWatchStartWithNoLiveLinkGoesThroughTheRideConnection() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let (other, cleanupOther) = try self.session()
        defer { cleanupOther() }
        let expected = try XCTUnwrap(other.startRideFromWatch(), "The app's own path answers")
        XCTAssertEqual(session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now)), expected)
        XCTAssertEqual(WatchCommandPolicy.decide(.startRide, context: WatchRideContext()),
                       .reply(.refused("Connect board on iPhone")), "No reconnect decision the app never takes")
    }

    @MainActor
    func testWatchStartWhileDisconnectedNeverConnects() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        let reply = session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now))
        XCTAssertEqual(reply.outcome, .refused, "No saved trusted board: nothing to connect to")
        XCTAssertEqual(session.state, .offline)
        XCTAssertNil(session.active)
        XCTAssertEqual(session.handleWatch(WatchCommand(kind: .endRide, issuedAt: .now)), .idle)
    }

    @MainActor
    func testWatchCommandsAreRefusedInDemo() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        session.preview()
        XCTAssertTrue(session.demo)
        let reply = session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now))
        XCTAssertEqual(reply, .refused("Demo mode on iPhone"))
        XCTAssertNil(session.active)
    }

    @MainActor
    func testWatchCommandsOnAConnectedBoardUseTheRideBoundaryOnly() throws {
        let (session, cleanup) = try session()
        defer { cleanup() }
        var packets: [WatchPacket] = []
        session.onWatchPacket = { packets.append($0) }
        session.simulateConnection(board: .demo, id: UUID())
        let writable = session.writable
        // The simulated link has no odometer characteristic, so the fresh read the boundary needs
        // is unavailable and nothing starts.
        let refused = session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now))
        XCTAssertEqual(refused, .refused("Couldn’t start. Check iPhone."))
        XCTAssertNil(session.active)
        session.message = nil

        session.beginRide()
        let ride = try XCTUnwrap(session.active)
        XCTAssertEqual(packets.last?.rideStart, ride.start)
        XCTAssertEqual(session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now)), .recording)
        XCTAssertEqual(session.active?.id, ride.id, "An existing ride is not restarted")

        let end = session.handleWatch(WatchCommand(kind: .endRide, issuedAt: .now))
        XCTAssertEqual(end, .saved)
        XCTAssertNil(session.active)
        XCTAssertEqual(session.prefs.rides.first?.id, ride.id)
        XCTAssertNil(packets.last?.rideStart)
        XCTAssertEqual(session.writable, writable, "Watch commands never change write access")
        XCTAssertEqual(session.state, .live)
    }

    @MainActor
    func testWatchStartForSavedBoardAsksForReadOnlyRideConnection() throws {
        func offlineSavedBoard() throws -> (BoardSession, () -> Void) {
            let (session, cleanup) = try self.session()
            session.simulateConnection(board: .demo, id: UUID())
            session.autoConnect = true
            session.disconnect()
            XCTAssertEqual(session.state, .offline)
            return (session, cleanup)
        }
        let (session, cleanup) = try offlineSavedBoard()
        defer { cleanup() }
        let (other, cleanupOther) = try offlineSavedBoard()
        defer { cleanupOther() }
        let writable = session.writable
        XCTAssertEqual(session.handleWatch(WatchCommand(kind: .startRide, issuedAt: .now)), other.startRideFromWatch(),
                       "The ride connection the Dashboard uses")
        XCTAssertEqual(session.writable, writable, "Read-only")
        XCTAssertNil(session.active)
    }
}
#endif

extension WatchTests {
    // MARK: Trip workouts

    func testTripWorkoutsAreOnByDefaultAndForOldSettings() throws {
        XCTAssertTrue(WatchDashboard().tracksTrips)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(WatchDashboard())) as? [String: Any])
        json["tripWorkouts"] = nil
        let old = try JSONDecoder().decode(WatchDashboard.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertTrue(old.tracksTrips, "A dashboard saved before the setting reads On")
        var off = WatchDashboard()
        off.tracksTrips = false
        XCTAssertFalse(try JSONDecoder().decode(WatchDashboard.self, from: JSONEncoder().encode(off)).tracksTrips)
        off.tracksTrips = true
        XCTAssertEqual(off, WatchDashboard(), "On is stored as nil, so a reset dashboard still equals the default")
    }

    private func nav(_ trip: UUID, _ sequence: Int64, ended: Bool = false, workout: Bool? = true, tap: WatchNav.Tap? = nil,
                     at: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> WatchNav {
        var nav = WatchNav(trip: trip, sequence: sequence, sentAt: at, validUntil: at + 10, ended: ended, leg: .skate, title: "Skate",
                           symbol: "arrow.up", text: ended ? "Trip ended" : "Go", progress: 0, tap: tap)
        nav.workout = workout
        return nav
    }

    /// The end's own tap plays once, as the last thing the wrist feels of the trip.
    func testAnEndedTripTapsOnce() throws {
        var inbox = WatchNavInbox()
        let trip = UUID(), at = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(inbox.receive(try nav(trip, 1).encoded(), now: at))
        let end = nav(trip, 2, ended: true, tap: .init(id: "end", kind: .alert))
        XCTAssertNotNil(inbox.receive(try end.encoded(), now: at))
        XCTAssertNil(inbox.current)
        XCTAssertNil(inbox.receive(try end.encoded(), now: at), "Once")
        XCTAssertEqual(inbox.latest?.ended, true, "The controller still sees the end")
    }

    /// Resume reopens an ended trip under the same ID. Its newer packets are heard again, and its next end ends it;
    /// a packet older than the end, still in transit, stays out.
    func testAResumedTripIsHeardAgainAfterItsEnd() throws {
        var inbox = WatchNavInbox()
        let trip = UUID(), at = Date(timeIntervalSince1970: 1_800_000_000)
        _ = inbox.receive(try nav(trip, 10, at: at).encoded(), now: at)
        _ = inbox.receive(try nav(trip, 20, ended: true, tap: .init(id: "end", kind: .alert), at: at).encoded(), now: at)
        XCTAssertNil(inbox.receive(try nav(trip, 15, at: at).encoded(), now: at))
        XCTAssertNil(inbox.current, "An older packet can't bring it back")
        _ = inbox.receive(try nav(trip, 30, at: at + 60).encoded(), now: at + 60)
        XCTAssertEqual(inbox.current?.sequence, 30, "Resumed")
        XCTAssertEqual(inbox.latest?.ended, false, "The workout link sees it again")
        XCTAssertNotNil(inbox.receive(try nav(trip, 40, ended: true, tap: .init(id: "end", kind: .alert), at: at + 120).encoded(),
                                    now: at + 120), "Its next end taps")
        XCTAssertEqual(inbox.latest?.ended, true)
    }

}
