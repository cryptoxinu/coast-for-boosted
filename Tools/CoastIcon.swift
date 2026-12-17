import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Render CoastApp.Brand in sRGB at 1024 px, without a device mask.
let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                        bytesPerRow: 4 * size, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(colorSpace: space, components: [r/255, g/255, b/255, 1])!
}
func ramp(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
}
let mid = CGPoint(x: 499, y: 512)
context.drawLinearGradient(ramp([rgb(44,45,51), rgb(24,25,30), rgb(10,11,15)]),
                           start: CGPoint(x: 330, y: 1024), end: CGPoint(x: 640, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
let mark = CGMutablePath()
for radius: CGFloat in [335, 179] {
    mark.move(to: CGPoint(x: mid.x + radius/sqrt(2), y: mid.y + radius/sqrt(2)))
    mark.addArc(center: mid, radius: radius, startAngle: .pi/4, endAngle: .pi*7/4, clockwise: false)
}
mark.move(to: mid)
mark.addLine(to: CGPoint(x: 876, y: mid.y))
let shape = mark.copy(strokingWithWidth: 97, lineCap: .round, lineJoin: .round, miterLimit: 1)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -18), blur: 32, color: CGColor(gray: 0, alpha: 0.58))
context.addPath(shape)
context.setFillColor(rgb(241, 73, 15))
context.fillPath()
context.restoreGState()
context.addPath(shape)
context.clip()
context.drawLinearGradient(ramp([rgb(255,151,57), rgb(255,102,27), rgb(255,70,8)]),
                           start: CGPoint(x: 370, y: 906), end: CGPoint(x: 644, y: 130),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, context.makeImage()!, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("Could not export icon") }
