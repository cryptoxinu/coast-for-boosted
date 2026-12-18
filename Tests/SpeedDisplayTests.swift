import CoreLocation
import XCTest
@testable import Coast

final class SpeedDisplayTests: XCTestCase {
    func testWatchLocationKeepsOriginalExpiryAndNeverUsesGearing() throws {
        let now = Date.now
        let sample = GPSSpeed(mph: 10, accuracyMPH: 0.2, timestamp: now.addingTimeInterval(-2))
        for parts in [Parts(mm: 105, teeth: 68), Parts(mm: 85, teeth: 68), nil] {
            var prefs = Preferences(parts: parts)
            prefs.setup.calibration = 1.08
            for metric in [false, true] {
                prefs.metric = metric
                let speed = prefs.locationReading(sample)
                XCTAssertEqual(speed.value, prefs.number(10))
                XCTAssertEqual(speed.unit, metric ? "km/h" : "mph")
                XCTAssertEqual(speed.validUntil, sample.expiresAt)
                let packet = WatchPacket(sentAt: now, connected: true, recording: true,
                                         dashboard: WatchDashboard(), setup: prefs.setup.watchLabel,
                                         readings: [:], gpsSpeed: speed, gpsAccuracy: prefs.uncertainty(sample))
                XCTAssertTrue(packet.expirations.contains(sample.expiresAt))
                XCTAssertEqual(packet.liveGPS(at: now), speed)
                XCTAssertEqual(packet.liveGPS(at: sample.expiresAt), .missing)
                XCTAssertEqual(packet.reading(.speed, at: now), .missing)
                let data = try JSONEncoder().encode(packet)
                XCTAssertEqual(try JSONDecoder().decode(WatchPacket.self, from: data), packet)
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("latitude"))
            }
        }
    }

    func testGPSNeverAppearsForIdleDisconnectedOrFuturePackets() {
        let now = Date.now
        for (online, active) in [(true,false), (false,true), (false,false), (true,true)] {
            let packet = WatchPacket(sentAt: now, connected: online, recording: active,
                                     dashboard: WatchDashboard(), setup: "", readings: [:],
                                     gpsSpeed: WatchReading(value: "8", unit: "mph", validUntil: now.addingTimeInterval(3)))
            XCTAssertEqual(packet.liveGPS(at: now.addingTimeInterval(-1)), .missing)
            XCTAssertEqual(packet.liveGPS(at: now) != .missing, online && active)
        }
    }

    func testLegacyWatchDashboardAndPacketHaveSafeDefaults() throws {
        let old = WatchPacket(sentAt: .now, connected: true, recording: true, dashboard: WatchDashboard(),
                              setup: "80 mm", readings: [:])
        let bytes = try JSONEncoder().encode(old)
        let json = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(json.contains("gpsSpeed"))
        XCTAssertFalse(json.contains("firstPage"))
        let packet = try JSONDecoder().decode(WatchPacket.self, from: bytes)
        XCTAssertEqual(packet.liveGPS(at: old.sentAt), .missing)
        var layout = packet.dashboard
        XCTAssertEqual(layout.openingPage, .board)
        layout.openingPage = .gps
        let saved = try JSONEncoder().encode(layout)
        XCTAssertEqual(try JSONDecoder().decode(WatchDashboard.self, from: saved).openingPage, .gps)
        layout.openingPage = .board
        XCTAssertEqual(layout, WatchDashboard())
    }
}

extension SpeedDisplayTests {
    func testRefreshRespondsOnOriginalChannelWithoutRenewingSamples() throws {
        let now = Date.now
        let value = WatchReading(value: "13", unit: "mph", validUntil: now.addingTimeInterval(1))
        let packet = WatchPacket(sentAt: now, connected: true, recording: true, dashboard: WatchDashboard(),
                                 setup: "80 mm", readings: [.speed: value], gpsSpeed: value)
        XCTAssertTrue(try WatchPacket.reply(to: Data("unknown".utf8), latest: packet).isEmpty)
        XCTAssertTrue(try WatchPacket.reply(to: WatchPacket.refresh, latest: nil).isEmpty)
        let bytes = try WatchPacket.reply(to: WatchPacket.refresh, latest: packet)
        let reply = try JSONDecoder().decode(WatchPacket.self, from: bytes)
        XCTAssertEqual(reply, packet)
        XCTAssertEqual(reply.refreshKey(visible: true), now)
        XCTAssertNil(reply.refreshKey(visible: false))
        XCTAssertEqual(reply.liveGPS(at: value.validUntil), .missing)
        XCTAssertEqual(reply.reading(.speed, at: value.validUntil), .missing)
        let offline = WatchPacket(sentAt: now, connected: false, recording: false,
                                  dashboard: WatchDashboard(), setup: "", readings: [:])
        XCTAssertNil(offline.refreshKey(visible: true))
    }
}

#if DEBUG && targetEnvironment(simulator)
private final class LocationProbe: CLLocationManager {
    var starts = 0
    var stops = 0
    var access: CLAuthorizationStatus = .authorizedWhenInUse
    override var authorizationStatus: CLAuthorizationStatus { access }
    override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    override func startUpdatingLocation() { starts += 1 }
    override func stopUpdatingLocation() { stops += 1 }
}

extension SpeedDisplayTests {
    @MainActor
    func testGPSStartsOnlyAfterOptedInRideAndStopsOnFinishOrLoss() throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let probe = LocationProbe()
        var creations = 0
        let gps = RideGPS { creations += 1; return probe }
        let session = BoardSession(defaults: defaults, gps: gps)
        var packets: [WatchPacket] = []
        session.onWatchPacket = { packets.append($0) }
        session.prefs.useGPS = true
        session.beginRide()
        XCTAssertNil(session.active)
        session.message = nil
        let id = UUID()
        session.simulateConnection(board: .demo, id: id)
        XCTAssertEqual(creations, 0)
        XCTAssertFalse(gps.tracking)
        session.beginRide()
        XCTAssertNotNil(session.active)
        XCTAssertEqual(creations, 1)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertTrue(probe.allowsBackgroundLocationUpdates)
        session.enteredBackground()
        XCTAssertTrue(try XCTUnwrap(packets.last).recording)
        let now = Date.now
        let point = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0), altitude: 0,
                               horizontalAccuracy: 4, verticalAccuracy: 4, course: 30, courseAccuracy: 2,
                               speed: 4.4704, speedAccuracy: 0.2, timestamp: now)
        gps.locationManager(probe, didUpdateLocations: [point])
        let reply = try XCTUnwrap(packets.last)
        XCTAssertEqual(reply.liveGPS(at: reply.sentAt).value, session.prefs.number(10))
        XCTAssertEqual(reply.reading(.speed, at: reply.sentAt).value, session.prefs.number(0))
        XCTAssertTrue(session.writable.isEmpty)
        session.becameActive()
        session.endRide()
        XCTAssertFalse(gps.tracking)
        XCTAssertNil(probe.delegate)
        XCTAssertFalse(probe.allowsBackgroundLocationUpdates)
        XCTAssertEqual(probe.stops, 1)
        XCTAssertNil(packets.last?.gpsSpeed)
        let count = packets.count
        gps.locationManager(probe, didUpdateLocations: [point])
        XCTAssertEqual(packets.count, count)
        XCTAssertNil(gps.sample)
        session.beginRide()
        XCTAssertEqual(probe.starts, 2)
        probe.access = .denied
        gps.locationManagerDidChangeAuthorization(probe)
        XCTAssertFalse(probe.allowsBackgroundLocationUpdates)
        XCTAssertEqual(probe.stops, 2)
        XCTAssertNil(packets.last?.gpsSpeed)
        session.disconnect()
        XCTAssertNil(session.active)
        XCTAssertFalse(gps.tracking)
        XCTAssertFalse(try XCTUnwrap(packets.last).connected)
        XCTAssertNil(session.prefs.rides.first?.gpsMiles)
    }

    @MainActor
    func testNoLocationManagerWhenRecordingWithoutGPSOrUsingDemo() throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let gps = RideGPS { XCTFail("Location was requested"); return LocationProbe() }
        let session = BoardSession(defaults: defaults, gps: gps)
        session.simulateConnection(board: .demo, id: UUID())
        session.beginRide()
        XCTAssertNotNil(session.active)
        session.enteredBackground()
        session.becameActive()
        session.disconnect()
        session.preview()
        session.prefs.useGPS = true
        session.beginRide()
        XCTAssertNotNil(session.active)
        XCTAssertFalse(gps.tracking)
        session.disconnect()
    }
}
/// A forecast that answers at once, 4 °C every hour. No network.
private struct ColdForecast: ForecastSource {
    func hours(at spot: Spot, around date: Date) async throws -> ([WeatherHour], WeatherCredit) {
        let hours = (-6...6).map { WeatherHour(date: date.addingTimeInterval(Double($0) * 3600 - 60), celsius: 4) }
        return (hours, WeatherCredit(name: "Test", page: URL(string: "https://example.com")!))
    }
}

extension SpeedDisplayTests {
    /// Release 20 M5: Core Location had no recent fix when the ride started, so the start lookup found nothing. The ride's
    /// own first precise GPS fix, seconds later, looks the temperature up once, and the ride is tagged.
    @MainActor
    func testARideWithoutACachedFixTakesItsTemperatureFromItsOwnFirstGPSFix() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let probe = LocationProbe()
        let gps = RideGPS { probe }
        let session = BoardSession(defaults: defaults, gps: gps)
        session.weather = StartWeather.Source(forecast: BestForecast([ColdForecast()]), fix: { nil })
        session.prefs.useGPS = true
        session.simulateConnection(board: .demo, id: UUID())
        session.beginRide()
        let ride = try XCTUnwrap(session.active)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(session.active?.celsius, "No cached fix: the start lookup finds nothing")
        func fix(accuracy: Double) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 41.30, longitude: -72.92), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: 4, course: 30, courseAccuracy: 2,
                       speed: 4.4704, speedAccuracy: 0.2, timestamp: .now)
        }
        gps.locationManager(probe, didUpdateLocations: [fix(accuracy: 400)])
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(session.active?.celsius, "A coarse fix could be a cell tower")
        gps.locationManager(probe, didUpdateLocations: [fix(accuracy: 8)])
        let deadline = Date.now.addingTimeInterval(5)
        while session.active?.celsius == nil, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.active?.celsius, 4)
        session.endRide()
        XCTAssertEqual(session.prefs.rides.first { $0.id == ride.id }?.celsius, 4, "The saved ride is tagged")
        session.disconnect()
    }
}
#endif
