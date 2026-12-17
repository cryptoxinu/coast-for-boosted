import SwiftUI

/// Offers a GPS-based fine adjustment. Never applies without a tap, and keeps an undo.
struct CalibrationCard: View {
    @Bindable var session: BoardSession
    @State private var confirm = false
    private var p: Preferences { session.prefs }

    private var suggestion: CalibrationSuggestion? {
        CalibrationAdvisor.suggestion(rides: p.rides, setup: p.setup, since: p.calibrationDismissed)
    }
    private var locked: Bool { session.active != nil || session.awaitingMileage }

    var body: some View {
        if let suggestion {
            VStack(alignment: .leading, spacing: 10) {
                Label(suggestion.headline, systemImage: "location.north.line.fill")
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail(suggestion)).font(.caption).foregroundStyle(Color.quiet)
                if let cause = suggestion.cause { Text(cause).font(.caption.weight(.medium)).foregroundStyle(Color.ember) }
                HStack {
                    if suggestion.applicable {
                        Button("Apply") { confirm = true }.buttonStyle(.borderedProminent).disabled(locked)
                    }
                    Button("Dismiss") { session.prefs.calibrationDismissed = .now }.buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("calibrationSuggestion")
            .confirmationDialog("Apply GPS calibration?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Apply to \(p.setupTitle)") {
                    guard !locked, p.setup.sameParts(as: suggestion.setup) else { return }
                    session.prefs.apply(suggestion)
                }
            } message: {
                Text("Speed and distance change by \(percent(suggestion.change)). Saved rides stay unchanged.")
            }
        } else if let change = p.lastCalibrationChange {
            HStack {
                Text("GPS calibration applied \(change.date.formatted(date: .abbreviated, time: .omitted)).")
                    .font(.caption).foregroundStyle(Color.quiet)
                Spacer()
                Button("Undo") { session.prefs.undoCalibration() }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()).disabled(locked)
            }
        }
    }

    private func detail(_ s: CalibrationSuggestion) -> String {
        String(localized: "^[\(s.rides) ride](inflect: true)") + " · \(p.number(s.miles)) \(p.unit) of steady GPS · \(percent(s.measuredChange))"
    }

    private func percent(_ change: Double) -> String {
        (change * 100).formatted(.number.precision(.fractionLength(1)).sign(strategy: .always())) + "%"
    }
}
