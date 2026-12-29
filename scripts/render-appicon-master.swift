// Render the 1024x1024 AppIcon master PNG with CoreGraphics. Usage: swift scripts/render-appicon-master.swift [out.png]  (default Resources/AppIcon.png)
// Geometry mirrors Resources/AppIcon.svg element by element (no SVG parser); edit both together.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let outPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : scriptDir.deletingLastPathComponent().appendingPathComponent("Resources/AppIcon.png").path

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: UInt32) -> CGColor {
    CGColor(colorSpace: space, components: [
        CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, 1,
    ])!
}
let plate = color(0x1C1F26), frame = color(0xE6E9EF), screen = color(0x2EE6A6), arrow = color(0xFFFFFF)
let arrowPoints: [CGPoint] = [(700, 455), (700, 740), (766, 678), (824, 806), (880, 780), (824, 654), (909, 651)]
    .map { CGPoint(x: $0.0, y: $0.1) }
let arrowStroke: CGFloat = 22

let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.translateBy(x: 0, y: 1024)
ctx.scaleBy(x: 1, y: -1)  // SVG coordinates: origin top-left
ctx.setAllowsAntialiasing(true)

func rrect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ fill: CGColor) {
    ctx.setFillColor(fill)
    ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil))
    ctx.fillPath()
}
rrect(100, 100, 824, 824, 185, plate)
rrect(215, 285, 594, 400, 56, frame)
rrect(275, 345, 474, 280, 24, screen)
rrect(440, 685, 144, 70, 0, frame)
rrect(360, 755, 304, 52, 26, frame)

let path = CGMutablePath()
path.addLines(between: arrowPoints)
path.closeSubpath()
ctx.setFillColor(arrow)
ctx.addPath(path)
ctx.fillPath()
ctx.setStrokeColor(plate)
ctx.setLineWidth(arrowStroke)
ctx.setLineJoin(.round)
ctx.addPath(path)
ctx.strokePath()

guard let image = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fatalError("cannot create PNG destination for \(outPath)") }
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(outPath)") }
print("master -> \(outPath)")
