import SwiftUI

extension BoardModel {
    /// The stem of this model's pictures, `Board-<stem>-top` and `Board-<stem>-under`.
    /// The Dual shares the Dual+ pictures: the two look the same from outside.
    var artwork: String {
        switch self {
        case .dual, .dualPlus: "dual-plus"
        case .plus: "plus"
        case .stealth: "stealth"
        case .miniS: "mini-s"
        case .miniX: "mini-x"
        }
    }
}

/// The board as the rider sees it: their own photo on top when they chose one, otherwise the model's picture.
struct BoardArtwork: View {
    let setup: Setup
    let underside: Bool
    private let photo = BoardPhoto.shared

    var body: some View {
        Group {
            if !underside, let image = photo.image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image("Board-\(setup.model.artwork)-\(underside ? "under" : "top")").resizable().scaledToFit()
            }
        }
        .aspectRatio(1.5, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// Hub-side detail for the configurator. The rim shows the selected number of teeth.
struct HubDetail: View {
    let setup: Setup
    var body: some View {
        Canvas { context, size in
            let radius = min(size.width, size.height) / 2
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: radius / 50, y: radius / 50)
            func ring(_ r: CGFloat) -> Path { Path(ellipseIn: CGRect(x: -r, y: -r, width: r*2, height: r*2)) }
            let edge = CGFloat(setup.teeth) / CGFloat(setup.diameter)
            let hub = min(44, 42 * edge)
            let paint = setup.stock ? Color(white: 0.23) : Color.ember
            context.fill(ring(49), with: .color(paint))
            context.fill(ring(49), with: .linearGradient(Gradient(colors: [.white.opacity(0.35), .clear, .black.opacity(0.6)]),
                                                         startPoint: .init(x: -30,y: -50), endPoint: .init(x: 18,y: 50)))
            context.stroke(ring(45), with: .color(.white.opacity(0.38)), lineWidth: 1.8)
            let metal = setup.teeth == setup.model.pulleyTeeth ? Color(white: 0.29) : Color(red: 0.84, green: 0.62, blue: 0.31)
            context.fill(ring(hub), with: .color(metal))
            var teeth = Path()
            for i in 0..<setup.teeth {
                let a = 2 * CGFloat.pi * CGFloat(i) / CGFloat(setup.teeth)
                teeth.move(to: CGPoint(x: cos(a)*hub, y: sin(a)*hub))
                teeth.addLine(to: CGPoint(x: cos(a)*(hub+3), y: sin(a)*(hub+3)))
            }
            context.stroke(teeth, with: .color(metal), lineWidth: 1.5)
            context.fill(ring(hub * 0.75), with: .color(Color(white: 0.12)))
            context.stroke(ring(8), with: .color(.gray), lineWidth: 4)
            context.fill(ring(6), with: .color(.black))
        }.aspectRatio(1, contentMode: .fit).accessibilityHidden(true)
    }
}
