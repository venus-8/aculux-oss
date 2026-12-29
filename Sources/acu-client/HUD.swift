import AppKit

// Client HUD: a plain sibling view above StreamView (which is layer-hosting and takes no subviews), never part of the stream layer.
enum HUDStyle {
  static let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
  static let text = NSColor.white
  static let plate = NSColor.black.withAlphaComponent(0.6)
  static let padding: CGFloat = 9, radius: CGFloat = 8, margin: CGFloat = 12
  // Input indicator: mini = the app icon's accent, macbook = system orange.
  static let inputMini = NSColor(srgbRed: 0x2E / 255, green: 0xE6 / 255, blue: 0xA6 / 255, alpha: 1)
  static let inputMac = NSColor.systemOrange
  static let borderWidth: CGFloat = 4
  static let macHint = "Input is on this Mac: push the pointer across the screen edge onto the Mac\u{00A0}mini"
}

// Frame inside the window content, above the stream and below the HUD; a sibling view, never drawn into the stream layer.
final class BorderView: NSView {
  var color: NSColor? { didSet { if color != oldValue { isHidden = color == nil; needsDisplay = true } } }
  override func hitTest(_ p: NSPoint) -> NSView? { nil }
  override func draw(_ r: NSRect) {
    guard let color else { return }
    color.setFill()
    let path = NSBezierPath(rect: bounds)
    path.append(NSBezierPath(rect: bounds.insetBy(dx: HUDStyle.borderWidth, dy: HUDStyle.borderWidth)))
    path.windingRule = .evenOdd
    path.fill()
  }
}

final class HUDView: NSView {
  private(set) var lines: [String] = []
  private var textSize = NSSize.zero
  private let attrs: [NSAttributedString.Key: Any] = [.font: HUDStyle.font, .foregroundColor: HUDStyle.text]

  override var isFlipped: Bool { true }
  override func hitTest(_ p: NSPoint) -> NSView? { nil }  // never takes mouse events from the stream

  func set(_ new: [String]) {
    guard new != lines else { return }
    lines = new
    let s = NSAttributedString(string: new.joined(separator: "\n"), attributes: attrs).boundingRect(
      with: NSSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin])
    textSize = NSSize(width: ceil(s.width), height: ceil(s.height))
    setFrameSize(NSSize(width: textSize.width + 2 * HUDStyle.padding, height: textSize.height + 2 * HUDStyle.padding))
    superview?.needsLayout = true
    needsDisplay = true
  }

  override func draw(_ r: NSRect) {
    HUDStyle.plate.setFill()
    NSBezierPath(roundedRect: bounds, xRadius: HUDStyle.radius, yRadius: HUDStyle.radius).fill()
    NSAttributedString(string: lines.joined(separator: "\n"), attributes: attrs)
      .draw(with: NSRect(x: HUDStyle.padding, y: HUDStyle.padding, width: textSize.width, height: textSize.height), options: [.usesLineFragmentOrigin])
  }
}

// Dims the last frame while the link is unreachable or the server has stopped. Sibling of StreamView:
// StreamView is layer-hosting and takes no subviews, so this is drawn above it, not into the stream layer.
// The caller removes it on the first decoded frame after the next ready connection.
final class StaleMarker: NSView {
  static let screenLockLabel = "The Mac mini is locked"
  static let screenAsleepLabel = "The Mac mini is asleep — press a key to wake it"
  var label = "" { didSet { if label != oldValue { needsDisplay = true } } }
  // The lock words alone: no dim, a small label top centre, so the login screen stays readable. A phase label wins over the lock
  // label in `StalePlate.label`, so these words reaching the marker mean the lock is the only reason.
  var compact: Bool { label == StaleMarker.screenLockLabel }
  override func hitTest(_ p: NSPoint) -> NSView? { nil }
  override func draw(_ r: NSRect) {
    if compact { drawCompact(); return }
    NSColor.black.withAlphaComponent(0.45).setFill()
    bounds.fill()
    let font = NSFont.systemFont(ofSize: 22, weight: .semibold)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let text = NSAttributedString(string: label, attributes: attrs)
    let size = text.size()
    let pad: CGFloat = 18
    let plate = NSRect(x: (bounds.width - size.width) / 2 - pad, y: (bounds.height - size.height) / 2 - 12, width: size.width + pad * 2, height: size.height + 24)
    NSColor.black.withAlphaComponent(0.55).setFill()
    NSBezierPath(roundedRect: plate, xRadius: 10, yRadius: 10).fill()
    text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
  }

  private func drawCompact() {
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white]
    let text = NSAttributedString(string: label, attributes: attrs)
    let size = text.size()
    let padX: CGFloat = 12, padY: CGFloat = 5
    let pill = NSRect(x: (bounds.width - size.width) / 2 - padX, y: bounds.height - size.height - 2 * padY - HUDStyle.margin - HUDStyle.borderWidth,
                      width: size.width + 2 * padX, height: size.height + 2 * padY)
    NSColor.black.withAlphaComponent(0.6).setFill()
    NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
    text.draw(at: NSPoint(x: pill.minX + padX, y: pill.minY + padY))
  }
}

// Corner of the stream content the stats overlay sits in. Default top right.
enum HUDCorner: String {
  case topRight, topLeft, bottomRight, bottomLeft
}

// Window content: StreamView fills it, the HUD floats above it. The MacBook-input badge stays top centre.
final class StreamContainer: NSView {
  let stream: StreamView
  let hud = HUDView(frame: .zero)
  let border = BorderView(frame: .zero)
  let badge = HUDView(frame: .zero)  // top centre: the MacBook-input hint
  let sizeNotice = HUDView(frame: .zero)  // bottom centre, ~5 s: a display size the mini did not apply. Not the stats HUD (off by default) and not the badge.
  let stale = StaleMarker(frame: .zero)  // full frame, over the video, under the border and the HUD
  var hudCorner: HUDCorner = .topRight
  init(frame: NSRect, stream: StreamView) {
    self.stream = stream
    super.init(frame: frame)
    stream.frame = bounds
    stream.autoresizingMask = [.width, .height]
    addSubview(stream)
    stale.frame = bounds
    stale.autoresizingMask = [.width, .height]
    stale.isHidden = true
    addSubview(stale, positioned: .above, relativeTo: stream)
    border.frame = bounds
    border.autoresizingMask = [.width, .height]
    border.isHidden = true
    addSubview(border, positioned: .above, relativeTo: stale)
    addSubview(hud, positioned: .above, relativeTo: border)
    addSubview(badge, positioned: .above, relativeTo: hud)
    addSubview(sizeNotice, positioned: .above, relativeTo: badge)
    hud.isHidden = true
    badge.isHidden = true
    sizeNotice.isHidden = true
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() { super.layout(); placeHUD() }
  override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); placeHUD() }
  func placeHUD() {
    let m = HUDStyle.margin
    let hw = hud.frame.width, hh = hud.frame.height
    let x: CGFloat
    let y: CGFloat
    switch hudCorner {
    case .topRight: x = bounds.maxX - hw - m; y = bounds.maxY - hh - m
    case .topLeft: x = bounds.minX + m; y = bounds.maxY - hh - m
    case .bottomRight: x = bounds.maxX - hw - m; y = bounds.minY + m
    case .bottomLeft: x = bounds.minX + m; y = bounds.minY + m
    }
    hud.setFrameOrigin(NSPoint(x: x, y: y))
    badge.setFrameOrigin(NSPoint(x: bounds.midX - badge.frame.width / 2, y: bounds.maxY - badge.frame.height - m - HUDStyle.borderWidth))
    sizeNotice.setFrameOrigin(NSPoint(x: bounds.midX - sizeNotice.frame.width / 2, y: bounds.minY + m))
  }
}

// Visibility: Cmd-I sets `pin` (true = shown, false = hidden) until toggled again; with no pin the HUD is auto-shown for 3 s after a connect or a link/codec change and
// for as long as the client is not connected.
struct HUDVisibility {
  var pin: Bool?
  private var until = Date.distantPast
  private var wasConnected = false
  private var lastKey = ""
  init(pin: Bool?) { self.pin = pin }

  // Called at 1 Hz with the connection state and a key that changes with the link or codec; returns whether the HUD is shown.
  mutating func tick(connected: Bool, key: String, now: Date = Date()) -> Bool {
    if connected && (!wasConnected || key != lastKey) { until = now.addingTimeInterval(3) }
    wasConnected = connected; lastKey = key
    return visible(connected: connected, now: now)
  }
  func visible(connected: Bool, now: Date = Date()) -> Bool { pin ?? (!connected || now < until) }
}

// ACU_UI_RENDER: the stale marker over an offscreen stream view, never ordered front. Same cacheDisplay path as the status window.
func renderStaleMarkers(dir: String) {
  let size = NSSize(width: 800, height: 450)
  let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  let stream = StreamView(frame: NSRect(origin: .zero, size: size))
  let container = StreamContainer(frame: NSRect(origin: .zero, size: size), stream: stream)
  window.contentView = container
  // StreamView is layer-hosting, so cacheDisplay has no picture. A flat stand-in sits under the marker so the dim is visible in the PNG.
  let stand = StaleRenderStandIn(frame: container.bounds)
  stand.autoresizingMask = [.width, .height]
  container.addSubview(stand, positioned: .below, relativeTo: container.stale)
  let stalePhases: [(String, UserPhase)] = [
    ("reconnecting", .unreachable(server: "studio-mini", via: nil, cause: "", stalled: false)),
    ("server-stopped", .stopped(reason: "")),
    ("pairing", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: nil, stale: false)),
    ("rejected", .rejected(server: "studio-mini", reason: "")),
    ("busy", .waitingToPair(server: "studio-mini")),
  ]
  for (name, phase) in stalePhases {
    guard let label = phase.staleLabel else { print("FAILED \(name): no stale label"); continue }
    container.stale.label = label
    container.stale.isHidden = false
    for dark in [false, true] {
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      container.layoutSubtreeIfNeeded()
      container.stale.needsDisplay = true
      let path = "\(dir)/client-stale-\(name)-\(dark ? "dark" : "light").png"
      print("\(renderOffscreen(container, path) ? "wrote" : "FAILED") \(path)")
    }
  }
  container.stale.label = StaleMarker.screenLockLabel
  container.stale.isHidden = false
  for dark in [false, true] {
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    container.layoutSubtreeIfNeeded()
    container.stale.needsDisplay = true
    let path = "\(dir)/client-stale-locked-\(dark ? "dark" : "light").png"
    print("\(renderOffscreen(container, path) ? "wrote" : "FAILED") \(path)")
  }
}

private final class StaleRenderStandIn: NSView {
  override func draw(_ r: NSRect) { NSColor(srgbRed: 0.25, green: 0.55, blue: 0.85, alpha: 1).setFill(); bounds.fill() }
}

private func renderOffscreen(_ view: NSView, _ path: String) -> Bool {
  view.layoutSubtreeIfNeeded()
  guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
  view.cacheDisplay(in: view.bounds, to: rep)
  guard let png = rep.representation(using: .png, properties: [:]) else { return false }
  return (try? png.write(to: URL(fileURLWithPath: path))) != nil
}
