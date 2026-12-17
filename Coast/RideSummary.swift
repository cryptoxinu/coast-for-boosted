import Charts
import MapKit
import SwiftUI

/// Totals across all rides and an overview map of recent routes.
struct RideSummary: View {
    let session: BoardSession
    @State private var routes: [[CLLocationCoordinate2D]]?
    @Environment(\.dynamicTypeSize) private var typeSize
    private var p: Preferences { session.prefs }
    static let recentRoutes = 20

    private struct Totals {
        var miles = 0.0, seconds = 0.0, energy = 0.0, energyMiles = 0.0
        var efficiency: Double? { energyMiles >= 0.5 ? energy / energyMiles : nil }
    }

    private var totals: Totals {
        p.rides.reduce(into: Totals()) { totals, ride in
            totals.miles += ride.miles
            totals.seconds += ride.duration
            guard ride.spent >= PackCapacity.minimumPercent, ride.miles >= 0.1 else { return }
            totals.energy += Double(ride.spent) / 100 * PackCapacity.wattHours(pack: ride.pack, model: ride.setup.model).wattHours
            totals.energyMiles += ride.miles
        }
    }

    var body: some View {
        let t = totals
        let columns = typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 104), spacing: 10)]
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                    StatTile(title: "Distance", value: p.number(t.miles), unit: p.unit)
                    StatTile(title: "Rides", value: String(p.rides.count), unit: "")
                    StatTile(title: "Time", value: Duration.seconds(t.seconds).formatted(.units(allowed: [.hours, .minutes], width: .narrow)), unit: "")
                    StatTile(title: "Energy", value: t.energy.formatted(.number.precision(.fractionLength(0))), unit: "Wh", estimate: true)
                    StatTile(title: "Efficiency", value: p.efficiency(t.efficiency), unit: p.efficiencyUnit, estimate: true)
                }
                overview
                trend
            }
            .padding(16)
        }
        .background(Color.road)
        .navigationTitle("All rides").navigationBarTitleDisplayMode(.inline)
        .task { await loadRoutes() }
    }

    @ViewBuilder private var overview: some View {
        if let routes, !routes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Recent routes").eyebrow()
                Map {
                    ForEach(routes.indices, id: \.self) { index in
                        // Overlapping routes add up to a brighter line.
                        MapPolyline(coordinates: routes[index])
                            .stroke(Color.ember.opacity(0.4), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                    }
                }
                .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .accessibilityLabel("Map of \(routes.count) recent routes")
            }
            .panel()
        } else if routes == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    @ViewBuilder private var trend: some View {
        let rides = p.rides.filter { $0.spent >= PackCapacity.minimumPercent && $0.miles >= 0.5 }.prefix(20)
        if rides.count >= 2 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Efficiency · \(p.efficiencyUnit)").eyebrow()
                Chart(Array(rides)) { ride in
                    let wh = Double(ride.spent) / 100 * PackCapacity.wattHours(pack: ride.pack, model: ride.setup.model).wattHours
                    PointMark(x: .value("Date", ride.start), y: .value(p.efficiencyUnit, wh / ride.miles / p.conversion))
                        .foregroundStyle(Color.ember)
                }
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
                .frame(height: 140)
            }
            .panel()
        }
    }

    private func loadRoutes() async {
        guard routes == nil else { return }
        let rides = Array(p.rides.prefix(Self.recentRoutes))
        let demo = session.demo
        routes = await Task.detached(priority: .utility) {
            rides.compactMap { ride -> [CLLocationCoordinate2D]? in
                let route = demo && ride.source == "demo" ? DemoRoute.make(for: ride) : (try? RouteStore.shared.load(ride.id)) ?? nil
                guard let points = route?.points, points.count >= 2 else { return nil }
                return RouteGeometry.decimate(points.map(\.coordinate), limit: 150)
            }
        }.value
    }
}
