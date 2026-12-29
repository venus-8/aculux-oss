import AcuShared
import AppKit
import Carbon
import Foundation
import os

// Inverse of `CursorOverlay.update`: same `f`, `ox`, `oy`. y in the result grows down from the picture's top.
// Fit, stream 1000×500 px in a 200×200 pt view: f = 0.2, ox = 0, oy = 50 (letterbox, y down from the view's top).
// View point (100, 100), y up, is the centre of that picture → pixel (500, 250).
func picturePixel(viewPoint: CGPoint, viewSize: CGSize, streamPx: (w: Int, h: Int), fit: Bool, scale: CGFloat) -> (x: UInt16, y: UInt16)? {
  let pw = CGFloat(streamPx.w), ph = CGFloat(streamPx.h)
  guard pw > 0, ph > 0, viewSize.width > 0, viewSize.height > 0 else { return nil }
  guard viewPoint.x >= 0, viewPoint.y >= 0, viewPoint.x < viewSize.width, viewPoint.y < viewSize.height else { return nil }
  let s = scale > 0 ? scale : 2
  var f = 1 / s
  var ox: CGFloat = 0, oy: CGFloat = 0
  if fit {
    f = min(viewSize.width / pw, viewSize.height / ph)
    ox = (viewSize.width - pw * f) / 2
    oy = (viewSize.height - ph * f) / 2
  }
  guard f > 0 else { return nil }
  let x = (viewPoint.x - ox) / f
  let y = (viewSize.height - viewPoint.y - oy) / f
  guard x >= 0, y >= 0, x < pw, y < ph, x <= CGFloat(UInt16.max), y <= CGFloat(UInt16.max) else { return nil }
  return (UInt16(x), UInt16(y))
}

// Events are sent only while the stream window is key and the pointer is over the picture, and Use Universal Control is off.
// The server injects them when the connection used a stored secret. fn (keyCode 63) is never forwarded. Caps Lock (57) is flags only.
// A forwarded key-down or button-down is released when capture turns off, and modifier flags are cleared. Turning capture on sends the current modifier flags.
final class InputCapture {
  static func isHexVoice(_ event: NSEvent) -> Bool {
    event.cgEvent?.getIntegerValueField(.eventSourceUserData) == TextPasteKey.hexVoiceMarker
  }
  private weak var view: StreamView?
  private weak var link: Link?
  private var tracking: NSTrackingArea?
  private var trackingUpdate = false
  private var sourceToken: NSObjectProtocol?
  private var overPicture = false
  private var windowKey = false
  private var systemUCOff = true  // live system state; before the first read a missed call still captures
  private var active = false
  private var pasteKey = TextPasteKey()
  private let pasteCaptureGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
  var remoteTextPaste = false {
    didSet { if oldValue != remoteTextPaste { invalidateTextPaste() } }
  }
  var onReceived: (() -> Void)?  // Any event the stream view delivered, forwarded or not
  var isActive: Bool { active }
  var pointerOverPicture: Bool { overPicture }
  var isWindowKey: Bool { windowKey }
  var yieldsToUniversalControl: Bool { !systemUCOff }
  private var downLeft = false, downRight = false, downOther = false
  private var heldKeys = Set<UInt16>() // key-downs actually forwarded; a forwarded up removes the code
  private var heldButtons = Set<UInt8>() // pointer-downs actually sent
  private var buttonDownAt: [UInt8: TimeInterval] = [:] // SystemUptime of each sent down, for hold time on up
  private var sentFlags: UInt64 = 0 // Modifier bits of the last flags message handed to the link (0 after a release)
  // For the stall and reconnect log lines. `sent` is what the link was handed as down (a stall may have dropped it); `drag state`
  // is what makes the next pointer message a drag. Names and counts only, no key codes.
  var heldSummary: String {
    var drag: [UInt8] = []
    if downLeft { drag.append(0) }
    if downRight { drag.append(1) }
    if downOther { drag.append(2) }
    return "buttons sent \(InputNames.buttons(heldButtons)), drag state \(InputNames.buttons(drag)), keys \(heldKeys.count), modifiers \(InputNames.modifiers(sentFlags))"
  }
  private var lastPixel: (x: UInt16, y: UInt16)? // last stream pixel that was sent
  private var pendingPointer: PointerEventMessage?
  private var pendingStamp: TimeInterval?  // Timestamp of the event that made `pendingPointer`
  private var pendingQueue: TimeInterval?  // AppKit-side lateness of the same event
  private var lastPointerSend: TimeInterval = 0  // systemUptime of the last pointer send
  private var pointerWait = false
  private let pointerGap: TimeInterval = 1.0 / 120
  private let capsLockKey: UInt16 = 57
  private let fnKey: UInt16 = 63

  func attach(view: StreamView, link: Link) {
    if self.view !== view || self.link !== link { invalidateTextPaste() }
    self.view = view
    self.link = link
    if sourceToken == nil {
      sourceToken = DistributedNotificationCenter.default().addObserver(
        forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
        object: nil, queue: .main
      ) { [weak self] _ in self?.sourceChanged() }
    }
    installTracking(on: view)
    refreshUniversalControl()
    sync()
  }

  func stop() {
    if let view, let tracking { view.removeTrackingArea(tracking) }
    tracking = nil
    if let sourceToken { DistributedNotificationCenter.default().removeObserver(sourceToken) }
    sourceToken = nil
    let wasActive = active
    active = false
    pendingPointer = nil
    if wasActive { releaseHeld() }
    link?.clearInputSource()
  }

  func installTracking(on view: NSView) {
    if trackingUpdate { return }
    trackingUpdate = true
    defer { trackingUpdate = false }
    if let tracking { view.removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: view.bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: view, userInfo: nil)
    view.addTrackingArea(area)
    tracking = area
  }

  // Fresh read of the system state. Called when the stream window becomes key, on attach and after the user's toggle: not per event.
  func refreshUniversalControl() {
    let off = UniversalControl.liveCaptureActive()
    guard off != systemUCOff else { return }
    systemUCOff = off
    recompute()
  }

  func sync() {
    guard let view else { windowKey = false; overPicture = false; recompute(); return }
    guard let w = view.window else { windowKey = false; overPicture = false; recompute(); return }
    windowKey = w.isKeyWindow
    let local = view.convert(w.mouseLocationOutsideOfEventStream, from: nil)
    overPicture = view.streamPixel(at: local) != nil
    recompute()
  }

  // Moves and drags: at most 120/s, latest point wins. Downs, ups, keys, flags, scrolls and source changes are not coalesced.
  func pointerMoved(_ e: NSEvent, drag: Bool) {
    onReceived?()
    let queue = ProcessInfo.processInfo.systemUptime - e.timestamp
    guard let view, let px = locate(e, view) else { return }
    let kind: UInt8 = (drag || downLeft || downRight || downOther) ? PointerEventMessage.drag : PointerEventMessage.move
    coalesce(PointerEventMessage(kind: kind, button: dragButton(e, drag: drag), clickCount: clickCount(e), x: px.x, y: px.y), stamp: e.timestamp, queue: queue)
  }

  func pointerExited() {
    onReceived?()
    overPicture = false
    recompute()
  }

  func button(_ e: NSEvent, button: UInt8, up: Bool) {
    onReceived?()
    let queue = ProcessInfo.processInfo.systemUptime - e.timestamp
    switch button {
    case 0: downLeft = !up
    case 1: downRight = !up
    default: downOther = !up
    }
    // Flags are set before locate on purpose today: a down outside the picture can leave drag state set
    // and the next move over the picture goes out as drag (the server log diagnoses that).
    guard let view, let px = locate(e, view) else { return }
    let kind: UInt8 = up ? PointerEventMessage.up : PointerEventMessage.down
    sendPointerNow(PointerEventMessage(kind: kind, button: button, clickCount: clickCount(e), x: px.x, y: px.y),
                   stamp: e.timestamp, queue: queue, modifiers: UInt64(e.modifierFlags.rawValue))
  }

  func scroll(_ e: NSEvent) {
    onReceived?()
    guard let view, locate(e, view) != nil else { return }
    let msg = ScrollEventMessage(deltaX: Float(e.scrollingDeltaX), deltaY: Float(e.scrollingDeltaY),
                                 phase: UInt8(truncatingIfNeeded: e.phase.rawValue),
                                 momentumPhase: UInt8(truncatingIfNeeded: e.momentumPhase.rawValue))
    send(.scrollEvent, msg.payload(), stamp: e.timestamp)
  }

  // keyCode 63 is never forwarded. keyCode 57 is never a down or an up.
  func forwardsKey(_ e: NSEvent) -> Bool {
    e.keyCode != fnKey && e.keyCode != capsLockKey && active
  }

  // True when the event was forwarded.
  func key(_ e: NSEvent, phase: UInt8) -> Bool {
    guard forwardsKey(e) else { return false }
    let text = phase == KeyEventMessage.down ? Self.wireText(e.characters) : ""
    sendKey(phase: phase, keyCode: e.keyCode, flags: e.modifierFlags, text: text, stamp: e.timestamp)
    return true
  }

  // `text` is the string the MacBook already produced for this key. The mini does not apply its own layout.
  func sendProduced(_ e: NSEvent, _ text: String) {
    guard forwardsKey(e) else { return }
    sendKey(phase: KeyEventMessage.down, keyCode: e.keyCode, flags: e.modifierFlags, text: Self.wireText(text), stamp: e.timestamp)
  }

  private var swallowedUp = Set<UInt16>()

  // A dead key's down was not sent. Its up must not be sent either.
  func swallowUp(_ e: NSEvent) { swallowedUp.insert(e.keyCode) }

  func takeSwallowedUp(_ e: NSEvent) -> Bool { swallowedUp.remove(e.keyCode) != nil }

  func takePasteKey(code: UInt16, flags: NSEvent.ModifierFlags, down: Bool, isRepeat: Bool, marked: Bool = false, source: String = "appkit", characters: @autoclosure () -> String? = nil) -> Bool {
    if !down { return pasteKey.up(code: code) }
    let route = active && remoteTextPaste && !heldKeys.contains(code) ? link?.textPasteRoute : nil
    let inspect = windowKey && flags.contains(.command) && !isRepeat
    let text = inspect ? characters() : nil
    // A marked paste is taken whenever capture is on. With the option off it has no route and is swallowed,
    // else the mini would paste its own old clipboard.
    let decision = pasteKey.down(code: code, flags: flags, repeat: isRepeat, eligible: active,
                                 available: route != nil, marked: marked, characters: { inspect ? text : characters() })
    if inspect, (code == TextPasteKey.v || text?.lowercased() == "v") {
      let routeName = marked ? "hex-voice" : "unmarked"
      let outcome: String
      switch decision { case .paste: outcome = "read-text"; case .swallow: outcome = remoteTextPaste ? "drop-no-route" : "drop-option-off"; case .pass: outcome = active ? "forward-mini" : "pass-local" }
      acuLog("input: paste shortcut marker=\(marked) path=\(source)/\(routeName) decision=\(outcome) capture=\(active) enabled=\(remoteTextPaste) route=\(route != nil)")
    }
    switch decision {
    case .pass:
      return false
    case .swallow: return true
    case .paste:
      guard let route, let link else { return true }
      let state = pasteCaptureGeneration
      let generation = state.withLock { $0 }
      link.sendTextPaste(route: route) { state.withLock { $0 == generation } }
      return true
    }
  }

  // A text field being edited has the field editor, an NSTextView, as first responder. The stream view is not one.
  static func takesLocalText(_ responder: NSResponder?) -> Bool { (responder as? NSTextView)?.isEditable == true }

  // Text from the dictation socket: the guards of `takePasteKey` without a key, so no held-key or repeat case.
  func dictate(_ message: TextPasteMessage, gate: DictationGate) {
    dispatchPrecondition(condition: .onQueue(.main))
    let route = active && remoteTextPaste ? link?.textPasteRoute : nil
    let localField = Self.takesLocalText(NSApp.keyWindow?.firstResponder)
    let refusal = DictationOutcome.refusal(captureActive: active, localField: localField, optionOn: remoteTextPaste,
                                           locked: link?.textPasteLocked ?? false, routeAvailable: route != nil)
    acuLog("input: dictation socket capture=\(active) field=\(localField) enabled=\(remoteTextPaste) route=\(route != nil)")
    guard refusal == nil, let route, let link else { gate.refuse(refusal ?? .noRoute); return }
    let state = pasteCaptureGeneration
    let generation = state.withLock { $0 }
    link.sendDictatedText(message, route: route, gate: gate) { state.withLock { $0 == generation } }
  }

  private func invalidateTextPaste() { pasteCaptureGeneration.withLock { $0 &+= 1 } }

  // Nil when every case matches. No window, no link, no HID: capture is turned on and off through its own state.
  static func selfCheck() -> String? {
    guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0, windowNumber: 0,
                                      context: nil, characters: "", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14),
          let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                    context: nil, characters: "e", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14)
    else { return "cannot build key events" }
    var bad: [String] = []
    let c = InputCapture()
    c.systemKeysEnabled = false
    c.windowKey = true
    c.overPicture = true
    c.recompute()
    if !c.active { bad.append("capture did not turn on") }
    // A marked Command-V with the paste option off, through the real call.
    c.remoteTextPaste = false
    let pasteV = { (down: Bool, marked: Bool) in
      c.takePasteKey(code: TextPasteKey.v, flags: .command, down: down, isRepeat: false, marked: marked, characters: "v")
    }
    if !pasteV(true, true) || !pasteV(false, true) { bad.append("option off: a marked paste or its key-up reaches the mini") }
    if pasteV(true, false) { bad.append("option off: a manual Command-V is taken") }
    let editable = NSTextView(), readOnly = NSTextView()
    readOnly.isEditable = false
    if !takesLocalText(editable) || takesLocalText(readOnly) || takesLocalText(NSView()) || takesLocalText(nil) { bad.append("local field detection") }
    c.swallowUp(down)  // Option+E: a dead key's down, only marked
    c.windowKey = false  // Cmd-Tab before the key is released
    c.recompute()
    if c.active { bad.append("capture did not turn off") }
    if pasteV(true, true) { bad.append("capture off: a marked paste is taken") }
    if c.takeSwallowedUp(up) { bad.append("swallowed up survives capture off: the next plain `e` up would be dropped") }
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }

  private func sendKey(phase: UInt8, keyCode: UInt16, flags: NSEvent.ModifierFlags, text: String, stamp: TimeInterval? = nil) {
    let msg = KeyEventMessage(phase: phase, keyCode: keyCode, modifierFlags: UInt64(flags.rawValue), text: text)
    guard send(.keyEvent, msg.payload(), stamp: stamp) else { return }
    if phase == KeyEventMessage.down { heldKeys.insert(keyCode) }
    else if phase == KeyEventMessage.up { heldKeys.remove(keyCode) }
  }

  // Emoji picker and an input method call this with the finished string. Not a keyCode.
  func insert(_ s: String) {
    guard active else { return }
    let text = Self.wireText(s)
    guard !text.isEmpty else { return }
    send(.keyEvent, KeyEventMessage(phase: KeyEventMessage.down, keyCode: 0, modifierFlags: 0, text: text).payload())
    send(.keyEvent, KeyEventMessage(phase: KeyEventMessage.up, keyCode: 0, modifierFlags: 0).payload())
  }

  // The characters the MacBook already produced. Layout, emoji and a custom keyboard are the same bytes.
  static func wireText(_ s: String?) -> String {
    guard let s, !s.isEmpty else { return "" }
    guard s.utf8.count <= KeyEventMessage.maxTextBytes else {
      acuLog("input: text of \(s.utf8.count) bytes is over the \(KeyEventMessage.maxTextBytes) byte limit and is not sent (a key goes without text and the mini applies its own layout)")
      return ""
    }
    return s
  }

  // A combo the system would consume (`SystemKeyTap`), taken by the event tap. Same `sendKey` as the window path, so
  // `heldKeys`, the release on capture loss and the modifier flags behave as for any key. The text is empty: Cmd keys carry none.
  func forwardSystemKey(keyCode: UInt16, flags: NSEvent.ModifierFlags, down: Bool) {
    onReceived?()
    guard active else { return }
    sendKey(phase: down ? KeyEventMessage.down : KeyEventMessage.up, keyCode: keyCode, flags: flags, text: "")
  }

  // An action the gesture tap took (the system pinch). The server decides how to run it; false when capture is off.
  @discardableResult
  func forwardSystemAction(_ action: UInt8) -> Bool {
    onReceived?()
    return send(.systemAction, SystemActionMessage(action: action).payload())
  }

  private lazy var systemKeys = SystemKeyTapController(capture: self)
  private lazy var pinchGesture = PinchGestureTapController(capture: self)
  private var systemKeysEnabled = true  // selfCheck turns it off: no Accessibility prompt, no tap

  func flags(_ e: NSEvent) {
    onReceived?()
    if e.keyCode == fnKey { return }
    guard active else { return }
    let msg = KeyEventMessage(phase: KeyEventMessage.flags, keyCode: e.keyCode, modifierFlags: UInt64(e.modifierFlags.rawValue))
    if send(.keyEvent, msg.payload(), stamp: e.timestamp) { sentFlags = msg.modifierFlags }
  }

  // Menu equivalents (Cmd-Q, Cmd-W, and the rest) are consumed only while capture is active. Otherwise the menu keeps them.
  func performKeyEquivalent(_ e: NSEvent) -> Bool {
    onReceived?()
    if takePasteKey(code: e.keyCode, flags: e.modifierFlags, down: true, isRepeat: e.isARepeat, marked: Self.isHexVoice(e), source: "appkit-menu", characters: e.characters) { return true }
    guard active, e.keyCode != fnKey, e.keyCode != capsLockKey else { return false }
    sendKey(phase: KeyEventMessage.down, keyCode: e.keyCode, flags: e.modifierFlags, text: Self.wireText(e.characters), stamp: e.timestamp)
    return true
  }

  private func sourceChanged() {
    guard active else { return }
    sendCurrentSource()
  }

  private func locate(_ e: NSEvent, _ view: StreamView) -> (x: UInt16, y: UInt16)? {
    windowKey = view.window?.isKeyWindow ?? false
    let local = view.convert(e.locationInWindow, from: nil)
    let px = view.streamPixel(at: local)
    let inside = px != nil
    if inside != overPicture { overPicture = inside }
    recompute()
    guard active else { return nil }
    return px
  }

  private func recompute() {
    let on = windowKey && overPicture && systemUCOff
    if on { claimResponder() }
    guard on != active else { return }
    active = on
    if on {
      sendCurrentSource()
      sendCurrentFlags()
      if systemKeysEnabled { systemKeys.captureActivated(); pinchGesture.captureActivated() }
    } else {
      pendingPointer = nil
      releaseHeld()
      link?.clearInputSource()
    }
  }

  // `active` is already false. Does not call `recompute`. A code that was never forwarded is not in `heldKeys`.
  // A swallowed dead-key up is dropped too: its key-up may land in another app, and the next plain up of that code must go out.
  private func releaseHeld() {
    invalidateTextPaste()
    swallowedUp.removeAll()
    let keys = heldKeys
    heldKeys.removeAll()
    for code in keys {
      let msg = KeyEventMessage(phase: KeyEventMessage.up, keyCode: code, modifierFlags: 0)
      link?.sendInput(.keyEvent, msg.payload())
    }
    let flags = KeyEventMessage(phase: KeyEventMessage.flags, keyCode: 0, modifierFlags: 0)
    link?.sendInput(.keyEvent, flags.payload())
    sentFlags = 0
    let buttons = heldButtons
    heldButtons.removeAll()
    let now = ProcessInfo.processInfo.systemUptime
    if let px = lastPixel {
      for button in buttons {
        let msg = PointerEventMessage(kind: PointerEventMessage.up, button: button, clickCount: 0, x: px.x, y: px.y)
        link?.sendInput(.pointerEvent, msg.payload())
        let hold = buttonDownAt.removeValue(forKey: button).map { now - $0 }
        logButtonEdge(up: true, button: button, clicks: 0, modifiers: 0, hold: hold)
      }
    }
    buttonDownAt.removeAll()
  }

  private func sendCurrentFlags() {
    let msg = KeyEventMessage(phase: KeyEventMessage.flags, keyCode: 0, modifierFlags: UInt64(NSEvent.modifierFlags.rawValue))
    link?.sendInput(.keyEvent, msg.payload())
    sentFlags = msg.modifierFlags
  }

  private func claimResponder() {
    guard let view, let w = view.window, w.isKeyWindow, w.firstResponder !== view else { return }
    w.makeFirstResponder(view)
  }

  private func sendCurrentSource() {
    guard active, let link else { return }
    guard let id = Self.keyboardInputSourceID() else { return }
    guard let msg = InputSourceMessage(id: id) else { link.noteLongInputSource(); return }
    link.sendInput(.inputSource, msg.payload())
  }

  private static func keyboardInputSourceID() -> String? {
    guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return nil }
    let id = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    return id.isEmpty ? nil : id
  }

  private func dragButton(_ e: NSEvent, drag: Bool) -> UInt8 {
    if !drag, !downLeft, !downRight, !downOther { return 0 }
    switch e.type {
    case .rightMouseDragged, .rightMouseDown, .rightMouseUp: return 1
    case .otherMouseDragged, .otherMouseDown, .otherMouseUp: return 2
    case .leftMouseDragged, .leftMouseDown, .leftMouseUp: return 0
    default:
      if downLeft { return 0 }
      if downRight { return 1 }
      if downOther { return 2 }
      return 0
    }
  }

  private func clickCount(_ e: NSEvent) -> UInt8 {
    let n = e.clickCount
    if n <= 0 { return 0 }
    if n > Int(UInt8.max) { return .max }
    return UInt8(n)
  }

  // Leading edge. A move after a quiet gap goes out at once; inside the gap the newest move waits for the rest of it
  // (one scheduled send at most). `queue` is the AppKit-side lateness (handler entry minus NSEvent.timestamp).
  private func coalesce(_ m: PointerEventMessage, stamp: TimeInterval, queue: TimeInterval) {
    let now = ProcessInfo.processInfo.systemUptime
    let remaining = pointerGap - (now - lastPointerSend)
    if !pointerWait, remaining <= 0 {
      pendingPointer = nil
      emitPointer(m, stamp: stamp, queue: queue)
      return
    }
    pendingPointer = m
    pendingStamp = stamp
    pendingQueue = queue
    guard !pointerWait else { return }
    pointerWait = true
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, remaining)) { [weak self] in
      guard let self else { return }
      self.pointerWait = false
      guard let pending = self.pendingPointer else { return }
      self.pendingPointer = nil
      guard self.active else { return }
      self.emitPointer(pending, stamp: self.pendingStamp, queue: self.pendingQueue)
    }
  }

  // A coalesced move still waiting goes out before the down or up, so the point is not left behind the click.
  private func sendPointerNow(_ m: PointerEventMessage, stamp: TimeInterval, queue: TimeInterval, modifiers: UInt64? = nil) {
    if let pending = pendingPointer {
      pendingPointer = nil
      emitPointer(pending, stamp: pendingStamp, queue: pendingQueue)
    }
    emitPointer(m, stamp: stamp, queue: queue, modifiers: modifiers)
  }

  private func emitPointer(_ m: PointerEventMessage, stamp: TimeInterval?, queue: TimeInterval?, modifiers: UInt64? = nil) {
    guard send(.pointerEvent, m.payload(), stamp: stamp, queue: queue) else { return }
    lastPointerSend = ProcessInfo.processInfo.systemUptime
    lastPixel = (m.x, m.y)
    if m.kind == PointerEventMessage.down {
      heldButtons.insert(m.button)
      buttonDownAt[m.button] = lastPointerSend
      logButtonEdge(up: false, button: m.button, clicks: m.clickCount, modifiers: modifiers ?? sentFlags, hold: nil)
    } else if m.kind == PointerEventMessage.up {
      heldButtons.remove(m.button)
      let hold = buttonDownAt.removeValue(forKey: m.button).map { lastPointerSend - $0 }
      logButtonEdge(up: true, button: m.button, clicks: m.clickCount, modifiers: modifiers ?? sentFlags, hold: hold)
    }
  }

  // Same shape as the server edge line (`InputNames.buttonEdge`).
  private func logButtonEdge(up: Bool, button: UInt8, clicks: UInt8, modifiers: UInt64, hold: TimeInterval?) {
    acuLog(InputNames.buttonEdge(up: up, button: button, clicks: clicks, modifiers: modifiers, hold: hold))
  }

  @discardableResult
  private func send(_ type: MessageType, _ payload: Data, stamp: TimeInterval? = nil, queue: TimeInterval? = nil) -> Bool {
    guard active, let link else { return false }
    // NSEvent.timestamp is seconds since boot, the same clock as systemUptime.
    if let stamp { link.inputCounters.delay(max(0, ProcessInfo.processInfo.systemUptime - stamp)) }
    if let queue { link.inputCounters.pointerQueue(max(0, queue)) }  // Pointer events only
    link.sendInput(type, payload)
    return true
  }
}
