import AppKit
import Foundation

// Test-only: a borderless, mouse-transparent window with moving coloured text on one display.
// usage: acu-testpattern <displayID> <seconds>
setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count >= 3, let did = UInt32(CommandLine.arguments[1]), let secs = Double(CommandLine.arguments[2]) else {
  print("usage: acu-testpattern <displayID> <seconds>"); exit(2)
}

final class PatternView: NSView {
  var frameNo = 0
  var lines: [(String, NSColor)] = []
  let big = NSFont.monospacedSystemFont(ofSize: 64, weight: .bold)
  let small = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
  let words: [(String, NSColor)] = [("ERROR", .systemRed), ("ok", .systemGreen), ("warn", .systemYellow), ("info", .systemCyan), ("build", .white), ("passed", .systemGreen), ("failed", .systemRed)]
  static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()

  func tick() {
    frameNo += 1
    if frameNo % 3 == 0 {
      let (w, c) = words[Int.random(in: 0..<words.count)]
      lines.append(("[\(PatternView.fmt.string(from: Date()))] \(w) step \(frameNo) → the quick brown fox jumps over the lazy dog 0123456789", c))
      if lines.count > 32 { lines.removeFirst() }
    }
    needsDisplay = true
  }
  override func draw(_ r: NSRect) {
    NSColor(calibratedWhite: 0.08, alpha: 1).setFill(); bounds.fill()
    NSAttributedString(string: "acu-lux test \(PatternView.fmt.string(from: Date())) #\(frameNo)", attributes: [.font: big, .foregroundColor: NSColor.white])
      .draw(at: NSPoint(x: 30, y: bounds.height - 90))
    for (i, l) in lines.reversed().enumerated() {
      NSAttributedString(string: l.0, attributes: [.font: small, .foregroundColor: l.1]).draw(at: NSPoint(x: 30, y: bounds.height - 130 - CGFloat(i + 1) * 24))
    }
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // never takes focus

func screen() -> NSScreen? { NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == did } }
var scr = screen()
for _ in 0..<40 where scr == nil { Thread.sleep(forTimeInterval: 0.25); RunLoop.main.run(until: Date().addingTimeInterval(0.01)); scr = screen() }
guard let scr else { print("no NSScreen with displayID \(did)"); exit(3) }

let size = NSSize(width: 1600, height: 900)
// contentRect is relative to the screen's origin when `screen:` is passed, so no scr.frame offsets here.
let win = NSWindow(contentRect: NSRect(x: 40, y: scr.frame.height - size.height - 80, width: size.width, height: size.height),
                   styleMask: .borderless, backing: .buffered, defer: false, screen: scr)
win.ignoresMouseEvents = true
win.isOpaque = true
let view = PatternView(frame: NSRect(origin: .zero, size: size))
win.contentView = view
win.orderFrontRegardless()
print("test pattern on display \(did), window \(win.windowNumber) frame \(win.frame) screen \(scr.frame) visible \(win.isVisible) onActiveSpace \(win.isOnActiveSpace)")
Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in view.tick() }
DispatchQueue.main.asyncAfter(deadline: .now() + secs) { exit(0) }
app.run()
