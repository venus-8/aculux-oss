import AcuShared
import AppKit
import ApplicationServices
import CoreVideo
import Foundation
import IOSurface
import os

PermissionCheck.runIfAsked(server: false)  // `--permissions`: always exits, so it comes before everything
acuLogSetup()
// Check Setup rows and verdict. Dictation socket (bytes, guard decision, a listener in a temporary directory, this build's signature). Indicator decision, the Disable mapping, capture-follows-system decision, capture's held-key state, frame-reveal and status-dismiss decisions. No window, no display, no preference read or write.
if CommandLine.arguments.dropFirst().contains("--input-indicator-check") {
  let bad = [InputIndicator.selfCheck(), UniversalControl.selfCheck(), InputCapture.selfCheck(), TextPasteKey.selfCheck(), TextPasteCapture.selfCheck(), StreamReveal.selfCheck(), StatusDismiss.selfCheck(), StallMachine.selfCheck(), SystemKeyTap.selfCheck(), PinchGesture.selfCheck(), UdpStallWindow.selfCheck(), DictationCodec.selfCheck(), DictationSocket.selfCheck(), SetupCheck.selfCheck()].compactMap { $0 }
  if !bad.isEmpty { fputs("input-indicator-check: \(bad.joined(separator: "; "))\n", stderr); exit(1) }
  print("input-indicator-check: ok")
  exit(0)
}
if CommandLine.arguments.dropFirst().contains("--udp-check") { UdpSelfCheck.runAndExit() }  // Receive side of UDP, synthetic datagrams
if CommandLine.arguments.dropFirst().contains("--plate-check") { StalePlate.runAndExit() }  // Stale plate decision, no window
// Every client line also goes to the unified log: `/usr/bin/log show --predicate 'subsystem == "dev.acu-lux"'`; the link forwarder (to the server) is set once the Link exists.
let unifiedLogger = Logger(subsystem: "dev.acu-lux", category: "client")
var linkLogForward: ((String) -> Void)?
acuLogSink = { line in unifiedLogger.notice("\(line, privacy: .public)"); linkLogForward?(line) }

var host: String?, port = Acu.defaultPort, windowed = false, hudPinned = false, transportArg = "udp", flagLaunch = false
do {
  var a = CommandLine.arguments.dropFirst()
  while let k = a.popFirst() {
    switch k {
    case "--host": host = a.popFirst(); flagLaunch = true
    case "--port": port = UInt16(a.popFirst() ?? "") ?? Acu.defaultPort; flagLaunch = true
    case "--windowed": windowed = true; flagLaunch = true
    case "--hud": hudPinned = true; flagLaunch = true
    case "--transport":
      transportArg = a.popFirst() ?? ""
      flagLaunch = true
      if !["udp", "tcp"].contains(transportArg) { print("--transport takes udp or tcp"); exit(2) }
    case "--version": print(acuBuildInfo(app: "AcuLux Client").displayString); exit(0)
    default: print("usage: acu-client [--host H] [--port P] [--windowed] [--hud] [--transport udp|tcp] [--version]"); exit(2)
    }
  }
}
let env = ProcessInfo.processInfo.environment
let testMode = env["ACU_TEST"] == "1"
if testMode { windowed = true }
// A flag or ACU_TEST connects at once. A no-argument launch waits on the settings window.
let immediateConnect = flagLaunch || testMode
// Test hooks, flag launches and offscreen render never register or unregister the login item, and never write Universal Control.
var loginItemAllowed: Bool { !flagLaunch && !testMode && env["ACU_UI_SELFTEST"] != "1" && env["ACU_UI_RENDER"] == nil }
ClientSettings.register()

// The mini's cursor: the server sends position and shape as metadata, so the cursor is drawn here with no video latency.
// State lives outside the view because the first shape arrives before the first frame creates the window. Main thread only.
final class CursorOverlay {
  let layer = CALayer()
  private struct Shape { var image: CGImage; var w: CGFloat, h: CGFloat, hotX: CGFloat, hotY: CGFloat }  // size and hotspot in server points
  private var shapes: [UInt32: Shape] = [:]
  private var last: CursorMessage?
  private var loggedFirst = false

  init() {
    layer.anchorPoint = CGPoint(x: 0, y: 1)  // position = the image's top-left corner
    layer.contentsGravity = .resize
    layer.magnificationFilter = .linear
    layer.zPosition = 1
    layer.isHidden = true
    layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "hidden": NSNull(), "anchorPoint": NSNull(),
                     "opacity": NSNull(), "contentsScale": NSNull(), "zPosition": NSNull()]
  }

  func add(_ m: CursorShapeMessage) {
    guard let src = CGImageSourceCreateWithData(m.png as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
    if shapes.count > 64 { shapes.removeAll() }  // shapes are sent once per change; a stale id just hides the cursor until re-sent
    shapes[m.id] = Shape(image: img, w: CGFloat(img.width) / 2, h: CGFloat(img.height) / 2, hotX: CGFloat(m.hotX), hotY: CGFloat(m.hotY))
  }

  func set(_ m: CursorMessage) {
    if !loggedFirst { loggedFirst = true; acuLog("cursor mode: overlay (first cursor message from the server; the client draws the cursor)") }
    last = m
  }

  // `f`: view points per stream pixel and the offset of the picture inside the view, both exactly what the stream layer does:
  // Actual is topLeft gravity at the window's backing scale, Fit is .resizeAspect (centred, uniform scale).
  func update(viewSize: CGSize, streamPx: (w: Int, h: Int), fit: Bool, scale: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard let m = last, m.visible, let s = shapes[m.shapeId], streamPx.w > 0, streamPx.h > 0, m.dispW > 0 else { layer.isHidden = true; return }
    let pw = CGFloat(streamPx.w), ph = CGFloat(streamPx.h)
    var f = 1 / scale, ox: CGFloat = 0, oy: CGFloat = 0
    if fit {
      f = min(viewSize.width / pw, viewSize.height / ph)
      ox = (viewSize.width - pw * f) / 2; oy = (viewSize.height - ph * f) / 2
    }
    let k = f * pw / CGFloat(m.dispW)  // view points per server point
    let left = ox + (CGFloat(m.x) - s.hotX) * k, top = oy + (CGFloat(m.y) - s.hotY) * k  // top is measured down from the view's top edge
    layer.contents = s.image
    layer.bounds = CGRect(x: 0, y: 0, width: s.w * k, height: s.h * k)
    layer.position = CGPoint(x: left, y: viewSize.height - top)  // layer-hosting view: y grows upward
    layer.isHidden = false
  }
}

// The pixel-exact view: the decoded IOSurface is the layer's contents, never scaled.
final class StreamView: NSView, NSTextInputClient {
  var overlay: CursorOverlay? { didSet { if let l = overlay?.layer { layer?.addSublayer(l) }; refreshCursor() } }
  var input: InputCapture?
  var streamPx = (w: 0, h: 0)
  private var fit = false
  private var keyDownOpen = false
  private var passThrough = false
  private var produced: String?
  private var markedThisKey = false
  private var hasMark = false
  func refreshCursor() { overlay?.update(viewSize: bounds.size, streamPx: streamPx, fit: fit, scale: window?.backingScaleFactor ?? 2) }
  func streamPixel(at viewPoint: NSPoint) -> (x: UInt16, y: UInt16)? {
    picturePixel(viewPoint: viewPoint, viewSize: bounds.size, streamPx: streamPx, fit: fit, scale: window?.backingScaleFactor ?? 2)
  }
  override var acceptsFirstResponder: Bool { true }
  override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); refreshCursor(); input?.sync() }
  override func updateTrackingAreas() { super.updateTrackingAreas(); input?.installTracking(on: self) }
  override init(frame: NSRect) {
    super.init(frame: frame)
    layer = CALayer()  // layer-hosting: AppKit never redraws over our contents
    wantsLayer = true
    layer?.contentsGravity = .topLeft
    layer?.magnificationFilter = .nearest
    layer?.backgroundColor = NSColor.black.cgColor
    // A standalone layer runs Core Animation's implicit 0.25 s crossfade on every `contents` change (ghosting).
    layer?.actions = ["contents": NSNull(), "contentsScale": NSNull(), "bounds": NSNull(), "position": NSNull(),
                      "contentsGravity": NSNull(), "minificationFilter": NSNull(), "magnificationFilter": NSNull()]
  }
  // Fit: aspect-preserving downscale of the whole stream. Actual: 1:1 from the top-left corner. Every key set here is in `actions` above.
  func setFit(_ fit: Bool) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contentsGravity = fit ? .resizeAspect : .topLeft
    layer?.minificationFilter = fit ? .trilinear : .nearest
    CATransaction.commit()
    self.fit = fit
    refreshCursor()
    input?.sync()
  }
  required init?(coder: NSCoder) { fatalError() }
  private var displayed: CVPixelBuffer?  // keeps the IOSurface alive while it is on screen
  func show(_ pb: CVPixelBuffer) {
    guard let s = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contentsScale = window?.backingScaleFactor ?? 2
    layer?.contents = s
    CATransaction.commit()
    displayed = pb
  }
  override func mouseMoved(with e: NSEvent) { input?.pointerMoved(e, drag: false) }
  override func mouseDragged(with e: NSEvent) { input?.pointerMoved(e, drag: true) }
  override func rightMouseDragged(with e: NSEvent) { input?.pointerMoved(e, drag: true) }
  override func otherMouseDragged(with e: NSEvent) { input?.pointerMoved(e, drag: true) }
  override func mouseEntered(with e: NSEvent) { input?.pointerMoved(e, drag: false) }
  override func mouseExited(with e: NSEvent) { input?.pointerExited() }
  override func mouseDown(with e: NSEvent) { input?.button(e, button: 0, up: false) }
  override func mouseUp(with e: NSEvent) { input?.button(e, button: 0, up: true) }
  override func rightMouseDown(with e: NSEvent) { input?.button(e, button: 1, up: false) }
  override func rightMouseUp(with e: NSEvent) { input?.button(e, button: 1, up: true) }
  override func otherMouseDown(with e: NSEvent) { input?.button(e, button: 2, up: false) }
  override func otherMouseUp(with e: NSEvent) { input?.button(e, button: 2, up: true) }
  override func scrollWheel(with e: NSEvent) { input?.scroll(e) }
  // The MacBook's text system turns the key into characters (layout, dead key, IME, custom keyboard). Those
  // characters go on the key-down. A dead key that is only marked is not sent. fn and Caps Lock stay local.
  override func keyDown(with e: NSEvent) {
    input?.onReceived?()
    if input?.takePasteKey(code: e.keyCode, flags: e.modifierFlags, down: true, isRepeat: e.isARepeat, marked: InputCapture.isHexVoice(e), source: "appkit-window", characters: e.characters) == true { return }
    guard let input, input.forwardsKey(e) else {
      passThrough = true
      super.keyDown(with: e)
      passThrough = false
      return
    }
    keyDownOpen = true
    produced = nil
    markedThisKey = false
    interpretKeyEvents([e])
    keyDownOpen = false
    if let text = produced, !text.isEmpty {
      input.sendProduced(e, text)
      return
    }
    if markedThisKey { input.swallowUp(e); return }
    _ = input.key(e, phase: KeyEventMessage.down)
  }
  override func insertText(_ insertString: Any) { takeText(insertString) }
  func insertText(_ string: Any, replacementRange: NSRange) { takeText(string) }
  private func takeText(_ s: Any) {
    if passThrough { return }
    let t = Self.text(s)
    guard !t.isEmpty else { return }
    if keyDownOpen {
      if let p = produced, p != t { produced = p + t } else if produced == nil { produced = t }
      markedThisKey = false
      return
    }
    input?.insert(t)
  }
  private static func text(_ s: Any) -> String {
    if let t = s as? String { return t }
    if let a = s as? NSAttributedString { return a.string }
    return ""
  }
  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    markedThisKey = true
    hasMark = !Self.text(string).isEmpty
  }
  func unmarkText() { hasMark = false }
  func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
  func markedRange() -> NSRange { hasMark ? NSRange(location: 0, length: 1) : NSRange(location: NSNotFound, length: 0) }
  func hasMarkedText() -> Bool { hasMark }
  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    actualRange?.pointee = range
    let r = convert(bounds, to: nil)
    return window?.convertToScreen(r) ?? .zero
  }
  func characterIndex(for point: NSPoint) -> Int { 0 }
  override func doCommand(by selector: Selector) {}
  override func keyUp(with e: NSEvent) {
    input?.onReceived?()
    if input?.takePasteKey(code: e.keyCode, flags: e.modifierFlags, down: false, isRepeat: false) == true { return }
    if input?.takeSwallowedUp(e) == true { return }
    if input?.key(e, phase: KeyEventMessage.up) != true { super.keyUp(with: e) }
  }
  override func flagsChanged(with e: NSEvent) { input?.flags(e) }
  override func performKeyEquivalent(with e: NSEvent) -> Bool { input?.performKeyEquivalent(e) ?? false }
}

func pixelArea(_ s: NSScreen) -> CGFloat { s.frame.width * s.frame.height * s.backingScaleFactor * s.backingScaleFactor }
func displayID(_ s: NSScreen) -> CGDirectDisplayID { (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0 }
func targetScreen() -> NSScreen {
  let real = NSScreen.screens.filter { CGDisplayVendorNumber(displayID($0)) != 0x3456 }  // never our own virtual display
  let pool = real.isEmpty ? NSScreen.screens : real
  return pool.dropFirst().reduce(pool[0]) { pixelArea($1) > pixelArea($0) ? $1 : $0 }  // tie: first of the pool
}

func isAcuVirtualDisplay(_ s: NSScreen) -> Bool { CGDisplayVendorNumber(displayID(s)) == 0x3456 }

func logScreens() {
  let target = displayID(targetScreen())
  for s in NSScreen.screens {
    let id = displayID(s)
    let mode = CGDisplayCopyDisplayMode(id)
    acuLog("screen \"\(s.localizedName)\" id=\(id) vendor=0x\(String(CGDisplayVendorNumber(id), radix: 16)) model=0x\(String(CGDisplayModelNumber(id), radix: 16)) "
      + "frame=\(Int(s.frame.origin.x)),\(Int(s.frame.origin.y)) \(Int(s.frame.width))x\(Int(s.frame.height)) pt scale=\(s.backingScaleFactor) "
      + "mode=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) px @\(mode?.refreshRate ?? 0) Hz maxFPS=\(s.maximumFramesPerSecond) "
      + "edrMax=\(s.maximumPotentialExtendedDynamicRangeColorComponentValue) colorSpace=\(s.colorSpace?.localizedName ?? "nil")\(id == target ? " TARGET" : "")")
  }
}

final class App: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate {
  let stats = Stats()
  var decoder: Decoder!
  var link: Link!
  var window: NSWindow?
  var view: StreamView?
  var container: StreamContainer?
  var hudVis = HUDVisibility(pin: hudPinned ? true : UserDefaults.standard.bool(forKey: ClientSettings.statsKey))
  private var hudLines: [String] = [], hudConnected = false
  let cursor = CursorOverlay()
  let input = InputIndicator()
  let capture = InputCapture()
  private var dictation: DictationSocket?
  private var dictationState = DictationListening.notStarted
  // STALL markers. `noteReceived` (view events) and `noteCursor` (server cursor messages) run on main.
  lazy var stallWatch = InputStallWatch(counters: { [weak self] in self?.link?.inputCounters }, environment: { [weak self] in
    guard let self else { return InputStallWatch.Environment(windowVisibleOnActiveSpace: false, windowKey: false, appActive: false, pointerOverPicture: false, captureActive: false, ucOn: false, connected: false) }
    let w = self.window
    var over = false
    if let w, let v = self.view { over = v.streamPixel(at: v.convert(w.mouseLocationOutsideOfEventStream, from: nil)) != nil }
    let visible = w?.isVisible ?? false
    return InputStallWatch.Environment(
      windowVisibleOnActiveSpace: visible && (w?.isOnActiveSpace ?? false) && (w?.occlusionState.contains(.visible) ?? false),
      windowKey: w?.isKeyWindow ?? false, appActive: NSApp.isActive, pointerOverPicture: over,
      captureActive: self.capture.isActive, ucOn: self.capture.yieldsToUniversalControl,
      connected: (self.link?.hasStarted() ?? false) && (self.link?.status().connected ?? false),
      held: self.capture.heldSummary)
  })
  var firstFrame = true
  private var shownFrame = false  // a decoded frame has been on the stream view; the stale marker needs one
  private var screenLock = ScreenLockState()  // last screenLock byte of this connection. Not a UserPhase.
  private var platePhase: UserPhase?  // `userPhase()` as of the last 1 Hz `applyStale`; nil until the first tick of a connection. `present()` never asks the link.
  var streamPx = (w: 0, h: 0)
  var fitMode = false
  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var scheduled = false
  private var statusItem: ClientStatusItem?
  private var toolbar: ClientToolbar?
  private var statusWin: StatusWindow?
  private var authPhaseStatusShown = false  // one open per entry into pairing/rejected; closing that window quits, so a later tick must not open another
  private var settings: SettingsWindow?
  private var sessionLive = false  // Start until Stop; the settings Start button stays disabled while this is set
  private var menuBarOnly = false  // Windows are ordered out and the Dock icon is gone; the link is left as it is
  private var hideStreamAfterFullscreenExit = false
  private var menuBarItemMissing = false  // MacOS does not draw the status item, so the Dock icon stays for this run
  private var appliedMatch = true
  private var appliedCustomW = 2560
  private var appliedCustomH = 1440
  private var enterFullScreenOnFirstFrame = false
  private var fullScreenLaunch = false  // this no-argument launch skipped the form; Stop clears it so the next Start is a normal Start
  private var lastDisplaySize: DisplaySizeMessage?
  private var serverVersion: String?
  // Both version lines, one click: the client line, plus the server line once its serverInfo arrived.
  var versionsText: String { ClientStatusItem.buildText + (serverVersion.map { "\n\($0)" } ?? "") }
  @objc func copyVersions(_ s: Any?) {
    let text = versionsText
    // After the status-item menu closes. A write during menu tracking is discarded when the menu ends.
    DispatchQueue.main.async { [weak self] in
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      acuLog("ui: versions copied")
      self?.statusWin?.flashCopied()
    }
  }
  var showMiniBorder = UserDefaults.standard.bool(forKey: ClientToolbar.showMiniBorderKey)

  // Quit path: log the reason, forward it to the server as the last .log line, close the connection after the send (<= 300 ms), then `then`.
  private var quitting = false
  func beginQuit(_ reason: String, then: @escaping () -> Void) {
    guard !quitting else { return }
    quitting = true
    dictation?.stop()
    capture.stop()
    acuLog("client: quitting (\(reason))")
    if let link { link.closeGracefully(within: 0.3) { DispatchQueue.main.async(execute: then) } } else { then() }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if quitting || link == nil { return .terminateNow }
    beginQuit("Cmd-Q") { NSApp.reply(toApplicationShouldTerminate: true) }
    return .terminateLater
  }

  @objc func showAbout(_ s: Any?) {
    let b = acuBuildInfo(app: "AcuLux Client")
    NSApp.orderFrontStandardAboutPanel(options: [
      .applicationName: b.appName,
      .applicationVersion: b.marketingVersion,
      .version: acuAboutVersionLine(buildNumber: b.buildNumber, gitRevision: b.gitRevision),
    ])
  }

  func applicationDidFinishLaunching(_ n: Notification) {
    if let dir = env["ACU_UI_RENDER"] {  // offscreen PNGs, before Link.start and before any window is ordered front
      renderStatusStates(dir: dir)
      renderSettingsWindow(dir: dir)
      renderSetupSheet(dir: dir)
      renderStaleMarkers(dir: dir)
      exit(0)
    }
    // Not during render (already exited) or the UI self-test: those share `dev.acu-lux` with a real client.
    if env["ACU_UI_SELFTEST"] != "1" {
      ClientSettings.migratePairingV1()
      // `ACU_TEST=1` shares this domain with the installed client, so it does not write `clientId`.
      if !testMode, Pairing.ensureIdentity(defaults: .standard, key: Pairing.clientIdKey) == nil { acuLog("pairing: no clientId") }
    }
    acuLog(ClientStatusItem.buildText)
    let icon = Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String
    let iconPresent = icon.map { Bundle.main.url(forResource: $0, withExtension: $0.hasSuffix(".icns") ? nil : "icns") != nil } ?? false
    acuLog("app: bundle \(Bundle.main.bundlePath), icon file \(icon ?? "none"), \(iconPresent ? "present" : "missing") in Contents/Resources")
    statusItem = ClientStatusItem(hudAction: #selector(toggleHUD(_:)), copyAction: #selector(copyVersions(_:)), settingsAction: #selector(showSettings(_:)), startAction: #selector(startFromMenu(_:)), stopAction: #selector(stopStream(_:)), windowAction: #selector(toggleWindow(_:)), presenceAction: #selector(togglePresence(_:)), connectAction: #selector(connectStream(_:)), target: self)
    for (delay, when) in [(0.0, "launch"), (3, "3 s"), (10, "10 s")] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.statusItem?.logState(when) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.keepReachable() }
    capture.onReceived = { [stallWatch] in stallWatch.noteReceived() }
    stallWatch.start()
    decoder = Decoder(stats: stats)
    decoder.onFormat = { [self] w, h in DispatchQueue.main.async { self.noteFormat(w, h) } }
    decoder.onFrame = { [self] pb in
      lock.lock(); latest = pb
      let need = !scheduled; scheduled = true
      lock.unlock()
      if need { DispatchQueue.main.async { self.present() } }
    }
    let saved = ClientSettingsDraft.saved()
    takeSize(saved)
    hudCorner = HUDCorner(rawValue: saved.hudCorner) ?? .topRight
    // Flag and ACU_TEST keep the CLI transport. A no-argument Start passes the window's value.
    let initialUdp = immediateConnect ? transportArg == "udp" : saved.transportUdp
    link = Link(host: host, port: port, bonjourType: testMode ? (env["ACU_BONJOUR_TYPE"] ?? Acu.bonjourType) : Acu.bonjourType, stats: stats, decoder: decoder, transportUdp: initialUdp)
    statusItem?.servers = { [weak self] in self?.link.rememberedServers() ?? [] }
    statusItem?.forget = { [weak self] id, _ in
      guard let self, self.link.forgetServer(id) else { return }
      self.stopStream(nil)
    }
    link.onServerInfo = { [self] s in DispatchQueue.main.async { self.serverVersion = s; self.statusWin?.setVersions(server: s); acuLog("server: \(s)") } }
    link.onCursorShape = { [self] m in DispatchQueue.main.async { self.cursor.add(m); self.view?.refreshCursor() } }
    link.onCursor = { [self] m in DispatchQueue.main.async { self.stallWatch.noteCursor(); self.cursor.set(m); self.view?.refreshCursor() } }
    link.onInputState = { [self] m in DispatchQueue.main.async { self.input.receive(m) } }
    link.onConnected = { [self] in
      // A new connection starts unlocked; its own byte (sent at promote when locked) follows on the same queue. The cached phase is the old connection's.
      if screenLock.state != .unlocked { acuLog("view: screen \(screenLock.state.logName) cleared, new connection") }
      screenLock.connectionLive()
      DispatchQueue.main.async { self.stallWatch.connectionLive() }
      platePhase = nil
      sendDisplaySize(force: true)
    }
    link.onDisplaySizeResult = { [self] m in DispatchQueue.main.async { self.noteDisplaySizeResult(m) } }
    link.onScreenLock = { [self] state in DispatchQueue.main.async { self.noteScreenLock(state) } }
    let it = Timer(timeInterval: 0.1, repeats: true) { [self] _ in
      if let line = input.tick(connected: hudConnected, capturing: capture.isActive, overPicture: capture.pointerOverPicture, windowKey: capture.isWindowKey, useUniversalControl: capture.yieldsToUniversalControl) { acuLog(line) }
      applyInput()
      applySizeNotice()
    }
    RunLoop.main.add(it, forMode: .common)
    acuLog("cursor: overlay layer ready (drawn from the server's cursor messages; a server with --cursor video bakes it into the stream instead)")
    linkLogForward = { [link] line in link?.sendLog(line) }
    logScreens()
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [self] _ in
      lastDisplayEvent = (Date(), "screen parameters changed, \(NSScreen.screens.count) screen(s)")
      acuLog("view: screen parameters changed")
      logScreens()
      sendDisplaySize(force: false)
      recoverStreamWindow()
    }
    let swin = SettingsWindow(draft: saved)
    capture.remoteTextPaste = saved.remoteTextPaste
    swin.onRemoteTextPaste = { [weak self] on in self?.capture.remoteTextPaste = on }
    startDictation()
    swin.onCheckSetup = { [unowned self] in SetupCheck.evaluate(setupInputs()) }  // the delegate lives as long as the process
    swin.onSetupFix = { [weak self] fix in self?.applySetupFix(fix) }
    swin.window.delegate = self
    useHideForMiniaturize(swin.window)
    swin.onStart = { [weak self] in self?.startFromSettings() }
    swin.onStop = { [weak self] in self?.stopStream(nil) }
    swin.onRestart = { [weak self] in self?.stopStream(nil); self?.startFromSettings() }  // stopStream clears sessionLive at once; its halt completion then yields to this Start
    swin.onStats = { [weak self] on in self?.setStatsOverlay(on) }
    swin.onLogin = { [weak self] on in self?.applyLogin(on) }
    swin.onUseUniversalControl = { [weak self] on in self?.applyUseUniversalControl(on) }
    swin.onCorner = { [weak self] c in self?.setHUDCorner(c) }
    swin.onPresence = { [weak self] v in self?.applyPresence(v) }
    acuLog("ui: presence \(saved.presence)")
    swin.setStats(hudVis.pin == true)
    settings = swin
    if immediateConnect {
      // Full screen only for Match without --windowed. ACU_TEST forces windowed, so smoke stays windowed.
      // Flag launches and ACU_TEST ignore fullScreenOnLaunch.
      enterFullScreenOnFirstFrame = !windowed && appliedMatch
      sessionLive = true
      settings?.setSession(live: true, status: "Connecting…")
      link.start()
      showStatusWindow()
    } else if saved.fullScreenOnLaunch {
      if loginItemAllowed {
        LoginItem.sync(intentOn: saved.login, launch: true)
      }
      acuLog("ui: auto start on launch (full screen)")
      fullScreenLaunch = true
      startFromSettings()
    } else {
      acuLog("ui: settings window, waiting for Start")
      settings?.show(focus: true)
      if loginItemAllowed {
        LoginItem.sync(intentOn: saved.login, launch: true)
      }
    }
    acuLog("clock note: age = client wall clock minus the server's capture wall clock; across two machines it includes their clock skew")
    // Zero stats lines while unconnected buried the one-time browse/connect errors: a status line every 5 s instead.
    var idleTicks = 0
    var loggedRefreshHz = 0
    let t = Timer(timeInterval: 1, repeats: true) { [self] _ in
      settings?.refreshCheckSetup()  // Nothing unless the sheet is up
      let hz = window?.screen?.maximumFramesPerSecond ?? 0  // The period late/doubled are judged against
      if hz > 0, hz != loggedRefreshHz { loggedRefreshHz = hz; stats.setRefresh(hz: hz); acuLog("present: screen refresh \(hz) Hz") }
      let snap = stats.snapshot()
      let st = link.status()
      guard link.hasStarted() else {
        refreshHUD(snap, (false, "Not connected", "none", "?", "", "-"))
        return
      }
      refreshHUD(snap, st)
      let phase = link.userPhase()
      switch phase {
      case .pairing, .rejected, .waitingToPair:
        if !authPhaseStatusShown {
          authPhaseStatusShown = true
          if statusWin == nil { showStatusWindow() }
        }
      default:
        authPhaseStatusShown = false
      }
      statusWin?.update(phase)
      applyStale(phase)
      if st.connected { idleTicks = 0; acuLog(snap.line); if let p = snap.presentLine { acuLog(p) }; return }
      if idleTicks % 5 == 0 { acuLog("not connected: \(st.text)") }
      idleTicks += 1
    }
    RunLoop.main.add(t, forMode: .common)
    if testMode {  // End to end: order the stream window out and back, occlusionState follows
      if let s = env["ACU_HIDE_AT"], let secs = Double(s) {
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { acuLog("test: ordering the window out"); self.window?.orderOut(nil) }
      }
      if let s = env["ACU_SHOW_AT"], let secs = Double(s) {
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { acuLog("test: ordering the window front"); self.window?.orderFrontRegardless() }
      }
      if let s = env["ACU_CLOSE_AT"], let secs = Double(s) {  // The red button's path
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { acuLog("test: performClose on the window"); self.window?.performClose(nil) }
      }
    }
    if let s = env["ACU_EXIT_AFTER"], let secs = Double(s) {
      DispatchQueue.main.asyncAfter(deadline: .now() + secs) { self.beginQuit("test exit after \(secs) s") { exit(0) } }
    }
  }

  // First format creates the window. A later format (the server resized) keeps it and resizes when not full screen.
  func noteFormat(_ pxW: Int, _ pxH: Int) {
    guard window != nil else { makeWindow(pxW, pxH); return }
    streamPx = (pxW, pxH)
    view?.streamPx = streamPx
    capture.sync()
    guard let w = window else { return }
    w.contentAspectRatio = NSSize(width: pxW, height: pxH)
    if !appliedMatch, !w.styleMask.contains(.fullScreen), !inFullScreen {
      fitMode = false
      view?.setFit(false)
      let s = w.backingScaleFactor
      w.setContentSize(NSSize(width: CGFloat(pxW) / s, height: CGFloat(pxH) / s))
    } else if w.styleMask.contains(.fullScreen) || inFullScreen {
      let screen = w.screen ?? targetScreen(), s = screen.backingScaleFactor
      fitMode = CGFloat(pxW) / s > screen.frame.width || CGFloat(pxH) / s > screen.frame.height
      view?.setFit(fitMode)
    }
    dismissStatusWindow(reason: "format")
    if !w.isVisible, !menuBarOnly { revealStream(w) }
    acuLog("view: format \(pxW)x\(pxH) px")
  }

  // The screen the user is on: the stream window, else the settings window. A 0x3456 screen is skipped for the next real one. `targetScreen()` only when none of that exists.
  func screenForStream() -> NSScreen {
    guard let preferred = window?.screen ?? settings?.window.screen else { return targetScreen() }
    let screens = NSScreen.screens
    let start = screens.firstIndex(where: { $0 === preferred }) ?? screens.startIndex
    if !screens.isEmpty {
      for offset in 0..<screens.count {
        let s = screens[(start + offset) % screens.count]
        if !isAcuVirtualDisplay(s) { return s }
      }
    }
    if !isAcuVirtualDisplay(preferred) { return preferred }
    return targetScreen()
  }

  // A launch that skipped the form has no stream window yet, so Match must not use the hidden settings window. `targetScreen()` is the largest non-0x3456 screen.
  func screenForMatch() -> NSScreen {
    if fullScreenLaunch, window == nil { return targetScreen() }
    return screenForStream()
  }

  func makeWindow(_ pxW: Int, _ pxH: Int) {
    let screen = screenForMatch()
    let scale = screen.backingScaleFactor
    streamPx = (pxW, pxH)
    let actual = NSSize(width: CGFloat(pxW) / scale, height: CGFloat(pxH) / scale)
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: actual), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                     backing: .buffered, defer: false, screen: screen)
    w.title = ClientStatusItem.buildText
    w.isReleasedWhenClosed = false  // App.window holds it strong; the default release-on-close freed it under the 1 s HUD tick
    w.collectionBehavior = [.fullScreenPrimary]
    // The toolbar is part of the frame, not the content: contentAspectRatio and the standard frame are computed on the content rect only.
    let tb = ClientToolbar(transportEnabled: true, statsOn: hudVis.pin == true)
    tb.onTransport = { [weak self] udp in self?.requestTransport(udp: udp) }
    tb.onStats = { [weak self] on in self?.setStatsOverlay(on) }
    tb.onStop = { [weak self] in self?.stopStream(nil) }
    tb.onBorder = { [weak self] on in
      UserDefaults.standard.set(on, forKey: ClientToolbar.showMiniBorderKey)
      self?.showMiniBorder = on
      acuLog("view: green border \(on ? "on" : "off")")
      self?.applyInput()
    }
    toolbar = tb
    w.toolbarStyle = .unified
    w.toolbar = tb.toolbar  // attached always; in full screen it auto-hides and overlays on a top-edge hover (willUseFullScreenPresentationOptions)
    acuLog("view: toolbar attached (auto-hides in full screen)")
    w.delegate = self
    w.acceptsMouseMovedEvents = true
    useHideForMiniaturize(w)  // Yellow button. macOS 27 has no windowShouldMiniaturize.
    w.contentAspectRatio = NSSize(width: pxW, height: pxH)
    // Match: Fit when the stream at this screen's scale (plus the toolbar) is larger than the screen. Custom: actual size, never Fit.
    fitMode = appliedMatch && (actual.width > screen.frame.width || w.frame.height > screen.frame.height)
    let v = StreamView(frame: NSRect(origin: .zero, size: actual))
    v.input = capture
    capture.attach(view: v, link: link)
    w.initialFirstResponder = v
    let c = StreamContainer(frame: NSRect(origin: .zero, size: actual), stream: v)
    v.streamPx = streamPx
    v.setFit(fitMode)
    v.overlay = cursor
    w.contentView = c
    if fitMode { w.setFrame(standardFrame(w, screen), display: false) }
    w.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.maxY))
    let size = w.contentRect(forFrameRect: w.frame).size
    // A format that arrives while collapsed must not put the window back on screen.
    if !menuBarOnly {
      if testMode { w.orderFrontRegardless() } else { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }
    window = w; view = v; container = c
    if w.isKeyWindow { w.makeFirstResponder(v) }
    capture.sync()
    c.hudCorner = hudCorner
    applySizeNotice()
    dismissStatusWindow(reason: "first format")
    // Hidden is reported only after 0.5 s of continuous non-visibility (measured 2026-11-05: 3 hidden/visible flaps within 700 ms right after
    // the window was created); visible at once.
    var lastVisible = true
    var hideWork: DispatchWorkItem?
    let reportVisibility = { [weak w, weak self] in
      guard let w, let self else { return }
      let vis = w.occlusionState.contains(.visible)
      if vis { hideWork?.cancel(); hideWork = nil }
      guard vis != lastVisible else { return }
      let apply = {
        lastVisible = vis
        acuLog((vis ? "view: visible, video resumed" : "view: hidden, video paused") + " " + self.winDesc(w))
        self.link.setViewVisible(vis)
      }
      if vis { apply(); return }
      guard hideWork == nil else { return }
      let item = DispatchWorkItem { [weak w] in
        hideWork = nil
        guard let w, !w.occlusionState.contains(.visible), lastVisible else { return }
        apply()
      }
      hideWork = item
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }
    NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { _ in reportVisibility() }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak w, weak self] _ in
      guard let w, let self else { return }
      acuLog("view: space changed, \(self.winDesc(w)) onActiveSpace=\(w.isOnActiveSpace) visible=\(w.occlusionState.contains(.visible))")
      reportVisibility()
    }
    DispatchQueue.main.async { reportVisibility() }
    applyHUD()
    acuLog("window id=\(w.windowNumber) \(Int(size.width))x\(Int(size.height)) pt on screen \(displayID(screen)) scale \(scale)")
    logView(screen)
  }

  // Largest frame inside the screen's visible frame whose content rect (title bar and toolbar excluded) has the stream's aspect; anchored top-left.
  func standardFrame(_ w: NSWindow, _ screen: NSScreen) -> NSRect {
    let vis = screen.visibleFrame
    let avail = w.contentRect(forFrameRect: vis).size
    let ar = CGFloat(streamPx.w) / CGFloat(max(streamPx.h, 1))
    var cw = avail.width, ch = cw / ar
    if ch > avail.height { ch = avail.height; cw = ch * ar }
    var f = w.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: floor(cw), height: floor(ch))))
    f.origin = NSPoint(x: vis.minX, y: vis.maxY - f.height)
    return f
  }

  // Windowed: 1:1 content size keeps the crisp pixel path, any other size scales the whole stream (aspect is locked, so no crop and no band).
  func syncFitToSize(_ w: NSWindow) {
    guard !inFullScreen, !w.styleMask.contains(.fullScreen), streamPx.w > 0 else { return }
    let s = w.backingScaleFactor, c = w.contentRect(forFrameRect: w.frame).size
    let isActual = abs(c.width - CGFloat(streamPx.w) / s) < 0.5 && abs(c.height - CGFloat(streamPx.h) / s) < 0.5
    if isActual == fitMode { fitMode = !isActual; view?.setFit(fitMode) }
  }
  func logZoom(_ w: NSWindow) {
    let c = w.contentRect(forFrameRect: w.frame).size
    acuLog("view: zoom \(Int(c.width))x\(Int(c.height)) pt (\(fitMode ? "fit" : "actual"))")
  }
  private var zoomPending = false  // set by the zoom button / title double-click; consumed by the resize it causes
  func windowWillUseStandardFrame(_ w: NSWindow, defaultFrame: NSRect) -> NSRect { zoomPending = true; return standardFrame(w, w.screen ?? targetScreen()) }
  func windowShouldClose(_ w: NSWindow) -> Bool {
    // Settings stays available while a stream is up. Stop never comes through here.
    if w === settings?.window, sessionLive {
      acuLog("view: settings window closed")
      w.orderOut(nil)
      return false
    }
    return true
  }
  func windowWillClose(_ n: Notification) {
    let w = n.object as? NSWindow
    if w === settings?.window {
      acuLog("view: settings window closed")
      beginQuit("settings window closed") { NSApp.terminate(nil) }
      return
    }
    let isStatus = w === statusWin?.window
    acuLog(isStatus ? "view: status window closed" : "view: window closed")
    beginQuit(isStatus ? "status window closed" : "window closed") { NSApp.terminate(nil) }  // quitting is set, so applicationShouldTerminate does not log Cmd-Q
  }
  func winDesc(_ w: NSWindow) -> String {
    let f = w.frame
    return "screen \"\(w.screen?.localizedName ?? "nil")\" id=\(w.screen.map(displayID) ?? 0) frame=\(Int(f.origin.x)),\(Int(f.origin.y)) \(Int(f.width))x\(Int(f.height)) pt fullScreen=\(w.styleMask.contains(.fullScreen))"
  }
  // A display drop miniaturized the stream window into the Dock (screen nil, 97x53). Our own hide never miniaturizes (it orders out), and the yellow
  // button and Cmd-M are rerouted to it, so any miniaturize arriving here is either the titlebar double-click (user) or the system (display loss).
  // System-caused: put the window back. User-caused: put it back, then take the menu-bar path the yellow button takes.
  private var lastDisplayEvent: (at: Date, what: String)?
  private func windowName(_ w: NSWindow) -> String {
    w === window ? "stream" : w === statusWin?.window ? "status" : w === settings?.window ? "settings" : "other"
  }
  private func displayEventText() -> String {
    guard let e = lastDisplayEvent else { return "none" }
    return "\(e.what) \(String(format: "%.1f", -e.at.timeIntervalSinceNow)) s ago"
  }
  private func logMiniaturize(_ what: String, _ w: NSWindow) {
    acuLog("ui: \(what) \(windowName(w)), \(winDesc(w)) inFullScreenTransition=\(inFullScreen) hideToMenuBarInProgress=\(menuBarOnly) presence=\(ClientSettings.menuBarPresence() ? "menubar" : "dock") sessionLive=\(sessionLive) lastDisplayEvent=\(displayEventText())")
  }
  func windowDidMiniaturize(_ n: Notification) {
    guard let w = n.object as? NSWindow else { return }
    logMiniaturize("miniaturized", w)
    let recent = lastDisplayEvent.map { -$0.at.timeIntervalSinceNow < 15 } ?? false
    let t = NSApp.currentEvent?.type
    let user = !recent && w.screen != nil && (t == .leftMouseDown || t == .leftMouseUp || t == .keyDown)
    DispatchQueue.main.async { [self] in
      guard w.isMiniaturized else { return }
      w.deminiaturize(nil)
      acuLog("ui: miniaturize undone, \(windowName(w)), cause \(user ? "user" : "system")")
      if user { hideToMenuBar(nil) }
      else { recoverStreamWindow() }
    }
  }
  func windowDidDeminiaturize(_ n: Notification) {
    if let w = n.object as? NSWindow { logMiniaturize("deminiaturized", w) }
  }
  // After a screen change: the stream window comes out of the Dock and, when it lost its screen, goes to the target screen through setMode (same placement as Fit/Actual).
  func recoverStreamWindow() {
    guard let w = window else { return }
    if w.isMiniaturized { w.deminiaturize(nil); acuLog("ui: stream window deminiaturized after screen change") }
    guard !menuBarOnly, w.isVisible || w.isMiniaturized, !w.styleMask.contains(.fullScreen), w.screen == nil else { return }
    setMode(fit: fitMode)
    acuLog("ui: stream window re-placed after screen change, \(winDesc(w))")
  }
  func windowDidChangeScreen(_ n: Notification) {
    guard let w = n.object as? NSWindow, w === window else { return }
    acuLog("view: window moved, \(winDesc(w))")
    sendDisplaySize(force: false)
    capture.sync()
  }
  func windowDidBecomeKey(_ n: Notification) {
    guard let w = n.object as? NSWindow, w === window else { return }
    if let v = view { w.makeFirstResponder(v) }
    capture.refreshUniversalControl()  // a change in System Settings is picked up here
    capture.sync()
  }
  func windowDidResignKey(_ n: Notification) {
    guard (n.object as? NSWindow) === window else { return }
    capture.sync()
  }
  func windowDidFailToEnterFullScreen(_ w: NSWindow) { acuLog("view: full screen enter failed, \(winDesc(w))") }
  func windowDidFailToExitFullScreen(_ w: NSWindow) {
    acuLog("view: full screen exit failed, \(winDesc(w))")
    if hideStreamAfterFullscreenExit { hideStreamAfterFullscreenExit = false; w.orderOut(nil) }
  }
  func windowWillExitFullScreen(_ n: Notification) {
    if let w = n.object as? NSWindow { acuLog("view: full screen will exit, \(winDesc(w))") }
  }
  func windowDidResize(_ n: Notification) {
    guard let w = n.object as? NSWindow else { return }
    syncFitToSize(w)
    if zoomPending { zoomPending = false; logZoom(w) }
  }
  func windowDidEndLiveResize(_ n: Notification) { if let w = n.object as? NSWindow { syncFitToSize(w); logZoom(w) } }

  // Full screen: .autoHideToolbar detaches the toolbar and shows it over the picture on a top-edge hover, content = screen,
  // so fit/actual is decided from stream vs screen in points (no toolbar height, no aspect lock). Windowed fit state is recomputed from the frame on exit. inFullScreen covers the transition, where
  // styleMask and resize events arrive out of order.
  private var inFullScreen = false
  func windowWillEnterFullScreen(_ n: Notification) {
    guard let w = n.object as? NSWindow else { return }
    inFullScreen = true
    acuLog("view: full screen will enter, \(winDesc(w))")
    let screen = w.screen ?? targetScreen(), s = screen.backingScaleFactor
    fitMode = CGFloat(streamPx.w) / s > screen.frame.width || CGFloat(streamPx.h) / s > screen.frame.height
    view?.setFit(fitMode)
  }
  // The toolbar hides until the pointer reaches the top edge, with the menu bar. No .fullSizeContentView: it would put the windowed stream under the toolbar.
  func window(_ w: NSWindow, willUseFullScreenPresentationOptions proposed: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
    [.fullScreen, .autoHideToolbar, .autoHideMenuBar]
  }
  func windowDidEnterFullScreen(_ n: Notification) {
    guard let w = n.object as? NSWindow else { return }
    acuLog("view: full screen did enter, \(winDesc(w))")
    let c = w.contentView?.frame.size ?? .zero, sv = view?.frame.size ?? .zero, sf = (w.screen ?? targetScreen()).frame.size
    acuLog("view: full screen content \(Int(c.width))x\(Int(c.height)) pt, stream view \(Int(sv.width))x\(Int(sv.height)) pt, screen \(Int(sf.width))x\(Int(sf.height)) pt, toolbar \(w.toolbar != nil ? "auto-hiding" : "none")")
    logView(w.screen ?? targetScreen())
  }
  func windowDidExitFullScreen(_ n: Notification) {
    guard let w = n.object as? NSWindow else { return }
    inFullScreen = false
    acuLog("view: full screen did exit, \(winDesc(w))")
    syncFitToSize(w)
    logZoom(w)
    if hideStreamAfterFullscreenExit {
      hideStreamAfterFullscreenExit = false
      w.orderOut(nil)
    }
  }

  // Toolbar TCP/UDP switch.
  func requestTransport(udp: Bool) {
    acuLog("view: transport \(udp ? "udp" : "tcp") requested")
    link.requestTransport(udp: udp)
  }

  func logView(_ screen: NSScreen) {
    acuLog("view: \(fitMode ? "fit" : "actual"), stream \(streamPx.w)x\(streamPx.h) px, screen \(screen.localizedName) "
      + "\(Int(screen.frame.width))x\(Int(screen.frame.height)) pt scale \(screen.backingScaleFactor)")
  }

  func setMode(fit: Bool) {
    guard let w = window, let v = view else { return }
    fitMode = fit
    v.setFit(fit)
    let screen = w.screen ?? targetScreen()
    if !w.styleMask.contains(.fullScreen) {
      if fit {
        w.setFrame(standardFrame(w, screen), display: true)
      } else {
        let s = screen.backingScaleFactor
        w.setContentSize(NSSize(width: CGFloat(streamPx.w) / s, height: CGFloat(streamPx.h) / s))
        w.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.maxY))
      }
    }
    logView(screen)
  }
  func refreshHUD(_ s: Stats.Snapshot, _ st: (connected: Bool, text: String, label: String, interface: String, server: String, transport: String)) {
    let phaseShort = link.hasStarted() ? link.userPhase().short : "Not connected"
    if let si = statusItem {
      si.update(.init(connected: st.connected, text: phaseShort, label: st.label, interface: st.interface, server: st.server,
                      codec: decoder.codecText, fps: s.shown, mbit: s.mbit, ageMs: s.ageAvg))
      if let w = window, w.title != si.windowTitle { w.title = si.windowTitle }
    }
    settings?.setSession(live: sessionLive, status: !sessionLive ? "Stopped" : st.connected ? "Connected to \(st.server)" : link.hasStarted() ? phaseShort : "Connecting…")
    toolbar?.update(connected: st.connected, label: st.label, codec: decoder.codecText, transport: st.transport)
    let show = hudVis.tick(connected: st.connected, key: "\(st.label)/\(st.interface)/\(decoder.codecText)")
    hudConnected = st.connected
    func row(_ k: String, _ v: String) -> String { k.padding(toLength: 7, withPad: " ", startingAt: 0) + v }
    if st.connected {
      let mode = (fitMode ? "Fit" : "Actual") + (window?.styleMask.contains(.fullScreen) == true ? ", Full Screen" : "")
      hudLines = [row("client", ClientStatusItem.buildText), row("server", serverVersion ?? "-"), row("host", st.server), row("link", linkDisplay(label: st.label, interface: st.interface)), row("codec", decoder.codecText),
                  row("size", sizeText()), row("fps", "\(s.shown)"), row("rate", String(format: "%.1f Mbit/s", s.mbit)), row("age", String(format: "%.0f ms", s.ageAvg)),
                  row("decode", String(format: "%.1f ms", s.decAvg)), row("view", mode), row("input", input.hudRow), row("uc", UniversalControl.statusText())]
    } else {
      hudLines = [phaseShort, row("client", ClientStatusItem.buildText)]
    }
    applyHUD(show)
  }
  // Last frame stays. The marker covers it while unreachable, stopped, pairing or rejected.
  // `.connected` hides it on this 1 Hz tick, without a decoded frame, unless the login session is locked.
  // The words come from `UserPhase.staleLabel`, the same function `renderStaleMarkers` uses.
  // The decision is `StalePlate.label`; this applies it. The 1 Hz tick is the only caller that reads the link.
  func applyStale(_ phase: UserPhase) {
    platePhase = phase
    applyPlate(phase)
  }
  private func applyPlate(_ phase: UserPhase) {
    guard let marker = container?.stale else { return }
    if let label = StalePlate.label(phase: phase, shownFrame: shownFrame, screen: screenLock.state) {
      marker.label = label
      marker.isHidden = false
    } else {
      marker.isHidden = true
    }
  }
  func noteScreenLock(_ state: ScreenState) {
    guard state != screenLock.state else { return }
    screenLock.received(state)
    acuLog("view: screen \(state.logName)")
    if state != .unlocked, let phase = platePhase { applyPlate(phase) }
  }
  func applyHUD(_ show: Bool? = nil) {
    guard let hud = container?.hud else { return }
    let on = show ?? hudVis.visible(connected: hudConnected)
    if on && !hudLines.isEmpty { hud.set(hudLines) }
    hud.isHidden = !on || hudLines.isEmpty
  }
  func applyInput() {
    guard let c = container else { return }
    c.border.color = input.borderColor(showMini: showMiniBorder)
    let mac = input.state == .macbook
    if mac { c.badge.set([HUDStyle.macHint]) }
    c.badge.isHidden = !mac
  }
  // The 5 s clock starts when the stream window exists. A result that arrives first waits for makeWindow.
  private var sizeNoticeText: String?
  private var sizeNoticeUntil: Date?
  func noteDisplaySizeResult(_ m: DisplaySizeResultMessage) {
    if m.reason.isEmpty {
      acuLog("display size: result applied \(m.appliedPixelWidth)x\(m.appliedPixelHeight) px, \(m.appliedPointWidth)x\(m.appliedPointHeight) pt")
      sizeNoticeText = nil
      sizeNoticeUntil = nil
      applySizeNotice()
      return
    }
    acuLog("display size: result kept \(m.appliedPixelWidth)x\(m.appliedPixelHeight) px, \(m.appliedPointWidth)x\(m.appliedPointHeight) pt (\(m.reason))")
    sizeNoticeText = "Mac mini kept \(m.appliedPixelWidth)×\(m.appliedPixelHeight): \(m.reason)"
    sizeNoticeUntil = nil
    applySizeNotice()
  }
  func applySizeNotice() {
    guard let n = container?.sizeNotice else { return }
    if sizeNoticeText != nil, sizeNoticeUntil == nil { sizeNoticeUntil = Date().addingTimeInterval(5) }
    let on = sizeNoticeText != nil && (sizeNoticeUntil ?? .distantPast) > Date()
    if on, let text = sizeNoticeText, n.isHidden || n.lines != [text] {
      n.set([text])
      container?.needsLayout = true
    }
    n.isHidden = !on
    if !on { sizeNoticeText = nil; sizeNoticeUntil = nil }
  }
  @objc func toggleHUD(_ s: Any?) { setStatsOverlay(!hudVis.visible(connected: hudConnected)) }
  func setStatsOverlay(_ on: Bool) {
    hudVis.pin = on
    UserDefaults.standard.set(on, forKey: ClientSettings.statsKey)
    toolbar?.setStats(on)
    settings?.setStats(on)
    applyHUD()
    acuLog("view: stats overlay \(on ? "on" : "off")")
  }
  private var hudCorner: HUDCorner = .topRight
  func setHUDCorner(_ raw: String) {
    let c = HUDCorner(rawValue: raw) ?? .topRight
    hudCorner = c
    container?.hudCorner = c
    container?.needsLayout = true
    acuLog("view: stats overlay \(c.rawValue)")
  }
  func sizeText() -> String {
    let w = streamPx.w, h = streamPx.h
    guard w > 0, h > 0 else { return "-" }
    if w % 2 == 0, h % 2 == 0 { return "\(w)×\(h) px · \(w / 2)×\(h / 2) pt" }
    return "\(w)×\(h) px"
  }
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(toggleHUD(_:)) { item.title = hudVis.visible(connected: hudConnected) ? "Hide Connection Info" : "Show Connection Info" }
    if item.action == #selector(stopStream(_:)) { return sessionLive }
    if item.action == #selector(startFromMenu(_:)) { return !sessionLive }
    if item.action == #selector(connectStream(_:)) {
      switch link.userPhase() {
      case .unreachable(_, _, _, let stalled): return stalled
      case .stopped(let reason): return reason == byeReplacedBySameClient
      default: return false
      }
    }
    if item.action == #selector(togglePresence(_:)) { item.state = ClientSettings.menuBarPresence() ? .on : .off }
    if item.action == #selector(toggleWindow(_:)) { item.title = windowHideable ? "Hide Window" : "Show Window" }
    return true
  }
  @objc func actualSize(_ s: Any?) { setMode(fit: false) }
  @objc func fitToScreen(_ s: Any?) { setMode(fit: true) }

  func present() {
    lock.lock(); let pb = latest; latest = nil; scheduled = false; lock.unlock()
    guard let pb, let view else { return }
    stats.presented()
    view.show(pb)
    stats.shownOne()
    shownFrame = true
    // Keep-warm duplicates are decoded frames, ~60/s: no link call here. The cached phase is at most 1 s old, and nil right after a connection
    // goes live (the next tick fills it). A lock byte of 1 stays up; a byte of 0 clears on this frame unless a phase label owns it.
    if let phase = platePhase, screenLock.state != .unlocked || container?.stale.isHidden == false { applyPlate(phase) }
    if let w = window, StreamReveal.onFrame(sessionLive: sessionLive, firstFrame: firstFrame, menuBarOnly: menuBarOnly, windowVisible: w.isVisible) { revealStream(w) }
    // Decoder skips onFormat when the format equals the previous session's; dismiss here once frames show on an existing window.
    if StatusDismiss.onFrame(statusOpen: statusWin != nil, sessionLive: sessionLive, hasStreamWindow: window != nil, phase: statusWin?.phase) {
      dismissStatusWindow(reason: "connected with existing window")
    }
    if sessionLive, firstFrame, !menuBarOnly {
      firstFrame = false
      if enterFullScreenOnFirstFrame { window?.toggleFullScreen(nil) }
    }
  }

  // One line per dismiss. Callers pass why (first format / format / connected with existing window / stop).
  func dismissStatusWindow(reason: String) {
    guard statusWin != nil else { return }
    acuLog("ui: status dismissed (\(reason))")
    statusWin?.dismiss()
    statusWin = nil
  }

  func showStatusWindow() {
    if statusWin == nil {
      let sw = StatusWindow(screen: targetScreen())  // Open until the first frame, never a silent client
      sw.onConnect = { [weak self] in self?.link.retry() }
      sw.onPair = { [weak self] code in self?.link.submitCode(code) }
      sw.onQuit = { [weak self] in self?.beginQuit("status window quit button") { NSApp.terminate(nil) } }
      sw.onCancel = { [weak self] in self?.cancelAttempt() }
      sw.onCopyVersions = { [weak self] in self?.copyVersions(nil) }
      sw.window.delegate = self
      useHideForMiniaturize(sw.window)
      statusWin = sw
    }
    statusWin?.setVersions(server: serverVersion)
    if link.hasStarted() { statusWin?.update(link.userPhase()) }
    statusWin?.show(focus: !testMode)
    settings?.closeCheckSetup()
    settings?.window.orderOut(nil)
  }

  func revealStream(_ w: NSWindow) {
    if testMode { w.orderFrontRegardless() } else { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
  }

  // Test and self-test runs share `dev.acu-lux` with a real client and do not listen; a render run exits before this.
  private func startDictation() {
    guard dictation == nil, !quitting, !testMode, env["ACU_UI_SELFTEST"] != "1" else { return }
    var state = DictationListening.listening
    dictation = DictationSocket.client(handle: { [capture] message, gate in DispatchQueue.main.async { capture.dictate(message, gate: gate) } },
                                       failed: { state = $0 })
    dictationState = state
  }

  // The live states behind the "Check Setup" sheet. Reads only: no prompt, no write.
  private func setupInputs() -> SetupInputs {
    // After Cancel the link is halted and only the status window holds the phase.
    SetupInputs(session: sessionLive, phase: link.hasStarted() ? link.userPhase() : statusWin?.phase, pasteOn: capture.remoteTextPaste,
                pasteAccepted: link.textPasteSupported, universalControl: UniversalControl.liveEnabled(), dictation: dictationState,
                accessibility: AXIsProcessTrusted())
  }

  private func applySetupFix(_ fix: SetupFix) {
    acuLog("ui: check setup fix \(fix)")
    switch fix {
    case .openLocalNetwork:
      if let u = URL(string: StatusWindow.localNetworkSettings) { NSWorkspace.shared.open(u) }
    case .connect, .reconnect: link.retry()
    case .enterCode: showStatusWindow()  // the code field is there; this also closes the sheet
    case .turnOnPaste: settings?.turnOnRemoteTextPaste()
    case .retryDictation: startDictation()
    case .allowAccessibility:
      // The prompt puts AcuLux Client into the list; the pane is opened too, because macOS may not show the prompt again.
      let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      _ = AXIsProcessTrustedWithOptions(opts)
      if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) }
    }
    settings?.refreshCheckSetup()
  }

  func applicationDidBecomeActive(_ n: Notification) { settings?.refreshCheckSetup() }  // A grant made in System Settings shows at once

  @objc func showSettings(_ s: Any?) { settings?.show(focus: !testMode) }  // stays menuBarOnly: Show is still the way back to the stream

  // Menu Start: the saved settings through the Settings window's Start path. That window is built at launch, so it need not be shown.
  @objc func startFromMenu(_ s: Any?) {
    guard !sessionLive else { return }
    acuLog("ui: start from menu")
    startFromSettings()
  }

  @objc func startFromSettings() {
    guard !sessionLive, let d = settings?.draft() else { return }
    leaveMenuBarOnly()
    sessionLive = true
    takeSize(d)
    lastDisplaySize = nil
    // Match enters full screen on the first frame. A preset or custom stays windowed at actual size, unless this launch asked to go full screen.
    enterFullScreenOnFirstFrame = fullScreenLaunch || appliedMatch
    settings?.setRunning(d)
    settings?.setSession(live: true, status: "Connecting…")
    let ep = ClientSettingsDraft.endpoint(d.host)
    acuLog("ui: start, server \(ep.host ?? "bonjour") port \(ep.port), codec \(d.codec), transport \(d.transportUdp ? "udp" : "tcp"), \(sizeLog(d))")
    link.setEndpoint(host: ep.host, port: ep.port)
    link.start(transportUdp: d.transportUdp)
    showStatusWindow()
  }

  // Cancel on the code step, the not-open wait, or a generic refusal. Not Stop: the session stays live and settings stay hidden.
  // After halt, `hasStarted()` is false, so the 1 s timer no longer updates this window; the completion sets `.cancelled` itself.
  func cancelAttempt() {
    acuLog("ui: cancel pressed")
    let server: String
    switch statusWin?.phase ?? link.userPhase() {
    case .pairing(let s, _, _, _, _), .waitingToPair(let s), .rejected(let s, _): server = s
    default: server = ""
    }
    firstFrame = true
    shownFrame = false
    container?.stale.isHidden = true
    hideStreamWindow()
    link.halt { [self] in
      guard sessionLive else { return }  // Stop during the close already returned to settings
      if statusWin == nil { showStatusWindow() }
      statusWin?.update(.cancelled(server: server))
      statusWin?.show(focus: !testMode)
    }
  }

  // Stalled `.unreachable`, or this Mac's socket was replaced. Not `NSApp.activate`. Closing the status window quits, so this does not open it.
  @objc func connectStream(_ s: Any?) { link.retry() }

  // Stop is not quit: no performClose, `quitting` stays false, the process stays up.
  @objc func stopStream(_ s: Any?) {
    guard sessionLive else { return }
    sessionLive = false
    fullScreenLaunch = false
    firstFrame = true
    shownFrame = false
    container?.stale.isHidden = true
    settings?.setRunning(nil)
    settings?.setSession(live: false, status: "Stopped")
    acuLog("client: quitting (stop)")
    hideStreamWindow()
    dismissStatusWindow(reason: "stop")
    link.halt { [self] in
      guard !sessionLive else { return }  // Start during the close already opened the next session
      leaveMenuBarOnly()
      settings?.show(focus: !testMode)
    }
  }

  // MacOS 27 SDK has no windowShouldMiniaturize, so the yellow button's action is this hide. Not performClose.
  func useHideForMiniaturize(_ w: NSWindow) {
    guard let b = w.standardWindowButton(.miniaturizeButton) else { return }
    b.target = self
    b.action = #selector(hideToMenuBar(_:))
  }

  // Not close and not Stop: order the windows out, drop the Dock icon, leave the link up.
  // ACU_TEST stays .accessory for the process; Hide and Show do not touch the policy there.
  @objc func hideToMenuBar(_ s: Any?) {
    guard !menuBarOnly else { return }
    menuBarOnly = true
    acuLog("ui: hide to menu bar, stream \(sessionLive ? "kept" : "not up")")
    hideStreamWindow()
    settings?.closeCheckSetup()
    settings?.window.orderOut(nil)
    statusWin?.window.orderOut(nil)
    applyActivationPolicy()
  }

  func leaveMenuBarOnly() {
    guard menuBarOnly else { return }
    menuBarOnly = false
    applyActivationPolicy()
  }

  // The Dock icon exists only with presence Dock and the windows not hidden to the menu bar. Presence "Menu bar only" never goes .regular
  // (the server does while its window is open; the client's stream window is open all session), unless macOS does not draw the status item (keepReachable). ACU_TEST stays .accessory for the process.
  func applyActivationPolicy() {
    guard !testMode else { return }
    let policy: NSApplication.ActivationPolicy = !menuBarItemMissing && (menuBarOnly || ClientSettings.menuBarPresence()) ? .accessory : .regular
    if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
  }

  // Without the status item and without a Dock icon nothing on screen leads to the app.
  func keepReachable() {
    guard !testMode, let si = statusItem, !si.isDrawn else { return }
    menuBarItemMissing = true
    acuLog("status item: macOS does not draw it (button window height 0; see System Settings > Menu Bar > Menu Bar Controls; the switch may be under the name of the terminal that first started the app), showing the Dock icon for this run")
    // A policy switch leaves an active app inactive; applyPresence restores that, and would take focus from another app.
    if NSApp.isActive { applyPresence(ClientSettings.presence(UserDefaults.standard.string(forKey: ClientSettings.presenceKey))) } else { applyActivationPolicy() }
  }

  // The status-item twin of the Settings popup; the popup is synced so its next draft() cannot write the old value back.
  @objc func togglePresence(_ s: Any?) {
    let v = ClientSettings.menuBarPresence() ? "dock" : "menubar"
    UserDefaults.standard.set(v, forKey: ClientSettings.presenceKey)
    settings?.setPresence(v)
    applyPresence(v)
  }

  // The policy switch must not take a visible stream window with it (a full-screen one left its Space on .accessory); it is revealed again, full screen kept.
  func applyPresence(_ v: String) {
    let w = window
    let wasShown = w.map { $0.isVisible || $0.styleMask.contains(.fullScreen) } ?? false
    acuLog("ui: presence \(v), before switch: stream \(w.map(winDesc) ?? "none") visible=\(w?.isVisible ?? false) menuBarOnly=\(menuBarOnly)")
    applyActivationPolicy()
    acuLog("ui: presence \(v), activation \(NSApp.activationPolicy() == .accessory ? "accessory" : "regular")")
    if !testMode { NSApp.activate(ignoringOtherApps: true) }  // a policy change leaves the app inactive; the window the user is in stays key
    if let w, wasShown, !menuBarOnly, !testMode, !w.isVisible || !w.isOnActiveSpace { revealStream(w) }
    acuLog("ui: presence \(v), after switch: stream \(w.map(winDesc) ?? "none") visible=\(w?.isVisible ?? false) onActiveSpace=\(w?.isOnActiveSpace ?? false)")
  }

  // A second launch of the running app (Finder, Spotlight, Dock) behaves as Show. LSUIElement keeps LaunchServices from adding a Dock tile under presence Menu bar only.
  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    acuLog("ui: reopen event (hasVisibleWindows=\(hasVisibleWindows), presence=\(ClientSettings.menuBarPresence() ? "menubar" : "dock"), policy=\(NSApp.activationPolicy() == .accessory ? "accessory" : "regular"), menuBarOnly=\(menuBarOnly))")
    showFromMenuBar(nil)
    return true
  }

  // One status-item item. Hide Window only when there is a window to hide and the app is frontmost.
  @objc func toggleWindow(_ s: Any?) { if windowHideable { hideToMenuBar(nil) } else { showFromMenuBar(nil) } }
  var windowHideable: Bool {
    guard !menuBarOnly, NSApp.isActive else { return false }
    return [window, statusWin?.window, settings?.window].contains { $0?.isVisible == true }
  }

  @objc func showFromMenuBar(_ s: Any?) {
    guard menuBarOnly else {
      // Show is also the way to bring a window out from behind other apps (no Dock icon under Menu bar only; reopen under Dock).
      if !testMode { NSApp.activate(ignoringOtherApps: true) }
      let target: String
      if sessionLive, let w = window { revealStream(w); target = "stream" }
      else if sessionLive { showStatusWindow(); target = "status" }
      else { settings?.show(focus: !testMode); target = "settings" }
      acuLog("ui: show from menu bar (front), \(target)")
      return
    }
    let enterFullScreen = firstFrame && enterFullScreenOnFirstFrame && window != nil
    acuLog("ui: show from menu bar, \(sessionLive ? "stream" : "settings")")
    hideStreamAfterFullscreenExit = false
    leaveMenuBarOnly()
    if sessionLive, let w = window {
      revealStream(w)
      if enterFullScreen { firstFrame = false; w.toggleFullScreen(nil) }
    } else if sessionLive {
      showStatusWindow()  // connected, no stream window yet: the status window is the live UI
    } else {
      settings?.show(focus: !testMode)
    }
  }

  func hideStreamWindow() {
    guard let w = window else { return }
    if w.styleMask.contains(.fullScreen) {
      hideStreamAfterFullscreenExit = true
      w.toggleFullScreen(nil)
    } else {
      hideStreamAfterFullscreenExit = false
      w.orderOut(nil)
    }
  }

  func applyLogin(_ on: Bool) {
    guard loginItemAllowed else { return }
    LoginItem.sync(intentOn: on, launch: false)
  }

  func applyUseUniversalControl(_ on: Bool) {
    guard loginItemAllowed else { return }
    acuLog(UniversalControl.write(use: on))
    capture.refreshUniversalControl()
  }

  // Match: `screenForMatch` (`targetScreen()` while a full-screen launch has no stream window yet, otherwise `screenForStream`). A preset or custom: the chosen pixels, points = pixels / 2. ACU_TEST sends nothing.
  func sendDisplaySize(force: Bool) {
    guard !testMode, link.hasStarted(), link.status().connected else { return }
    if !force && !appliedMatch { return }
    let msg: DisplaySizeMessage
    var screenName = ""
    if appliedMatch {
      let s = screenForMatch()
      screenName = s.localizedName
      let scale = s.backingScaleFactor
      let pw = roundEven(s.frame.width * scale), ph = roundEven(s.frame.height * scale)
      let tw: Int, th: Int
      if abs(scale - 2) < 0.01 { tw = pw / 2; th = ph / 2 } else { tw = Int(s.frame.width.rounded()); th = Int(s.frame.height.rounded()) }
      msg = DisplaySizeMessage(pixelWidth: UInt16(clamping: pw), pixelHeight: UInt16(clamping: ph), pointWidth: UInt16(clamping: max(tw, 0)), pointHeight: UInt16(clamping: max(th, 0)))
    } else {
      msg = DisplaySizeMessage(pixelWidth: UInt16(appliedCustomW), pixelHeight: UInt16(appliedCustomH), pointWidth: UInt16(appliedCustomW / 2), pointHeight: UInt16(appliedCustomH / 2))
    }
    if !force, let prev = lastDisplaySize, prev.pixelWidth == msg.pixelWidth, prev.pixelHeight == msg.pixelHeight { return }
    lastDisplaySize = msg
    acuLog("display size: \(msg.pixelWidth)x\(msg.pixelHeight) px, \(msg.pointWidth)x\(msg.pointHeight) pt\(screenName.isEmpty ? "" : " match \"\(screenName)\"")")
    link.sendDisplaySize(msg.payload())
  }

  func takeSize(_ d: ClientSettingsDraft) {
    appliedMatch = d.mode == "match"
    if let p = ClientSettings.presetPixels(d.mode) {
      appliedCustomW = p.0
      appliedCustomH = p.1
    } else {
      appliedCustomW = d.width
      appliedCustomH = d.height
    }
  }

  func sizeLog(_ d: ClientSettingsDraft) -> String {
    switch d.mode {
    case "match": return "match screen"
    case "5k": return "5k 5120x2880"
    case "4k": return "4k 3840x2160"
    default: return "custom \(d.width)x\(d.height)"
    }
  }
}

func roundEven(_ v: CGFloat) -> Int {
  let n = Int(v.rounded())
  if n % 2 == 0 { return max(0, n) }
  let down = n - 1, up = n + 1
  return max(0, abs(v - CGFloat(down)) <= abs(v - CGFloat(up)) ? down : up)
}

let app = NSApplication.shared
app.setActivationPolicy(testMode || ClientSettings.menuBarPresence() ? .accessory : .regular)  // accessory in test mode: a window is shown without ever taking focus; presence Menu bar only: no Dock icon
let delegate = App()
app.delegate = delegate

let mainMenu = NSMenu()
let appItem = NSMenuItem(); mainMenu.addItem(appItem)
let appMenu = NSMenu(); appItem.submenu = appMenu
appMenu.addItem(withTitle: "About AcuLux Client", action: #selector(App.showAbout(_:)), keyEquivalent: "").target = delegate
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "Settings…", action: #selector(App.showSettings(_:)), keyEquivalent: ",").target = delegate
appMenu.addItem(withTitle: "Start", action: #selector(App.startFromMenu(_:)), keyEquivalent: "").target = delegate
appMenu.addItem(withTitle: "Stop", action: #selector(App.stopStream(_:)), keyEquivalent: "").target = delegate
appMenu.addItem(withTitle: "Connect", action: #selector(App.connectStream(_:)), keyEquivalent: "").target = delegate
appMenu.addItem(withTitle: "Hide to Menu Bar", action: #selector(App.hideToMenuBar(_:)), keyEquivalent: "h").target = delegate
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "Quit AcuLux Client", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
// Without this item Command-V, the dictation fallback for `local`, has no way into a text field.
let editItem = NSMenuItem(); mainMenu.addItem(editItem)
let editMenu = NSMenu(title: "Edit"); editItem.submenu = editMenu
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
let viewItem = NSMenuItem(); mainMenu.addItem(viewItem)
let viewMenu = NSMenu(title: "View"); viewItem.submenu = viewMenu
let fs = viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
fs.keyEquivalentModifierMask = [.control, .command]
viewMenu.addItem(.separator())
let actualItem = viewMenu.addItem(withTitle: "Actual Size", action: #selector(App.actualSize(_:)), keyEquivalent: "1")
let fitItem = viewMenu.addItem(withTitle: "Fit to Screen", action: #selector(App.fitToScreen(_:)), keyEquivalent: "0")
viewMenu.addItem(.separator())
let hudItem = viewMenu.addItem(withTitle: "Show Connection Info", action: #selector(App.toggleHUD(_:)), keyEquivalent: "i")
actualItem.target = delegate; fitItem.target = delegate; hudItem.target = delegate
let windowItem = NSMenuItem(); mainMenu.addItem(windowItem)
let windowMenu = NSMenu(title: "Window"); windowItem.submenu = windowMenu
windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")  // Reaches the key window (status or stream) and so the quit path
windowMenu.addItem(withTitle: "Minimize", action: #selector(App.hideToMenuBar(_:)), keyEquivalent: "m").target = delegate  // Menu bar, not the Dock
app.windowsMenu = windowMenu
app.mainMenu = mainMenu

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
  let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  src.setEventHandler { delegate.beginQuit("signal \(sig)") { exit(0) } }
  src.resume()
  return src
}

app.run()
