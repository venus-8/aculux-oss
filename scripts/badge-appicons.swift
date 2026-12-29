// Two Dock icons from Resources/AppIcon.png. Same artwork; a corner badge tells them apart.
// Usage: swift scripts/badge-appicons.swift
// Then: bun scripts/generate-appicon.ts --master Resources/AppIconClient.png Resources/AppIconClient.iconset
//       bun scripts/generate-appicon.ts --master Resources/AppIconServer.png Resources/AppIconServer.iconset
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent()
let masterPath = root.appendingPathComponent("Resources/AppIcon.png")

guard let src = CGImageSourceCreateWithURL(masterPath as CFURL, nil),
      let master = CGImageSourceCreateImageAtIndex(src, 0, nil),
      master.width == 1024, master.height == 1024 else {
  fputs("badge-appicons: need a 1024 master at Resources/AppIcon.png\n", stderr)
  exit(1)
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
  CGColor(colorSpace: space, components: [r, g, b, a])!
}

enum Badge { case client, server }

func draw(_ kind: Badge) -> CGImage {
  let ctx = CGContext(
    data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.draw(master, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
  let box = CGRect(x: 1024 - 40 - 228, y: 40, width: 228, height: 228)
  let plate = CGPath(roundedRect: box, cornerWidth: 52, cornerHeight: 52, transform: nil)
  ctx.setFillColor(rgba(0.067, 0.090, 0.125, 0.94))
  ctx.addPath(plate)
  ctx.fillPath()
  let ink = kind == .client ? rgba(1, 0.86, 0.28) : rgba(0.45, 0.93, 0.96)
  ctx.setStrokeColor(ink)
  ctx.setLineWidth(12)
  ctx.addPath(plate)
  ctx.strokePath()
  ctx.setStrokeColor(ink)
  ctx.setLineWidth(10)
  ctx.setLineCap(.round)
  ctx.setLineJoin(.round)
  let g = box.insetBy(dx: 52, dy: 52)
  if kind == .server {
    let screen = CGRect(x: g.minX, y: g.minY + 34, width: g.width, height: g.height - 34)
    ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 10, cornerHeight: 10, transform: nil))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: g.midX, y: g.minY + 34))
    ctx.addLine(to: CGPoint(x: g.midX, y: g.minY + 16))
    ctx.move(to: CGPoint(x: g.midX - 30, y: g.minY + 16))
    ctx.addLine(to: CGPoint(x: g.midX + 30, y: g.minY + 16))
    ctx.strokePath()
  } else {
    let screen = CGRect(x: g.minX + 14, y: g.minY + 46, width: g.width - 28, height: g.height - 58)
    ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: g.minX, y: g.minY + 30))
    ctx.addLine(to: CGPoint(x: g.maxX, y: g.minY + 30))
    ctx.strokePath()
  }
  guard let out = ctx.makeImage() else { fputs("badge-appicons: context failed\n", stderr); exit(1) }
  return out
}

func write(_ image: CGImage, _ name: String) {
  let url = root.appendingPathComponent("Resources/\(name)")
  guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("badge-appicons: cannot write \(name)\n", stderr); exit(1)
  }
  CGImageDestinationAddImage(dest, image, nil)
  guard CGImageDestinationFinalize(dest) else { fputs("badge-appicons: finalize \(name)\n", stderr); exit(1) }
  print("wrote Resources/\(name)")
}

write(draw(.client), "AppIconClient.png")
write(draw(.server), "AppIconServer.png")
