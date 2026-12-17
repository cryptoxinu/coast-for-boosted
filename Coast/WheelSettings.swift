import SwiftUI

/// Stock parts for the shown model, or the rider's own wheel size and pulley.
struct WheelSettings: View {
    @Bindable var session: BoardSession
    private var p: Preferences { session.prefs }
    private var current: Setup { p.setup }
    private var model: BoardModel { current.model }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                preview
                VStack(spacing: 8) {
                    option("Stock", detail: "\(model.stockParts) · \(model.name)", selected: current.stock) {
                        session.prefs.parts = nil
                    }.accessibilityIdentifier("stockSetup")
                    option("Custom", detail: current.stock ? "Your wheel size and pulley" : current.detail, selected: !current.stock) {
                        if p.parts == nil { session.prefs.parts = Parts(mm: model.wheelMM, teeth: model.pulleyTeeth) }
                    }.accessibilityIdentifier("customSetup")
                }
                if !current.stock { custom }
                calibration
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .background(Color.road)
        .disabled(session.active != nil || session.awaitingMileage)
        .navigationTitle("Wheels").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if session.active != nil { Text("Finish the ride to switch wheels.").padding().background(.ultraThinMaterial) }
        }
    }

    private var preview: some View {
        VStack(spacing: 8) {
            Deck(setup: current, startUnderneath: true).frame(height: 174)
            HStack {
                HubDetail(setup: current).frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(p.setupTitle).font(.headline)
                    Text(model.name).font(.subheadline).foregroundStyle(Color.quiet)
                }
                Spacer()
            }
        }.panel()
    }

    private func option(_ title: String, detail: String, selected: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(Color.quiet)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? Color.ember : Color.gray)
            }.padding(14).background(selected ? Color.ember.opacity(0.12) : Color.surface, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(selected ? Color.ember : .clear))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var custom: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Name (optional)", text: Binding(get: { p.partsName ?? "" }, set: {
                let name = String($0.prefix(24))
                session.prefs.partsName = name.isEmpty ? nil : name
            })).textInputAutocapitalization(.words)
            Divider()
            Stepper("Wheels   \(current.diameter) mm", value: Binding(get: { current.diameter }, set: {
                session.prefs.parts = Parts(mm: $0, teeth: current.teeth)
            }), in: 60...130)
            Stepper("Pulley   \(current.teeth)T", value: Binding(get: { current.teeth }, set: {
                session.prefs.parts = Parts(mm: current.diameter, teeth: $0)
            }), in: 40...100)
            Text("Stock is \(model.stockParts).").font(.footnote).foregroundStyle(Color.quiet)
        }.tint(.ember).panel()
    }

    private var calibration: some View {
        VStack(alignment: .leading, spacing: 12) {
            Stepper("First estimate, \(p.number(p.baseline)) \(p.unit)", value: $session.prefs.baseline, in: 1...25, step: 0.5)
            LabeledContent("Distance adjustment", value: String(format: "%+.2f%%", (current.calibration - 1) * 100))
            if current.calibration != 1 {
                Button("Reset") { session.prefs.setup.calibration = 1 }
            }
            CalibrationCard(session: session)
            // The manual form for a measured course. GPS suggestions above are the everyday path.
            if let ride = p.rides.first(where: { RideCalibration.available($0, session: session) }) {
                NavigationLink { RideCalibration(session: session, ride: ride) } label: {
                    HStack {
                        Text("Calibrate with a measured ride")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("measuredCalibration")
            }
        }.panel()
    }
}
