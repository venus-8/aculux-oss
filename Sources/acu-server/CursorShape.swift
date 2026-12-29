import AppKit

// No dependency on AcuShared on purpose: compiled standalone for the check in .build/tmp.
struct CursorSnapshot {
  var key: String  // changes when the visible cursor image changes
  var hotX: Float, hotY: Float
  var png: Data
}

enum CursorShape {
  // NSCursor.currentSystem is the system-wide cursor (works from a bare executable, checked 2026-11-04). It can be nil: then the
  // arrow drawn below is used, because NSCursor.arrow has a 0x0 image outside an NSApplication.
  static func current() -> (snapshot: CursorSnapshot, fromSystem: Bool)? {
    if let c = NSCursor.currentSystem, c.image.size.width > 0, c.image.size.height > 0, let tiff = c.image.tiffRepresentation,
       let png = render(c.image) {
      let key = "\(c.hotSpot.x),\(c.hotSpot.y),\(c.image.size.width)x\(c.image.size.height),\(tiff.hashValue)"
      return (CursorSnapshot(key: key, hotX: Float(c.hotSpot.x), hotY: Float(c.hotSpot.y), png: png), true)
    }
    guard let png = render(fallbackArrow) else { return nil }
    return (CursorSnapshot(key: "fallback-arrow", hotX: 0, hotY: 0, png: png), false)
  }

  static let fallbackArrow = NSImage(size: NSSize(width: 13, height: 20), flipped: true) { _ in
    let p = NSBezierPath()
    p.move(to: NSPoint(x: 1, y: 1)); p.line(to: NSPoint(x: 1, y: 16)); p.line(to: NSPoint(x: 5, y: 12.5)); p.line(to: NSPoint(x: 8, y: 19))
    p.line(to: NSPoint(x: 10.5, y: 18)); p.line(to: NSPoint(x: 7.5, y: 11.5)); p.line(to: NSPoint(x: 12, y: 11.5)); p.close()
    NSColor.white.setStroke(); NSColor.black.setFill()
    p.lineWidth = 1.5; p.stroke(); p.fill()
    return true
  }

  // PNG at 2x (pixel size = 2 x point size); the wire format says so (CursorShapeMessage).
  static func render(_ image: NSImage) -> Data? {
    let w = Int((image.size.width * 2).rounded(.up)), h = Int((image.size.height * 2).rounded(.up))
    guard w > 0, h > 0,
          let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.cgContext.clear(CGRect(x: 0, y: 0, width: w, height: h))
    image.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
  }
}
