import AcuShared
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// CGEvent construction and stream-pixel → global conversion. Called from `Streamer.noteInput` on `q` only.
// Does not post or prompt except through the functions below. Cmd-Q and Cmd-W are ordinary keys; this file does not quit the process.
// What one client has had posted and not yet released. Bookkeeping only: `releaseEvents` lists what a release would post and the
// caller posts it, so the check can run it without posting anything. Modifiers arrive as `flags` events and never as keys, so they are tracked apart.
struct HeldInput {
  var keys = Set<UInt16>()
  var buttons = Set<UInt8>()
  var flags: UInt64 = 0
  var pointer: (x: UInt16, y: UInt16)?  // last posted stream pixel

  var isEmpty: Bool { keys.isEmpty && buttons.isEmpty && flags == 0 }

  // Called after `postKey` accepted the message. The last `flags` phase is what the mini believes is held.
  mutating func notePosted(_ m: KeyEventMessage) {
    switch m.phase {
    case KeyEventMessage.down: keys.insert(m.keyCode)
    case KeyEventMessage.up: keys.remove(m.keyCode)
    case KeyEventMessage.flags: flags = m.modifierFlags & ~CGEventFlags.maskAlphaShift.rawValue  // Caps Lock latches, it is not held
    default: break
    }
  }

  // A drag or up for a button this server has no down for (a client that held the button across a restart or a dropped down).
  // Counted per episode; the episode ends at the next down or move (the client's state is in step again) and `notePosted` returns its one line.
  // First stray drag of an episode also returns one immediate line (no flood of coalesced drags).
  private var strayDrag = 0, strayUp = 0
  private var strayButtons = Set<UInt8>()
  private var buttonDownAt: [UInt8: TimeInterval] = [:]

  // Called after `postPointer` accepted the message. Edge lines for down/up, first stray-drag line, and the episode line when a down or move ends it.
  @discardableResult
  mutating func notePosted(_ m: PointerEventMessage) -> [String] {
    pointer = (m.x, m.y)
    var lines: [String] = []
    switch m.kind {
    case PointerEventMessage.down:
      if let ended = takeStray() { lines.append(ended) }
      buttons.insert(m.button)
      buttonDownAt[m.button] = ProcessInfo.processInfo.systemUptime
      lines.append(InputNames.buttonEdge(up: false, button: m.button, clicks: m.clickCount, modifiers: flags, hold: nil))
    case PointerEventMessage.up:
      let hold = buttonDownAt.removeValue(forKey: m.button).map { ProcessInfo.processInfo.systemUptime - $0 }
      if !buttons.contains(m.button) { strayUp += 1; strayButtons.insert(m.button) }
      buttons.remove(m.button)
      lines.append(InputNames.buttonEdge(up: true, button: m.button, clicks: m.clickCount, modifiers: flags, hold: hold))
    case PointerEventMessage.drag:
      if !buttons.contains(m.button) {
        let first = strayDrag == 0
        strayDrag += 1
        strayButtons.insert(m.button)
        // One line at the start of the episode; further coalesced drags stay in the count only.
        if first {
          lines.append("input: drag \(InputNames.button(m.button)) with no button down, modifiers \(InputNames.modifiers(flags))")
        }
      }
    case PointerEventMessage.move:
      if let ended = takeStray() { lines.append(ended) }
    default: break
    }
    return lines
  }

  // The pending episode line, or nil. Also called when the client goes away.
  mutating func takeStray() -> String? {
    guard strayDrag + strayUp > 0 else { return nil }
    defer { strayDrag = 0; strayUp = 0; strayButtons.removeAll() }
    return "input: pointer events for a button with no down on this server (client state stale): drag \(strayDrag), up \(strayUp), buttons \(InputNames.buttons(strayButtons))"
  }

  // What a release would let go, for the log: buttons by name, a key count, modifier names. No key codes.
  var summary: String {
    "buttons \(InputNames.buttons(buttons)), keys \(keys.count), modifiers \(InputNames.modifiers(flags))"
  }

  mutating func clear() { self = HeldInput() }

  // Key ups, then `flags 0`, then button ups at the last pointer. Nothing when nothing is held.
  func releaseEvents() -> (keys: [KeyEventMessage], pointers: [PointerEventMessage]) {
    guard !isEmpty else { return ([], []) }
    var k = keys.sorted().map { KeyEventMessage(phase: KeyEventMessage.up, keyCode: $0, modifierFlags: 0) }
    k.append(KeyEventMessage(phase: KeyEventMessage.flags, keyCode: 0, modifierFlags: 0))
    let p = pointer.map { px in
      buttons.sorted().map { PointerEventMessage(kind: PointerEventMessage.up, button: $0, clickCount: 0, x: px.x, y: px.y) }
    } ?? []
    return (k, p)
  }
}

enum InputInject {
  private static let capsLockKey: UInt16 = 57
  private static let fnKey: UInt16 = 63

  // `AXIsProcessTrustedWithOptions` prompts asynchronously and its return value ignores the prompt (AXUIElement.h).
  static func trusted(prompt: Bool) -> Bool {
    if !prompt { return AXIsProcessTrusted() }
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
  }

  // Carbon `IsSecureEventInputEnabled`: true while some process (a password field, the login window) has secure event input on.
  // `Streamer` reads it once per key-down and passes it to `postKey`.
  static func secureInputEnabled() -> Bool { IsSecureEventInputEnabled() }

  // Down/up of keyCode 57 or 63 are refused (`false`, nothing posted). A flags event carries the modifier bits;
  // caps lock and fn do not go out as those key codes. `secure`: key-downs go without the MacBook's characters.
  static func postKey(_ m: KeyEventMessage, secure: Bool = false) -> Bool {
    let flags = CGEventFlags(rawValue: m.modifierFlags)
    if m.phase == KeyEventMessage.flags {
      let code: UInt16 = (m.keyCode == capsLockKey || m.keyCode == fnKey) ? 0 : m.keyCode
      guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else { return false }
      ev.type = .flagsChanged
      ev.flags = flags
      ev.post(tap: .cghidEventTap)
      return true
    }
    if m.keyCode == capsLockKey || m.keyCode == fnKey { return false }
    guard m.phase == KeyEventMessage.down || m.phase == KeyEventMessage.up else { return false }
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(m.keyCode), keyDown: m.phase == KeyEventMessage.down) else { return false }
    ev.flags = flags
    if m.phase == KeyEventMessage.down { attachUnicode(ev, charactersToAttach(m.text, flags: flags, secure: secure)) }
    ev.post(tap: .cghidEventTap)
    return true
  }

  // Command and control are shortcuts (Cmd-C, Cmd-V, Cmd-T, Ctrl-C). The character would replace the shortcut.
  // Shift and option still carry the MacBook's characters. Under secure event input nothing is attached: a password field
  // forces an ASCII-capable layout for key codes, an attached string would bypass it.
  static func charactersToAttach(_ text: String, flags: CGEventFlags, secure: Bool = false) -> String {
    if secure || flags.contains(.maskCommand) || flags.contains(.maskControl) { return "" }
    return text
  }

  // Puts the MacBook's characters on the event. The mini's layout is not consulted. Does not post.
  static func attachUnicode(_ ev: CGEvent, _ text: String) {
    let units = Array(text.utf16)
    guard !units.isEmpty else { return }
    units.withUnsafeBufferPointer { buf in
      guard let p = buf.baseAddress else { return }
      ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: p)
    }
  }

  // Reads the unicode back. Used by `--input-wire-check`. Does not post.
  static func unicodeMatches(_ text: String) -> Bool {
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return false }
    attachUnicode(ev, text)
    return eventText(ev) == text
  }

  // The characters `postKey` would attach for these flags. Does not post.
  static func eventText(for text: String, flags: CGEventFlags, secure: Bool = false) -> String? {
    guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true) else { return nil }
    ev.flags = flags
    attachUnicode(ev, charactersToAttach(text, flags: flags, secure: secure))
    return eventText(ev)
  }

  static func eventText(_ ev: CGEvent) -> String {
    let max = 64
    var n = 0
    var buf = [UniChar](repeating: 0, count: max)
    buf.withUnsafeMutableBufferPointer { raw in
      ev.keyboardGetUnicodeString(maxStringLength: max, actualStringLength: &n, unicodeString: raw.baseAddress)
    }
    guard n > 0, n <= max else { return "" }
    return String(utf16CodeUnits: buf, count: n)
  }

  // `bounds` is `CGDisplayBounds` of the `CGVirtualDisplay`: global points, origin at the top-left of that display, y down.
  // The wire is stream pixels with the same axis, so y is not flipped. Scale is bounds / stream pixels.
  // The wire carries a UInt16 that the client does not bound, so the pixel is clamped to the picture: a value past it would land on another display.
  static func globalPoint(x: UInt16, y: UInt16, streamW: Int, streamH: Int, bounds b: CGRect) -> CGPoint {
    let px = CGFloat(min(Int(x), streamW - 1)), py = CGFloat(min(Int(y), streamH - 1))
    return CGPoint(x: b.origin.x + px * b.width / CGFloat(streamW),
                   y: b.origin.y + py * b.height / CGFloat(streamH))
  }

  static func postPointer(_ m: PointerEventMessage, streamW: Int, streamH: Int, display: UInt32) -> Bool {
    guard streamW > 0, streamH > 0, display != 0 else { return false }
    let b = CGDisplayBounds(CGDirectDisplayID(display))
    guard b.width > 0, b.height > 0 else { return false }
    let p = globalPoint(x: m.x, y: m.y, streamW: streamW, streamH: streamH, bounds: b)
    guard let kind = mouseKind(m.kind, m.button) else { return false }
    guard let ev = CGEvent(mouseEventSource: nil, mouseType: kind.0, mouseCursorPosition: p, mouseButton: kind.1) else { return false }
    ev.setIntegerValueField(.mouseEventClickState, value: Int64(m.clickCount))
    ev.post(tap: .cghidEventTap)
    return true
  }

  struct ScrollPost { var posted: Bool; var phaseDropped: Bool }

  // Wire phases are `NSEvent.phase` / `momentumPhase` raw values. Axis 1 is vertical (`deltaY`), axis 2 horizontal (`deltaX`); signs are unchanged.
  static func postScroll(_ m: ScrollEventMessage) -> ScrollPost {
    let scroll = cgScrollPhase(m.phase)
    let momentum = cgMomentum(m.momentumPhase)
    let dropped = scroll == nil || momentum == nil
    let gesture = m.phase != 0 || m.momentumPhase != 0
    let integral = m.deltaX == m.deltaX.rounded() && m.deltaY == m.deltaY.rounded()
    let units: CGScrollEventUnit = (gesture || !integral) ? .pixel : .line
    guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 2,
                           wheel1: wheel(m.deltaY), wheel2: wheel(m.deltaX), wheel3: 0) else {
      return ScrollPost(posted: false, phaseDropped: dropped)
    }
    // FixedPtDelta is the line delta (`NSEvent.deltaY`); the initializer sets it to pixels / 10. Writing pixels there scrolled line-based apps 10x.
    if units == .pixel { ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1) }
    if let scroll { ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(scroll)) }
    if let momentum { ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum)) }
    ev.post(tap: .cghidEventTap)
    return ScrollPost(posted: true, phaseDropped: dropped)
  }

  // Main queue only. `TISCreateInputSourceList` asserts that queue and SIGTRAPs from `acu.streamer`.
  static func selectSource(_ id: String) -> Bool {
    guard let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() else { return false }
    let n = CFArrayGetCount(list)
    for i in 0..<n {
      guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
      let src = Unmanaged<TISInputSource>.fromOpaque(raw).takeUnretainedValue()
      guard let prop = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let found = Unmanaged<CFString>.fromOpaque(prop).takeUnretainedValue() as String
      if found == id { return TISSelectInputSource(src) == noErr }
    }
    return false
  }

  // The only call from `acu.streamer`. A direct `selectSource` on that queue SIGTRAPs.
  static func selectSourceOnMain(_ id: String, _ done: @escaping (Bool) -> Void) {
    DispatchQueue.main.async { done(selectSource(id)) }
  }

  // Main queue only, same assertion as `selectSource`.
  static func currentSourceID() -> String? {
    guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
    guard let prop = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(prop).takeUnretainedValue() as String
  }

  private static func mouseKind(_ kind: UInt8, _ button: UInt8) -> (CGEventType, CGMouseButton)? {
    switch (kind, button) {
    case (PointerEventMessage.move, _): return (.mouseMoved, .left)
    case (PointerEventMessage.down, 0): return (.leftMouseDown, .left)
    case (PointerEventMessage.up, 0): return (.leftMouseUp, .left)
    case (PointerEventMessage.drag, 0): return (.leftMouseDragged, .left)
    case (PointerEventMessage.down, 1): return (.rightMouseDown, .right)
    case (PointerEventMessage.up, 1): return (.rightMouseUp, .right)
    case (PointerEventMessage.drag, 1): return (.rightMouseDragged, .right)
    case (PointerEventMessage.down, 2): return (.otherMouseDown, .center)
    case (PointerEventMessage.up, 2): return (.otherMouseUp, .center)
    case (PointerEventMessage.drag, 2): return (.otherMouseDragged, .center)
    default: return nil
    }
  }

  // NSEventPhase: began 1, stationary 2, changed 4, ended 8, cancelled 16, mayBegin 32.
  // CGScrollPhase: began 1, changed 2, ended 4, cancelled 8, mayBegin 128. Stationary has no CG value.
  private static func cgScrollPhase(_ raw: UInt8) -> UInt32? {
    switch raw {
    case 0: return 0
    case 1: return 1
    case 4: return 2
    case 8: return 4
    case 16: return 8
    case 32: return 128
    default: return nil
    }
  }

  // NSEvent momentumPhase uses NSEventPhase. CGMomentumScrollPhase is none 0, begin 1, continue 2, end 3.
  private static func cgMomentum(_ raw: UInt8) -> UInt32? {
    switch raw {
    case 0: return 0
    case 1: return 1
    case 4: return 2
    case 8: return 3
    default: return nil
    }
  }

  private static func wheel(_ v: Float) -> Int32 {
    let r = Double(v.rounded())
    if r >= Double(Int32.max) { return Int32.max }
    if r <= Double(Int32.min) { return Int32.min }
    return Int32(r)
  }
}
