import AcuShared
import AppKit
import ApplicationServices
import Foundation

// MacOS and other apps' global hotkeys consume many combos before any window sees them (Cmd-Tab, Cmd-Shift-9 of a
// screenshot app). While capture is active a session event tap takes every key down/up whose flags hold Command or Control and
// sends it to the mini through `InputCapture.forwardSystemKey`; a short pass list stays on the MacBook. Everything else passes untouched.
enum SystemKeyTap {
  static let spaceKey: UInt16 = 49
  static let arrowKeys: Set<UInt16> = [123, 124, 125, 126]
  // Never forwarded (`InputCapture.forwardsKey`); they arrive as flagsChanged, the guard only keeps the rule closed.
  static let neverKeys: Set<UInt16> = [57, 63]

  // Pure: the key-down rule. Take (forward and swallow) or pass. Command or Control makes a combo; Option-only and Shift-only are
  // text (dead keys, layout characters) and stay on the window path. Pass list, stays on the MacBook with any other modifiers:
  // Space with Command or Control (Spotlight, input-source switch, Ctrl-Cmd-Space emoji picker that feeds `InputCapture.insert`) and
  // arrows with Control (Space switching, Mission Control, the way out of the full-screen window).
  static func shouldTake(keyCode: UInt16, flags: CGEventFlags, captureActive: Bool) -> Bool {
    guard captureActive, !neverKeys.contains(keyCode) else { return false }
    let command = flags.contains(.maskCommand), control = flags.contains(.maskControl)
    guard command || control else { return false }
    if keyCode == spaceKey { return false }
    if control && arrowKeys.contains(keyCode) { return false }
    return true
  }

  // Pure: the tap's decision for one event. `taken` holds the keyCodes whose key-down was taken. A key-up follows its down, not
  // the flags it carries: the modifier may be released before the key. A key-up whose down passed passes. Swallowing a taken up
  // when capture has since ended is right: the MacBook never saw the down.
  static func take(keyCode: UInt16, flags: CGEventFlags, isDown: Bool, captureActive: Bool, taken: inout Set<UInt16>) -> Bool {
    if isDown {
      guard shouldTake(keyCode: keyCode, flags: flags, captureActive: captureActive) else { return false }
      taken.insert(keyCode)
      return true
    }
    return taken.remove(keyCode) != nil
  }

  enum DisableAction { case reenable, remove }

  // Pure: what to do when the system disables the tap. nil = not a disable event. Without Accessibility a re-enabled
  // `.defaultTap` is a dead filter in front of every key on the Mac, so it is removed instead.
  static func disableAction(for type: CGEventType, trusted: Bool) -> DisableAction? {
    guard type == .tapDisabledByTimeout || type == .tapDisabledByUserInput else { return nil }
    return trusted ? .reenable : .remove
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: Bool, _ want: Bool) { if got != want { bad.append("SystemKeyTap \(name): \(got), want \(want)") } }
    let cmd: CGEventFlags = .maskCommand, ctrl: CGEventFlags = .maskControl
    func take(_ code: UInt16, _ flags: CGEventFlags, active: Bool = true) -> Bool { shouldTake(keyCode: code, flags: flags, captureActive: active) }
    expect("cmd-tab", take(48, cmd), true)
    expect("cmd-shift-tab", take(48, [cmd, .maskShift]), true)
    expect("cmd-backtick", take(50, cmd), true)
    expect("cmd-shift-9", take(25, [cmd, .maskShift]), true)
    expect("ctrl-c", take(8, ctrl), true)
    expect("cmd-q", take(12, cmd), true)
    expect("ctrl-tab", take(48, ctrl), true)
    expect("cmd-opt-tab", take(48, [cmd, .maskAlternate]), true)
    expect("cmd-ctrl-c", take(8, [cmd, ctrl]), true)
    expect("ctrl-shift-c", take(8, [ctrl, .maskShift]), true)
    expect("option-e", take(14, .maskAlternate), false)
    expect("shift-a", take(0, .maskShift), false)
    expect("plain a", take(0, []), false)
    expect("plain tab", take(48, []), false)
    expect("cmd-space", take(49, cmd), false)
    expect("ctrl-space", take(49, ctrl), false)
    expect("cmd-opt-space", take(49, [cmd, .maskAlternate]), false)
    expect("ctrl-cmd-space", take(49, [cmd, ctrl]), false)
    for code: UInt16 in [123, 124, 125, 126] {
      expect("ctrl-arrow \(code)", take(code, ctrl), false)
      expect("ctrl-shift-arrow \(code)", take(code, [ctrl, .maskShift]), false)
    }
    expect("cmd-left", take(123, cmd), true)
    expect("ctrl-fn", take(63, ctrl), false)
    expect("cmd-caps", take(57, cmd), false)
    expect("capture off cmd-tab", take(48, cmd, active: false), false)
    expect("capture off cmd-shift-9", take(25, [cmd, .maskShift], active: false), false)
    // Key-up follows its down, not its flags.
    var taken = Set<UInt16>()
    func step(_ code: UInt16, _ flags: CGEventFlags, down: Bool, active: Bool = true) -> Bool {
      SystemKeyTap.take(keyCode: code, flags: flags, isDown: down, captureActive: active, taken: &taken)
    }
    expect("down cmd-9 taken", step(25, cmd, down: true), true)
    expect("up 9 after cmd released taken", step(25, [], down: false), true)
    expect("second up 9 passes", step(25, [], down: false), false)
    expect("down plain 9 passes", step(25, [], down: true), false)
    expect("up 9 with cmd, down not taken, passes", step(25, cmd, down: false), false)
    expect("down cmd-space passes", step(49, cmd, down: true), false)
    expect("up space passes", step(49, [], down: false), false)
    expect("down cmd-c taken", step(8, cmd, down: true), true)
    expect("up c after capture off still taken", step(8, [], down: false, active: false), true)
    expect("taken set empty", taken.isEmpty, true)
    func expectAction(_ name: String, _ got: DisableAction?, _ want: DisableAction?) { if got != want { bad.append("SystemKeyTap \(name): \(String(describing: got)), want \(String(describing: want))") } }
    expectAction("timeout trusted", disableAction(for: .tapDisabledByTimeout, trusted: true), .reenable)
    expectAction("user input trusted", disableAction(for: .tapDisabledByUserInput, trusted: true), .reenable)
    expectAction("timeout untrusted", disableAction(for: .tapDisabledByTimeout, trusted: false), .remove)
    expectAction("user input untrusted", disableAction(for: .tapDisabledByUserInput, trusted: false), .remove)
    expectAction("key down untrusted", disableAction(for: .keyDown, trusted: false), nil)
    expectAction("key down trusted", disableAction(for: .keyDown, trusted: true), nil)
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}

// Owns the tap. Created lazily on the first capture activation where Accessibility is granted; main run loop only.
final class SystemKeyTapController {
  private weak var capture: InputCapture?
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var loggedNoAccess = false
  private var removing = false
  private var forwarded = 0
  private var takenKeys = Set<UInt16>()  // keyCodes whose key-down the tap took; their key-up is taken too
  private var flushScheduled = false

  init(capture: InputCapture) { self.capture = capture }

  // Called when capture turns on. No polling: a grant made later is seen on the next activation.
  // Never prompts: the grant is optional and is asked for only from the "Check Setup" sheet.
  func captureActivated() {
    guard tap == nil else { return }
    guard AXIsProcessTrusted() else {
      guard !loggedNoAccess else { return }
      loggedNoAccess = true
      acuLog("keys: Accessibility not granted for AcuLux Client: combos macOS or another app takes first (Cmd-Tab, global hotkeys) stay on this Mac, other combos are forwarded")
      return
    }
    let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    let callback: CGEventTapCallBack = { _, type, event, refcon in
      guard let refcon else { return Unmanaged.passUnretained(event) }
      return Unmanaged<SystemKeyTapController>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
    }
    guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                       eventsOfInterest: CGEventMask(mask), callback: callback,
                                       userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
      acuLog("keys: key tap could not be created")
      return
    }
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    tap = port
    source = src
    acuLog("keys: key tap created")
  }

  // Main run loop. `tap == nil` afterwards, so the next `captureActivated` re-checks the grant and recreates it.
  private func removeTap() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let tap { CFMachPortInvalidate(tap) }
    tap = nil
    source = nil
    removing = false
    acuLog("keys: key tap removed, Accessibility not granted for AcuLux Client")
  }

  private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    if let action = SystemKeyTap.disableAction(for: type, trusted: AXIsProcessTrusted()) {
      switch action {
      case .reenable:
        if let tap, !removing { CGEvent.tapEnable(tap: tap, enable: true) }
        acuLog("keys: key tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
      case .remove:
        // Never re-enable. Keep the tap disabled now; the port is invalidated off the callback's stack. A second disable
        // event before that runs finds `removing` set and does nothing.
        guard !removing, let tap else { break }
        removing = true
        CGEvent.tapEnable(tap: tap, enable: false)
        DispatchQueue.main.async { [weak self] in self?.removeTap() }
      }
      return Unmanaged.passUnretained(event)
    }
    guard type == .keyDown || type == .keyUp, let capture else { return Unmanaged.passUnretained(event) }
    noteTapDelay(event)
    let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
    let flags = NSEvent.ModifierFlags(rawValue: UInt(truncatingIfNeeded: event.flags.rawValue))
    if capture.takePasteKey(code: code, flags: flags, down: type == .keyDown,
                            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                            marked: event.getIntegerValueField(.eventSourceUserData) == TextPasteKey.hexVoiceMarker,
                            source: "system-tap",
                            characters: NSEvent(cgEvent: event)?.characters) {
      capture.onReceived?()
      return nil
    }
    guard SystemKeyTap.take(keyCode: code, flags: event.flags, isDown: type == .keyDown, captureActive: capture.isActive, taken: &takenKeys) else {
      return Unmanaged.passUnretained(event)
    }
    capture.forwardSystemKey(keyCode: code, flags: flags, down: type == .keyDown)
    if type == .keyDown { noteForwarded() }
    return nil
  }

  // CGEventTimestamp is mach absolute time in ticks (not ns on Apple silicon): the difference is converted with the timebase.
  // Measures how long the event waited before this callback ran on the main run loop, for every key the MacBook sees.
  private static let timebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
  }()
  private var delayN = 0
  private var delaySumMs = 0.0
  private var delayMaxMs = 0.0
  private var delayFlushScheduled = false

  private func noteTapDelay(_ event: CGEvent) {
    let nowTicks = mach_absolute_time()
    let ts = event.timestamp
    let ticks = nowTicks > ts ? nowTicks - ts : 0
    let ms = Double(ticks) * Double(Self.timebase.numer) / Double(Self.timebase.denom) / 1e6
    delayN += 1
    delaySumMs += ms
    delayMaxMs = max(delayMaxMs, ms)
    guard !delayFlushScheduled else { return }
    delayFlushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self else { return }
      self.delayFlushScheduled = false
      acuLog(String(format: "keys: tap delay avg/max %.1f/%.1f ms over %d events", self.delaySumMs / Double(self.delayN), self.delayMaxMs, self.delayN))
      self.delayN = 0; self.delaySumMs = 0; self.delayMaxMs = 0
    }
  }

  // At most one line per second, with the count.
  private func noteForwarded() {
    forwarded += 1
    guard !flushScheduled else { return }
    flushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self else { return }
      self.flushScheduled = false
      acuLog("keys: forwarded \(self.forwarded) Cmd/Ctrl combo key-downs in 1 s")
      self.forwarded = 0
    }
  }
}
