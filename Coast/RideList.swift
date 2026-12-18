import SwiftUI
import Charts
import UniformTypeIdentifiers

struct RideList: View {
    let session: BoardSession
    private var p: Preferences { session.prefs }
    @State private var deletion: UUID?
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        List {
            if p.rides.isEmpty {
                ContentUnavailableView("No rides yet", systemImage: "road.lanes",
                    description: Text("Your rides will appear here."))
            } else {
                Section {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout())
                    layout {
                        Metric(title: "Distance", amount: p.number(p.rides.reduce(0) { $0 + $1.miles }), unit: p.unit)
                        Metric(title: "Rides", amount: String(p.rides.count), unit: "")
                        Metric(title: "Top speed", amount: p.number(p.rides.map(\.peak).max()), unit: p.speedUnit)
                    }.padding(.vertical, 6)
                    Chart(p.rides.prefix(14)) { ride in
                        BarMark(x: .value("Day", ride.start, unit: .day), y: .value(p.unit, ride.miles * p.conversion))
                            .foregroundStyle(Color.ember.gradient).cornerRadius(4)
                    }.frame(height: 110).chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
                    NavigationLink { RideSummary(session: session) } label: {
                        Label("All rides", systemImage: "map")
                    }
                    .accessibilityIdentifier("allRides")
                } header: { Text(session.demo ? "Demo rides" : "All setups") }
                Section("Ride history") {
                    let trips = TripSummary.group(p.rides, trips: p.trips)
                    ForEach(p.rides) { ride in
                        NavigationLink { RideDetail(session: session, ride: ride) } label: {
                            HStack(spacing: 12) {
                                if !typeSize.isAccessibilitySize {
                                    RouteThumbnail(ride: ride, demo: session.demo && ride.source == "demo")
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("\(p.number(ride.miles, digits: 2)) \(p.unit)").font(.title3.bold())
                                        Spacer()
                                        Text(ride.start, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(summary(ride)).font(.caption.monospacedDigit()).foregroundStyle(Color.quiet)
                                    if let trip = ride.tripID.flatMap({ trips[$0] }) {
                                        // The newest leg carries the trip; the others say which leg they are.
                                        let text = trip.rides.last?.id == ride.id ? trip.text(p) : trip.position(of: ride)
                                        if let text {
                                            Label(text, systemImage: "tram.fill").font(.caption).foregroundStyle(Color.quiet)
                                                .accessibilityIdentifier("rideTrip")
                                        }
                                    }
                                }
                            }.padding(.vertical, 4)
                        }
                        .accessibilityIdentifier("rideRow")
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Delete", role: .destructive) { deletion = ride.id }
                        }
                    }
                }
                if session.calibrationSuggestion != nil
                    || p.lastCalibrationChange != nil {
                    Section("Calibration") { CalibrationCard(session: session) }
                }
                Section {
                    Menu {
                        ShareLink(item: RideDataFile(rides: p.rides, format: .csv), preview: SharePreview("Coast rides.csv")) {
                            Label("CSV", systemImage: "tablecells")
                        }
                        ShareLink(item: RideDataFile(rides: p.rides, format: .json), preview: SharePreview("Coast rides.json")) {
                            Label("JSON", systemImage: "curlybraces")
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("exportRides")
                }
            }
        }.navigationTitle("Rides")
        .confirmationDialog("Delete this ride?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { id in
            Button("Delete ride", role: .destructive) {
                session.deleteRide(id)
                RouteStore.shared.delete(id)
                RideAnalysisCache.invalidate(id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This can’t be undone.")
        }
        .onDisappear { deletion = nil }
    }
    private func summary(_ ride: Ride) -> String {
        var parts = [Duration.seconds(ride.duration).formatted(.time(pattern: ride.duration >= 3600 ? .hourMinute : .minuteSecond))]
        if ride.interrupted { parts.append("Partial") } else { parts.append("\(ride.spent)% used") }
        if ride.spent >= PackCapacity.minimumPercent, ride.miles >= 0.1 {
            let wh = Double(ride.spent) / 100 * PackCapacity.wattHours(pack: ride.pack, model: ride.setup.model).wattHours
            parts.append("\(p.efficiency(wh / ride.miles)) \(p.efficiencyUnit) Est.")
        }
        return parts.joined(separator: " · ")
    }

}

/// Ride statistics for sharing. Built only when the rider picks a format, so nothing is prepared in advance.
/// Board and battery identifiers are left out.
struct RideDataFile: Transferable {
    enum Format { case csv, json }
    let rides: [Ride]
    let format: Format

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { file in Data(Self.csv(file.rides).utf8) }
            .exportingCondition { $0.format == .csv }
            .suggestedFileName("Coast rides.csv")
        DataRepresentation(exportedContentType: .json) { file in Data(try RideExport.json(file.rides).utf8) }
            .exportingCondition { $0.format == .json }
            .suggestedFileName("Coast rides.json")
    }

    static func csv(_ rides: [Ride]) -> String {
        (["date_utc,duration_s,miles,peak_mph,battery_start,battery_end,wheel_mm,pulley_teeth,modes,celsius,interrupted"] + rides.map {
            "\($0.start.ISO8601Format()),\(Int($0.duration)),\($0.miles),\($0.peak),\($0.initial),\($0.remaining),\($0.setup.diameter),"
                + "\($0.setup.teeth),\(RideExport.modes($0)),\($0.celsius.map { String($0) } ?? ""),\($0.interrupted)"
        }).joined(separator: "\n")
    }
}

/// Manual distance adjustment from a measured course. Reached from Wheels; the GPS
/// suggestion card is the everyday path.
struct RideCalibration: View {
    let session: BoardSession
    let ride: Ride
    @State private var reference = ""
    @State private var confirm = false
    private var p: Preferences { session.prefs }
    private var tuned: Setup? {
        guard let n = Double(reference.replacingOccurrences(of: ",", with: ".")) else { return nil }
        return ride.setup.calibrated(referenceMiles: n / p.conversion, measuredMiles: ride.miles)
    }

    /// The same board and setup, connected and parked, with a clean ride of a mile or more.
    static func available(_ ride: Ride, session: BoardSession) -> Bool {
        session.active == nil && ride.canCalibrate && session.prefs.setup == ride.setup &&
            session.source == ride.source && session.connected
    }

    var body: some View {
        Form {
            Section(ride.start.formatted(date: .abbreviated, time: .shortened)) {
                LabeledContent("Setup", value: ride.setup.title)
                LabeledContent("Distance", value: "\(p.number(ride.miles, digits: 2)) \(p.unit)")
                LabeledContent("Duration", value: Duration.seconds(ride.duration).formatted(.time(pattern: .hourMinuteSecond)))
                LabeledContent("Average", value: "\(p.number(ride.miles * 3600 / max(1, ride.duration))) \(p.speedUnit)")
                LabeledContent("Top speed", value: "\(p.number(ride.peak)) \(p.speedUnit)")
                LabeledContent("Battery", value: "\(ride.initial)% → \(ride.remaining)%")
                if ride.interrupted {
                    Label("Partial ride. The connection ended early.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
                if let miles = ride.gpsMiles {
                    LabeledContent("GPS distance", value: "\(p.number(miles, digits: 2)) \(p.unit)")
                    if !ride.gpsReliable { Text("GPS had gaps.").font(.caption) }
                }
            }
            if Self.available(ride, session: session) {
                Section {
                    TextField("Measured route in \(p.unit)", text: $reference).keyboardType(.decimalPad)
                    if let gps = ride.gpsMiles, ride.gpsReliable, gps >= 1 {
                        Button("Use GPS distance") { reference = String(gps * p.conversion) }
                    }
                    if let tuned {
                        LabeledContent("Distance adjustment", value: String(format: "%+.1f%%", (tuned.calibration - 1) * 100))
                    }
                    Button("Apply") { confirm = true }.disabled(tuned == nil)
                } header: { Text("Measured distance") } footer: {
                    Text("Applies to future rides.")
                }
            }
        }
        .navigationTitle("Calibrate distance").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Adjust distance for this setup?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Apply") {
                if let tuned, !session.awaitingMileage, Self.available(ride, session: session) { session.prefs.setup = tuned }
            }
        }
    }
}
