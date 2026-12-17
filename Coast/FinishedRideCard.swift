import SwiftUI

extension FinishedRide {
    /// "2.4 mi · 18 min · 9% used". A partial ride leaves out the charge, which may be incomplete.
    static func summary(_ ride: Ride, prefs: Preferences) -> String {
        let minutes = max(0, ride.duration)
        let time = Duration.seconds(minutes < 60 ? minutes : (minutes / 60).rounded() * 60)
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        var parts = ["\(prefs.number(ride.miles, digits: ride.miles < 10 ? 1 : 0)) \(prefs.unit)", time]
        if !ride.interrupted { parts.append("\(ride.spent)% used") }
        return parts.joined(separator: " · ")
    }

    /// Shown under the summary of a partial ride.
    var partialLine: String { "Partial ride. " + (note ?? "The connection ended early.") }
}

/// The result of the ride that just ended, like the Watch's summary. One tap opens the ride.
struct FinishedRideCard: View {
    let session: BoardSession
    let finished: FinishedRide
    let ride: Ride

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Ride saved").eyebrow()
                Spacer()
                Button { session.finished = nil } label: {
                    Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(Color.quiet)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .padding(-12)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("dismissFinishedRide")
            }
            NavigationLink { RideDetail(session: session, ride: ride) } label: {
                HStack {
                    Text(FinishedRide.summary(ride, prefs: session.prefs))
                        .font(.system(.headline, design: .rounded)).monospacedDigit()
                        .lineLimit(2).minimumScaleFactor(0.8)
                    Spacer(minLength: 8)
                    Text("View").font(.headline).foregroundStyle(Color.ember)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Last ride, " + FinishedRide.summary(ride, prefs: session.prefs))
            .accessibilityHint("Opens the ride.")
            .accessibilityIdentifier("finishedRide")
            if ride.interrupted {
                Label(finished.partialLine, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline).foregroundStyle(.yellow)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("partialNote")
            }
        }
        .panel()
    }
}
