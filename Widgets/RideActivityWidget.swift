import ActivityKit
import SwiftUI
import WidgetKit

struct RideActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RideAttributes.self) { context in
            RideBanner(ride: context.attributes, state: context.state, stale: context.isStale)
                .padding(14)
                .activityBackgroundTint(Color.road.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(context.state.route.url)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    SpeedReadout(ride: context.attributes, state: state, stale: context.isStale, size: 40)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RideCharge(state: state).frame(width: 46, height: 46).padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    RideFacts(ride: context.attributes, state: state, stale: context.isStale).padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "figure.skateboarding").foregroundStyle(Color.ember)
            } compactTrailing: {
                CompactSpeed(ride: context.attributes, state: state, stale: context.isStale)
            } minimal: {
                Text(state.shownSpeed(stale: context.isStale))
                    .font(.system(.body, design: .rounded).bold()).monospacedDigit().foregroundStyle(Color.ember)
                    .minimumScaleFactor(0.6)
            }
            .keylineTint(.ember)
            .widgetURL(state.route.url)
        }
    }
}

extension RideAttributes.ContentState {
    var route: CoastRoute { phase == .riding ? .board : .rides }

    func shownSpeed(stale: Bool) -> String {
        guard phase == .riding, !stale, let speed else { return "—" }
        return String(speed)
    }
}

/// Speed while riding, then distance once the ride ends.
struct CompactSpeed: View {
    let ride: RideAttributes
    let state: RideAttributes.ContentState
    let stale: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(state.phase == .riding ? state.shownSpeed(stale: stale) : state.distance)
                .font(.system(.body, design: .rounded).bold()).monospacedDigit()
            Text(state.phase == .riding ? ride.speedUnit : ride.unit).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(Color.ember)
        .accessibilityElement(children: .combine)
    }
}

struct SpeedReadout: View {
    let ride: RideAttributes
    let state: RideAttributes.ContentState
    let stale: Bool
    let size: CGFloat

    var body: some View {
        if state.phase == .riding {
            let shown = state.shownSpeed(stale: stale)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(shown).font(.system(size: size, weight: .heavy, design: .rounded)).monospacedDigit()
                    .contentTransition(.numericText())
                Text(ride.speedUnit).font(.system(.subheadline, design: .rounded).bold()).foregroundStyle(Color.quiet)
            }
            .lineLimit(1).fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Board speed")
            .accessibilityValue(shown == "—" ? "Unavailable" : shown + " " + ride.speedUnit)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.phase == .saved ? "Ride saved" : "Partial ride saved").font(.headline)
                Text("\(max(0, ride.startBattery - state.battery))% used").font(.subheadline).foregroundStyle(Color.quiet)
            }
            .lineLimit(1)
        }
    }
}

struct RideCharge: View {
    let state: RideAttributes.ContentState

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.16), lineWidth: 5)
            Circle().trim(from: 0, to: max(0.01, Double(state.battery) / 100))
                .stroke(state.belowReserve ? Color.red : .ember, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(String(state.battery)).font(.system(size: 16, weight: .bold, design: .rounded)).monospacedDigit()
                Text("%").font(.system(size: 11, weight: .bold, design: .rounded))
            }
            .minimumScaleFactor(0.7).padding(6)
        }
        .padding(2.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery")
        .accessibilityValue("\(state.battery) percent")
    }
}

struct RideFacts: View {
    let ride: RideAttributes
    let state: RideAttributes.ContentState
    let stale: Bool

    var body: some View {
        HStack {
            fact("Distance") { Text(state.distance + " " + ride.unit) }
            Spacer()
            if state.phase == .riding, stale || state.speed == nil {
                Text("No signal").font(.subheadline.weight(.medium)).foregroundStyle(Color.quiet)
                Spacer()
            }
            fact("Time", alignment: .trailing) {
                // The system keeps this running between updates.
                Text(timerInterval: ride.start...ride.start.addingTimeInterval(12 * 3600), pauseTime: state.end,
                     countsDown: false)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90, alignment: .trailing)
            }
        }
    }

    private func fact(_ title: String, alignment: HorizontalAlignment = .leading,
                      @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(Color.quiet)
            value().font(.system(.headline, design: .rounded)).monospacedDigit().lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct RideBanner: View {
    let ride: RideAttributes
    let state: RideAttributes.ContentState
    let stale: Bool

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center) {
                SpeedReadout(ride: ride, state: state, stale: stale, size: 48)
                Spacer()
                RideCharge(state: state).frame(width: 54, height: 54)
            }
            RideFacts(ride: ride, state: state, stale: stale)
        }
        .foregroundStyle(.white)
    }
}
