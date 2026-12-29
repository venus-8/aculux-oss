import AcuShared
import AppKit
import CoreGraphics
import Foundation

PermissionCheck.runIfAsked(server: true)  // `--permissions`: always exits, so it comes before everything
acuLogSetup()
if CommandLine.arguments.dropFirst().contains("--version") { print(acuBuildInfo(app: "acu-server").displayString); exit(0) }
// Does not take the server lock, open a window, or create a display. Selects the current input source
// through the same main-queue hop `noteInput` uses. A hop removed from `selectSourceOnMain` SIGTRAPs here.
if CommandLine.arguments.dropFirst().contains("--input-source-check") {
  guard let id = InputInject.currentSourceID() else { fputs("input-source-check: no current input source\n", stderr); exit(1) }
  let done = DispatchSemaphore(value: 0)
  var selected = false
  DispatchQueue.global(qos: .userInitiated).async {
    InputInject.selectSourceOnMain(id) { ok in
      selected = ok
      done.signal()
    }
  }
  let limit = Date().addingTimeInterval(5)
  while done.wait(timeout: .now()) == .timedOut {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    if Date() > limit { fputs("input-source-check: timed out\n", stderr); exit(1) }
  }
  if !selected { fputs("input-source-check: failed \(id)\n", stderr); exit(1) }
  print("input-source-check: ok \(id)")
  exit(0)
}
// Round-trip only. No display, no HID post, no input-source change.
if CommandLine.arguments.dropFirst().contains("--input-wire-check") {
  func fail(_ s: String) -> Never { fputs("input-wire-check: \(s)\n", stderr); exit(1) }
  if let error = DictationDelivery.selfCheck() { fail("dictation \(error)") }
  let key = KeyEventMessage(phase: KeyEventMessage.down, keyCode: 0, modifierFlags: 0)
  guard KeyEventMessage(payload: key.payload()) == key else { fail("key") }
  guard KeyEventMessage(payload: Data([9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])) == nil else { fail("key phase") }
  let ptr = PointerEventMessage(kind: PointerEventMessage.move, button: 0, clickCount: 0, x: 10, y: 20)
  guard PointerEventMessage(payload: ptr.payload()) == ptr else { fail("pointer") }
  guard PointerEventMessage(payload: Data([1, 9, 0, 0, 10, 0, 20])) == nil else { fail("pointer button") }
  let scr = ScrollEventMessage(deltaX: 1.5, deltaY: -2, phase: 4, momentumPhase: 0)
  guard ScrollEventMessage(payload: scr.payload()) == scr else { fail("scroll") }
  guard let src = InputSourceMessage(id: "com.apple.keylayout.Russian"),
        InputSourceMessage(payload: src.payload()) == src else { fail("source") }
  guard InputSourceMessage(id: "") == nil else { fail("source empty") }
  guard let paste = TextPasteMessage(text: "Первая строка\nEspañol 你好 👨‍👩‍👧"),
        TextPasteMessage(payload: paste.payload()) == paste else { fail("paste Unicode and newline") }
  guard TextPasteMessage(text: "") == nil, TextPasteMessage(payload: Data()) == nil,
        TextPasteMessage(payload: Data([0xC0, 0x80])) == nil else { fail("malformed paste payload") }
  let pasteParser = MessageParser(maxMessageLength: Pairing.maxMessageLength)
  let maxPaste = Data(repeating: 0x61, count: TextPasteMessage.maxBytes)
  pasteParser.append(wireMessage(.textPaste, maxPaste))
  guard let (type, payload) = pasteParser.next(), type == .textPaste,
        TextPasteMessage(payload: payload)?.payload() == maxPaste else { fail("paste at wire cap") }
  let oversized = maxPaste + Data([0x61])
  pasteParser.append(wireMessage(.textPaste, oversized))
  guard pasteParser.next() == nil, pasteParser.overflow,
        TextPasteMessage(payload: oversized) == nil else { fail("paste over wire cap") }
  let olderPeer = AuthResultMessage(code: AuthResultMessage.ok, flags: AuthResultMessage.flagPaired, value: 0, reason: "")
  let pastePeer = AuthResultMessage(code: AuthResultMessage.ok, flags: AuthResultMessage.flagTextPaste, value: 0, reason: "")
  guard olderPeer.pairedNow, !olderPeer.supportsTextPaste,
        let decodedPeer = AuthResultMessage(payload: pastePeer.payload()), decodedPeer.supportsTextPaste,
        !decodedPeer.pairedNow else { fail("paste capability preserves pairing flag") }
  let old = Data([KeyEventMessage.down, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  guard let bare = KeyEventMessage(payload: old), bare.text.isEmpty else { fail("old key") }
  let bad = Data([KeyEventMessage.down, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0xFF])
  guard KeyEventMessage(payload: bad) == nil else { fail("bad utf8") }
  for s in ["a", "й", "ñ", "á", "¿", "ü", "España", "€", "你", "👍", "👨‍👩‍👧"] {
    let m = KeyEventMessage(phase: KeyEventMessage.down, keyCode: 0, modifierFlags: 0, text: s)
    guard KeyEventMessage(payload: m.payload()) == m else { fail("wire \(s)") }
    guard InputInject.unicodeMatches(s) else { fail("event \(s)") }
  }
  guard InputInject.charactersToAttach("c", flags: .maskCommand).isEmpty else { fail("cmd") }
  guard InputInject.charactersToAttach("c", flags: .maskControl).isEmpty else { fail("ctrl") }
  guard InputInject.charactersToAttach("C", flags: .maskShift) == "C" else { fail("shift") }
  // A fresh key event already has the layout's character. The shortcut text must not be written over it: the event text is exactly
  // what an event with no text carries (compared with itself, so the check does not depend on the machine's layout).
  for (text, flags, name) in [("COPY", CGEventFlags.maskCommand, "cmd"), ("PASTE", .maskControl, "ctrl")] {
    guard let got = InputInject.eventText(for: text, flags: flags), got == InputInject.eventText(for: "", flags: flags), got != text else { fail("\(name) event") }
  }
  // Under secure event input nothing is attached, with or without modifiers; the event keeps what the layout gives a bare key.
  guard InputInject.charactersToAttach("й", flags: [], secure: true).isEmpty else { fail("secure") }
  guard InputInject.charactersToAttach("Й", flags: .maskShift, secure: true).isEmpty else { fail("secure shift") }
  guard InputInject.charactersToAttach("й", flags: [], secure: false) == "й" else { fail("insecure") }
  for flags in [CGEventFlags(), .maskShift] {
    guard let got = InputInject.eventText(for: "й", flags: flags, secure: true), got == InputInject.eventText(for: "", flags: flags), got != "й" else { fail("secure event") }
  }
  guard InputInject.eventText(for: "ñ", flags: .maskShift) == "ñ" else { fail("shift event") }
  guard InputInject.eventText(for: "ñ", flags: .maskAlternate) == "ñ" else { fail("option event") }

  // Key up and flags phases, and the older 11-byte body (no text) of each phase.
  for phase in [KeyEventMessage.up, KeyEventMessage.flags] {
    let m = KeyEventMessage(phase: phase, keyCode: 55, modifierFlags: 0x100000)
    guard KeyEventMessage(payload: m.payload()) == m else { fail("phase \(phase)") }
    let legacy = Data([phase, 0, 55, 0, 0, 0, 0, 0, 0x10, 0, 0])  // 0x100000 big-endian
    guard KeyEventMessage(payload: legacy) == m else { fail("legacy phase \(phase)") }
  }
  // Malformed key bodies: text longer than the cap, count past the bytes, bytes past the count, a count cut in half.
  func keyBody(count: UInt16, bytes: Int) -> Data {
    var d = Data([KeyEventMessage.down, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(count >> 8), UInt8(count & 0xFF)])
    d.append(Data(repeating: 0x61, count: bytes))
    return d
  }
  guard KeyEventMessage(payload: keyBody(count: UInt16(KeyEventMessage.maxTextBytes), bytes: KeyEventMessage.maxTextBytes)) != nil else { fail("text at cap") }
  guard KeyEventMessage(payload: keyBody(count: UInt16(KeyEventMessage.maxTextBytes + 1), bytes: KeyEventMessage.maxTextBytes + 1)) == nil else { fail("text over cap") }
  guard KeyEventMessage(payload: keyBody(count: 5, bytes: 2)) == nil else { fail("count past bytes") }
  guard KeyEventMessage(payload: keyBody(count: 1, bytes: 2)) == nil else { fail("bytes past count") }
  guard KeyEventMessage(payload: Data(keyBody(count: 0, bytes: 0).prefix(12))) == nil else { fail("half count") }
  guard KeyEventMessage(payload: Data([KeyEventMessage.down, 0, 8])) == nil else { fail("short key") }
  guard KeyEventMessage(payload: Data([0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0])) == nil else { fail("key phase 0") }
  // Malformed pointer and scroll bodies.
  guard PointerEventMessage(payload: Data([1, 0, 0, 0, 10, 0])) == nil else { fail("short pointer") }
  guard PointerEventMessage(payload: Data([1, 0, 0, 0, 10, 0, 20, 0])) == nil else { fail("long pointer") }
  guard PointerEventMessage(payload: Data([0, 0, 0, 0, 10, 0, 20])) == nil else { fail("pointer kind 0") }
  guard ScrollEventMessage(payload: Data(repeating: 0, count: 9)) == nil else { fail("short scroll") }
  guard ScrollEventMessage(payload: Data(repeating: 0, count: 11)) == nil else { fail("long scroll") }

  // What a release posts. HeldInput only lists events; nothing is posted here.
  func down(_ code: UInt16) -> KeyEventMessage { KeyEventMessage(phase: KeyEventMessage.down, keyCode: code, modifierFlags: 0) }
  func flagsEvent(_ f: UInt64) -> KeyEventMessage { KeyEventMessage(phase: KeyEventMessage.flags, keyCode: 55, modifierFlags: f) }
  let flagsZero = KeyEventMessage(phase: KeyEventMessage.flags, keyCode: 0, modifierFlags: 0)
  var held = HeldInput()
  guard held.releaseEvents().keys.isEmpty, held.releaseEvents().pointers.isEmpty else { fail("release idle") }
  held.notePosted(flagsEvent(0x100000))  // Cmd held, no key down
  guard held.releaseEvents().keys == [flagsZero] else { fail("release modifier only") }
  held.notePosted(flagsEvent(0))
  guard held.releaseEvents().keys.isEmpty else { fail("release after flags 0") }
  held.notePosted(down(8)); held.notePosted(down(0))
  let both = held.releaseEvents().keys
  guard both.map(\.keyCode) == [0, 8, 0], both.map(\.phase) == [KeyEventMessage.up, KeyEventMessage.up, KeyEventMessage.flags], both.last == flagsZero else { fail("release keys") }
  held.notePosted(KeyEventMessage(phase: KeyEventMessage.up, keyCode: 8, modifierFlags: 0))
  held.notePosted(KeyEventMessage(phase: KeyEventMessage.up, keyCode: 0, modifierFlags: 0))
  guard held.releaseEvents().keys.isEmpty else { fail("release after ups") }
  held.notePosted(PointerEventMessage(kind: PointerEventMessage.down, button: 1, clickCount: 1, x: 7, y: 9))
  guard held.releaseEvents().pointers == [PointerEventMessage(kind: PointerEventMessage.up, button: 1, clickCount: 0, x: 7, y: 9)] else { fail("release button") }
  held.notePosted(flagsEvent(0x20000))
  held.clear()
  guard held.releaseEvents().keys.isEmpty, held.releaseEvents().pointers.isEmpty else { fail("release after clear") }
  // The release names what it lets go; a drag or up with no down here is one episode line.
  // Down/up also return an edge line; the first stray drag returns one immediate line, further stray drags do not.
  held.notePosted(PointerEventMessage(kind: PointerEventMessage.down, button: 1, clickCount: 1, x: 1, y: 1))
  held.notePosted(down(8)); held.notePosted(flagsEvent(0x120000))
  guard held.summary == "buttons right, keys 1, modifiers shift+command" else { fail("held summary: \(held.summary)") }
  held.clear()
  func pev(_ kind: UInt8, _ button: UInt8, clicks: UInt8 = 0) -> PointerEventMessage {
    PointerEventMessage(kind: kind, button: button, clickCount: clicks, x: 1, y: 1)
  }
  let firstStray = held.notePosted(pev(PointerEventMessage.drag, 1))
  guard firstStray.count == 1,
        firstStray[0] == "input: drag right with no button down, modifiers none" else { fail("stray first drag: \(firstStray)") }
  guard held.notePosted(pev(PointerEventMessage.drag, 1)).isEmpty else { fail("stray drag flood") }
  let strayUp = held.notePosted(pev(PointerEventMessage.up, 1, clicks: 1))
  guard strayUp.count == 1, strayUp[0].hasPrefix("input: button up right clicks 1 modifiers none hold") else { fail("stray up edge: \(strayUp)") }
  let episode = held.notePosted(pev(PointerEventMessage.move, 0))
  guard episode.count == 1, episode[0].hasSuffix("drag 2, up 1, buttons right") else { fail("stray episode line: \(episode)") }
  guard held.notePosted(pev(PointerEventMessage.move, 0)).isEmpty, held.takeStray() == nil else { fail("stray episode repeats") }
  let matchedDown = held.notePosted(pev(PointerEventMessage.down, 0, clicks: 2))
  guard matchedDown.count == 1,
        matchedDown[0] == "input: button down left clicks 2 modifiers none" else { fail("down edge: \(matchedDown)") }
  guard held.notePosted(pev(PointerEventMessage.drag, 0)).isEmpty, held.takeStray() == nil else { fail("matched drag counted") }
  let matchedUp = held.notePosted(pev(PointerEventMessage.up, 0, clicks: 2))
  guard matchedUp.count == 1, matchedUp[0].hasPrefix("input: button up left clicks 2 modifiers none hold"),
        matchedUp[0].hasSuffix(" s") else { fail("up edge hold: \(matchedUp)") }
  // Per-second button tally; moves, drags and scrolls are not counted, and an empty second has no suffix.
  var tally = ButtonTally()
  guard tally.suffix.isEmpty else { fail("button tally empty") }
  tally.note(pev(PointerEventMessage.move, 0)); tally.note(pev(PointerEventMessage.drag, 1))
  guard tally.suffix.isEmpty else { fail("button tally ignores move and drag") }
  tally.note(pev(PointerEventMessage.down, 1)); tally.note(pev(PointerEventMessage.up, 1))
  guard tally.suffix == ", buttons right 1/1" else { fail("button tally right: \(tally.suffix)") }
  tally.note(pev(PointerEventMessage.down, 0)); tally.note(pev(PointerEventMessage.down, 0)); tally.note(pev(PointerEventMessage.up, 0))
  tally.note(pev(PointerEventMessage.up, 0)); tally.note(pev(PointerEventMessage.down, 1))
  guard tally.suffix == ", buttons left 2/2 right 2/1" else { fail("button tally two: \(tally.suffix)") }
  var lone = ButtonTally(); lone.note(pev(PointerEventMessage.up, 1))
  guard lone.suffix == ", buttons right 0/1" else { fail("button tally lone up: \(lone.suffix)") }
  // Shared edge-line shape (named modifiers, hold on up only).
  guard InputNames.buttonEdge(up: false, button: 1, clicks: 1, modifiers: 0x120000, hold: nil)
          == "input: button down right clicks 1 modifiers shift+command" else { fail("button edge down") }
  guard InputNames.buttonEdge(up: true, button: 0, clicks: 2, modifiers: 0, hold: 1.5)
          == "input: button up left clicks 2 modifiers none hold 1.50 s" else { fail("button edge up") }
  guard InputNames.buttonEdge(up: true, button: 2, clicks: 0, modifiers: 0, hold: nil)
          == "input: button up other 2 clicks 0 modifiers none hold ?" else { fail("button edge hold unknown") }
  held.clear()

  // A pointer past the picture stays on the virtual display.
  let vd = CGRect(x: 1512, y: 100, width: 1920, height: 1080)
  for (x, y) in [(UInt16.max, UInt16.max), (3840, 2160), (0, 0), (3839, 2159)] {
    let p = InputInject.globalPoint(x: x, y: y, streamW: 3840, streamH: 2160, bounds: vd)
    guard p.x >= vd.minX, p.x < vd.maxX, p.y >= vd.minY, p.y < vd.maxY else { fail("pointer outside display \(x),\(y)") }
  }
  let mid = InputInject.globalPoint(x: 1920, y: 1080, streamW: 3840, streamH: 2160, bounds: vd)
  guard mid == CGPoint(x: vd.midX, y: vd.midY) else { fail("pointer scale") }

  // Which connections may evict a live session of the same clientId.
  guard !Streamer.mayReplaceSameClient(proofKind: 0, codeVerified: false) else { fail("supersede no proof") }
  guard Streamer.mayReplaceSameClient(proofKind: 1, codeVerified: false) else { fail("supersede secret") }
  guard Streamer.mayReplaceSameClient(proofKind: 0, codeVerified: true) else { fail("supersede code") }

  // The Spotlight route from the symbolic hotkey entry and the action message; nothing is read from preferences or posted.
  if let bad = SpotlightAction.selfCheck() { fail(bad) }
  print("input-wire-check: ok en ru es cjk emoji shortcuts phases malformed release clamp supersede spotlight")
  exit(0)
}
// Keyframe decision per transport event. Pure: no Streamer, no socket, no encoder.
if CommandLine.arguments.dropFirst().contains("--transport-check") {
  func fail(_ s: String) -> Never { fputs("transport-check: \(s)\n", stderr); exit(1) }
  typealias D = Streamer.KeyframeDecision
  func d(_ prores: Bool, _ code: UInt8, _ open: Bool) -> D { Streamer.keyframeDecision(isProRes: prores, code: code, gateOpen: open) }
  // Code 4 (evicted frame): now when the gate is open, held until it opens otherwise, never dropped.
  guard d(false, 4, true) == .now else { fail("gap, gate open: \(d(false, 4, true))") }
  guard d(false, 4, false) == .pending else { fail("gap, gate closed: \(d(false, 4, false))") }
  // UDP -> TCP (0 user, 2 stall, 3 hello timeout) and TCP -> UDP (1): the first frame on the new transport is a keyframe, gate or not.
  for code: UInt8 in [0, 1, 2, 3] {
    for open in [true, false] { guard d(false, code, open) == .now else { fail("switch code \(code), gate open \(open): \(d(false, code, open))") } }
  }
  // ProRes is intra-only: no extra keyframes for any event.
  for code: UInt8 in 0...4 {
    for open in [true, false] { guard d(true, code, open) == .none else { fail("prores code \(code), gate open \(open): \(d(true, code, open))") } }
  }
  print("transport-check: ok gap pending switch prores")
  exit(0)
}
if CommandLine.arguments.dropFirst().contains("--preflight") {
  let granted = CGPreflightScreenCaptureAccess()
  print("screen recording: \(granted ? "granted" : "denied")")
  exit(granted ? 0 : 1)
}

// MARK: arguments (--size WxH --fps N --profile 444|main --port P)

// No arguments (Finder, Dock, `open`; a bare -psn_ token is not an argument) = UI launch: settings from UserDefaults, server window, server
// stopped until Start. Any argument = flags only, as before: the server starts at once, no window.
let uiMode = CommandLine.arguments.dropFirst().allSatisfy { $0.hasPrefix("-psn_") }
installLogSink(unified: uiMode)
var flagConfig = ServerConfig()
var logDir: String?  // nil: stdout only; the client's forwarded lines are printed with the prefix "[client] "
let uiSettings: ServerSettings? = uiMode ? ServerSettings() : nil

func settingsConfig(_ s: ServerSettings) -> ServerConfig {
  var c = ServerConfig()
  c.size = s.string("size"); c.fps = s.int("fps"); c.profile = s.string("profile")
  c.port = UInt16(clamping: s.int("port")); c.cursor = s.string("cursor")
  c.codec = s.string("codec"); c.prores = s.string("prores")
  c.transport = s.string("transport"); c.udpPayload = s.int("udpPayload")
  c.keepAwake = s.bool("keepAwake")
  if uiSelfTestEnabled { c.port = uiSelfTestPort; c.bonjourType = uiSelfTestBonjourType }  // never collides with a real server on 47800
  return c
}

// Honoured only on the UI self-test server, and only when this bundle is not under /Applications. The digits are not logged.
func honouredServerTestPairCode() -> String? {
  guard let raw = selfTestEnv["ACU_TEST_PAIR_CODE"] else { return nil }
  guard Pairing.sixDigits(raw) != nil, uiSelfTestEnabled, !Pairing.bundleUnderApplications() else {
    acuLog("auth: test pair code ignored")
    return nil
  }
  return raw
}

// Honoured only on the UI self-test server, and only when this bundle is not under /Applications. Never written to defaults.
func honouredTestRequireCode() -> Bool {
  guard let raw = selfTestEnv["ACU_TEST_REQUIRE_CODE"] else { return false }
  guard raw == "1", uiSelfTestEnabled, !Pairing.bundleUnderApplications() else {
    acuLog("auth: test require code ignored")
    return false
  }
  return true
}

if let uiSettings {
  acuLog("ui: launched from Finder (no arguments), settings from defaults: \(uiSettings.summary)")
} else {
  var a = CommandLine.arguments.dropFirst()
  while let k = a.popFirst() {
    if k == "--keep-awake" { flagConfig.keepAwake = true; continue }
    guard let v = a.popFirst() else { break }
    switch k {
    case "--size": flagConfig.size = v
    case "--fps": flagConfig.fps = Int(v) ?? 30
    case "--profile": flagConfig.profile = v
    case "--port": flagConfig.port = UInt16(v) ?? Acu.defaultPort
    case "--log-dir": logDir = v
    case "--bonjour-type": flagConfig.bonjourType = v
    case "--cursor": flagConfig.cursor = v
    case "--codec": flagConfig.codec = v
    case "--prores": flagConfig.prores = v
    case "--transport": flagConfig.transport = v
    case "--udp-payload": flagConfig.udpPayload = Int(v) ?? 0
    default: print("unknown argument \(k)"); exit(2)
    }
  }
  guard flagConfig.isValid else {
    print("usage: acu-server [--size WxH] [--fps N] [--profile 444|main] [--port P] [--bonjour-type T] [--log-dir D] [--cursor overlay|video] [--codec auto|hevc|prores] [--prores 4444|422hq] [--transport udp|tcp] [--udp-payload 512..\(UdpVideo.maxPayload)] [--keep-awake] | --preflight | --version"); exit(2)
  }
}
acuLog(acuBuildInfo(app: "acu-server").displayString)
if let logDir {
  let files = LogFiles(dir: URL(fileURLWithPath: logDir).standardizedFileURL.path)
  logFiles = files
  acuLog("logs: \(files.dir)/server.log, \(files.dir)/client.log")
}
if let uiSettings, uiSettings.bool("logFiles") { setLogFilesEnabled(true) }

// The flags path needs the permission before anything starts; the UI path checks it on Start and explains inline.
if !uiMode && !CGPreflightScreenCaptureAccess() {
  print("Screen Recording is not granted to this terminal. Grant it in System Settings > Privacy & Security > Screen & System Audio Recording, restart the terminal, run again.")
  exit(3)
}

// MARK: server

let controller = ServerController(config: { uiSettings.map(settingsConfig) ?? flagConfig }, alwaysOpenUdp: uiMode, keepAwakeSource: uiMode ? "settings" : "flag", followClientSize: uiMode, requireAuth: uiMode)

// A second signal or Quit while terminate is waiting logs once and does not start another exit.
// The wait runs on a main-actor task so screensDidWake and the display's main-queue callbacks can run.
var serverExitStarted = false
var serverExitDuplicateLogged = false

func releaseAndExit(_ why: String) {
  if serverExitStarted {
    if !serverExitDuplicateLogged {
      serverExitDuplicateLogged = true
      acuLog("release: already shutting down, ignoring \(why)")
    }
    return
  }
  serverExitStarted = true
  Task { @MainActor in
    await controller.terminate(reason: why)
    exit(0)
  }
}
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
  let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  s.setEventHandler {
    logQuitRequest("signal \(sig)")
    if !serverExitStarted { acuLog("signal \(sig), shutting down") }
    releaseAndExit("signal")
  }
  s.resume()
  return s
}

var serverWindow: ServerWindow?  // uiMode only
var statusUI: StatusUI!
// Menu item and window checkbox are one setting: apply once, mirror to the other control, persist on a UI launch.
func applyKeepAwake(_ on: Bool, source: String) {
  controller.streamer?.setKeepAwake(on, source: source)
  statusUI.setKeepAwakeState(on)
  serverWindow?.syncKeepAwake(on)
  uiSettings?.set("keepAwake", on)
}
statusUI = StatusUI(display: { controller.config.size }, keepAwake: flagConfig.keepAwake || (uiSettings?.bool("keepAwake") ?? false), setKeepAwake: { applyKeepAwake($0, source: "menu") })

private var restartForSettings = false
func restartServerForSettings() {
  guard controller.state == .running else { return }
  restartForSettings = true
  acuLog("ui: restart to apply codec and transport")
  controller.stop(reason: "settings apply")
}

func toggleServer(source: String) {
  switch controller.state {
  case .stopped: acuLog("ui: start requested"); controller.start()
  case .running: acuLog("ui: stop requested"); controller.stop(reason: "stop requested (\(source))")
  default: break
  }
}

// Dock icon + app menu, or status item only, when the window is closed.
// A visible window forces .regular in ServerWindow.show. The bundle has no LSUIElement, so a UI launch defaults to the Dock.
func applyPresence(_ v: String) {
  let policy: NSApplication.ActivationPolicy = v == "menubar" ? .accessory : .regular
  guard NSApp.activationPolicy() != policy else { return }
  NSApp.setActivationPolicy(policy)
  acuLog("ui: presence \(v), activation \(policy == .accessory ? "accessory" : "regular")")
}

if uiMode { claimServerUIOrExit() }  // before NSApplication: a second launch must not become another app
let app = NSApplication.shared
if let uiSettings {
  let initial = settingsConfig(uiSettings)
  let requireCode = uiSelfTestEnabled ? honouredTestRequireCode() : uiSettings.bool("requirePairingCode")
  controller.requirePairingCode = requireCode
  controller.persistPairedClients = !uiSelfTestEnabled
  let win = ServerWindow(
    actions: ServerWindowActions(
      toggleServer: { toggleServer(source: "window") },
      setCodec: { uiSettings.set("codec", $0) },
      setTransport: { uiSettings.set("transport", $0) },
      setPresence: { v in
        uiSettings.set("presence", v)
        acuLog("ui: presence \(v)")
        serverWindow?.show()  // window stays in the Dock; the saved value applies when it closes
      },
      setKeepAwake: { applyKeepAwake($0, source: "window") },
      setOpenAtLogin: { on in
        uiSettings.set("openAtLogin", on)
        guard !uiSelfTestEnabled, selfTestEnv["ACU_UI_RENDER"] == nil else { return }
        LoginItem.sync(intentOn: on, launch: false)
      },
      setLogFiles: { uiSettings.set("logFiles", $0); setLogFilesEnabled($0) },
      setShowLog: { uiSettings.set("showLog", $0) },
      openScreenRecordingSettings: {
        _ = CGRequestScreenCaptureAccess()  // makes sure the app is listed in the pane before it opens
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
      },
      relaunch: { relaunchServerAndExit() },
      quit: { logQuitRequest("Quit Server button"); releaseAndExit("quit") },
      restartToApply: { restartServerForSettings() },
      setRequirePairingCode: { on in
        controller.setRequirePairingCode(on)
        guard !uiSelfTestEnabled, selfTestEnv["ACU_UI_RENDER"] == nil else { return }
        uiSettings.set("requirePairingCode", on)
      },
      forgetClient: { controller.forgetClient($0) },
      cancelPairing: { controller.streamer?.cancelPairingWindow() }),
    display: "\(ServerWindow.screenText(size: initial.size, fps: initial.fps))", codec: initial.codec, transport: initial.transport, presence: uiSettings.string("presence"),
    keepAwake: initial.keepAwake, logFiles: uiSettings.bool("logFiles"), showLog: uiSettings.bool("showLog"), openAtLogin: uiSettings.bool("openAtLogin"), requirePairingCode: requireCode)
  serverWindow = win
  win.onClose = { applyPresence(uiSettings.string("presence")) }
  if let dir = selfTestEnv["ACU_UI_RENDER"] { MainActor.assumeIsolated { renderWindowStates(win, dir: dir) }; exit(0) }  // offscreen PNGs, no window on screen, no login-item change
  // Not during render (already exited). The UI self-test shares `dev.acu-lux.server` with the installed server, so its id stays in memory and its keychain service is the test one.
  if !uiSelfTestEnabled {
    uiSettings.migratePairingV1()
    if let id = uiSettings.ensureServerId() { controller.serverId = id } else { acuLog("pairing: no serverId") }
    LoginItem.sync(intentOn: uiSettings.bool("openAtLogin"), launch: true)
  } else {
    if let id = Pairing.randomUUID() { controller.serverId = id } else { acuLog("pairing: no serverId") }
    controller.pairingService = Pairing.serverServiceTest
  }
  controller.testPairCode = honouredServerTestPairCode()
  controller.onDisplayMode = { win.setDisplayInfo($0) }
  statusUI.openWindow = { win.show() }
  statusUI.showOnLaunch = uiSettings.string("presence") != "menubar"
  statusUI.toggleServer = { toggleServer(source: "menu") }
  statusUI.onLaunched = { acuLog("ui: auto-start on launch"); toggleServer(source: "launch") }  // The Start path; a missing grant shows the inline notice and stays Stopped
  controller.onState = { s in
    if s == .starting { let c = controller.config; win.setDisplayInfo("\(ServerWindow.screenText(size: c.size, fps: c.fps))") }
    win.setState(s)
    statusUI.setServerState(s)
    if s == .stopped, restartForSettings {
      restartForSettings = false
      acuLog("ui: starting again after settings apply")
      controller.start()
    }
  }
  controller.onPermission = { relaunch in
    if relaunch {
      win.showNotice("Permission granted: restart required", "Capture cannot start in this process. Relaunch AcuLux Server to start the server.", settings: false, relaunch: true)
    } else {
      win.showNotice("Allow screen recording", "Turn on AcuLux Server under Screen & System Audio Recording, then press Start.", settings: true, relaunch: false)
    }
  }
  controller.onFailure = { msg, _ in win.showNotice("Server could not start", msg, settings: false, relaunch: false) }
  applyPresence(uiSettings.string("presence"))
  app.mainMenu = {
    let main = NSMenu(), appItem = NSMenuItem(), m = NSMenu()
    m.addItem(withTitle: "About AcuLux Server", action: #selector(StatusUI.showAbout(_:)), keyEquivalent: "").target = statusUI
    m.addItem(.separator())
    m.addItem(withTitle: "Quit AcuLux Server", action: #selector(StatusUI.quitFromAppMenu), keyEquivalent: "q").target = statusUI
    appItem.submenu = m
    main.addItem(appItem)
    return main
  }()
} else {
  app.setActivationPolicy(.accessory)  // flags path: menu bar item only, no Dock icon, no focus
  controller.onFailure = { msg, code in acuLog("server failed: \(msg)"); exit(code) }
  controller.start()
}
controller.onSnapshot = { statusUI.apply($0); serverWindow?.apply($0) }
// Night audit: sleep/wake lines in server.log. Main-queue observers, tokens kept for the process lifetime.
let sleepObservers = [
  (NSWorkspace.screensDidSleepNotification, "display: asleep"), (NSWorkspace.screensDidWakeNotification, "display: awake"),
].map { (name, line) in NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in acuLog(line) } }
// System sleep/wake with the system-awake assertion state and client count (replaces the bare `system: going to sleep` / `system: woke` lines).
let powerObservers = [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)].map { (name, sleeping) in
  NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
    if let st = controller.streamer { st.logSystemPower(sleeping: sleeping) }
    else { acuLog(sleeping ? "power: will sleep (system-awake assertion held: no, clients 0)" : "power: did wake (clients 0)") }
  }
}
app.delegate = statusUI
if uiSelfTestEnabled, let win = serverWindow {
  acuLog("selftest: ACU_UI_SELFTEST=1, port \(uiSelfTestPort), bonjour \(uiSelfTestBonjourType)")
  Task { @MainActor in await UiSelfTest(window: win, controller: controller).run() }
}
app.run()
