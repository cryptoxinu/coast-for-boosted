import SwiftUI

struct MileageView: View {
    let session: BoardSession
    @State private var confirm = false
    @State private var starting = false
    private var p: Preferences { session.prefs }
    private var live: Mileage? { session.currentMileage }
    private var reading: Mileage? { live ?? session.lastMileage }

    var body: some View {
        List {
            if let reading {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(live == nil ? "Last reading" : "Stock odometer").font(.subheadline.bold()).foregroundStyle(Color.quiet)
                        Text("\(p.number(reading.total, digits: 2)) \(p.unit)")
                            .font(.system(.largeTitle, design: .rounded).bold()).monospacedDigit()
                            .minimumScaleFactor(0.65).lineLimit(1)
                            .accessibilityIdentifier("controllerTotal")
                        if live == nil {
                            Text(reading.date, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 8)
                    if reading.discontinuity {
                        Label("Odometer changed. Restart the trip.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.yellow)
                    }
                } footer: { Text("Based on stock wheels.") }
                Section {
                    if let trip = reading.shownTrip(on: p.setup) {
                        LabeledContent(trip.stock ? "Trip, stock wheels" : "Trip", value: "\(p.number(trip.miles, digits: 2)) \(p.unit)")
                    } else if reading.trip != nil {
                        Text("Wheels changed. Reset the trip.").foregroundStyle(Color.quiet)
                    }
                    Button(reading.trip == nil ? "Start trip" : "Reset trip") { starting = reading.trip == nil; confirm = true }
                        .disabled(live == nil || session.awaitingMileage || session.active != nil || session.pending != nil)
                }
                Section {
                    LabeledContent("Rides in Coast", value: "\(p.number(session.recordedMiles, digits: 2)) \(p.unit)")
                }
            } else {
                ContentUnavailableView("No mileage reading", systemImage: "gauge.with.dots.needle.67percent",
                    description: Text("Connect your board to see mileage."))
            }
        }
        .navigationTitle("Odometer & trip").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(starting ? "Start trip?" : "Start the trip from zero?", isPresented: $confirm, titleVisibility: .visible) {
            Button(starting ? "Start" : "Reset") { session.requestBoundary(.restartTrip) }
        }
        .onChange(of: session.linkID) { _, _ in confirm = false }
    }
}
