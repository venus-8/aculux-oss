import AcuShared
import AppKit
import CGVirtualDisplayPrivate
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import Network
import ScreenCaptureKit

struct ServerConfig {
  var size = "5120x2880", fps = 30, profile = "444", port = Acu.defaultPort
  var codec = "auto", prores = "4444", bonjourType = Acu.bonjourType
  var transport = "udp", udpPayload = UdpVideo.defaultPayload
  var cursor = "overlay"  // overlay: cursor sent as metadata, drawn by the client; video: baked into the stream
  var keepAwake = false

  var dims: (UInt32, UInt32)? {
    let d = size.split(separator: "x").compactMap { UInt32($0) }
    return d.count == 2 && d[0] % 2 == 0 && d[1] % 2 == 0 ? (d[0], d[1]) : nil
  }
  var isValid: Bool {
    dims != nil && ["444", "main"].contains(profile) && ["overlay", "video"].contains(cursor) && ["auto", "hevc", "prores"].contains(codec)
      && ["4444", "422hq"].contains(prores) && ["udp", "tcp"].contains(transport) && (512...UdpVideo.maxPayload).contains(udpPayload)
  }
  var proresFlavor: VideoCodec { prores == "4444" ? .prores4444 : .prores422hq }
  var choice: CodecChoice { codec == "auto" ? .auto : codec == "hevc" ? .forced(.hevc) : .forced(proresFlavor) }
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
  let streamer: Streamer
  var stream: SCStream?
  var filter: SCContentFilter?
  var config: SCStreamConfiguration?
  private var restarting = false  // touched on the main actor only via the Task below
  private(set) var stopped = false

  init(streamer: Streamer) { self.streamer = streamer }

  func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, CMSampleBufferIsValid(sb),
          let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let raw = arr.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
          let px = CMSampleBufferGetImageBuffer(sb) else { return }
    // The frame's own presentation time is on the host clock (mach time); DispatchTime.uptimeNanoseconds is the same timebase in ns.
    let pts = CMSampleBufferGetPresentationTimeStamp(sb)
    let ptsNs = pts.isNumeric ? UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value)) : 0
    streamer.captured(px, ptsNs: ptsNs)
  }

  // Dying here would take the virtual display with it and leave a headless mini without any display (2026-11-04: macOS "Stop" gave
  // SCStreamErrorDomain -3817). The display outlives the capture: re-create the stream with the same filter and configuration.
  // An explicit stop() sets `stopped` first: no restart then.
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    // A replaced stream is niled before stopCapture, so its stop error is not a death of the live capture.
    guard !stopped, stream === self.stream else { return }
    acuLog("capture stopped (\(error)); restarting in 2 s (Ctrl-C quits)")
    Task { await restart() }
  }

  func startStream() async throws {
    guard let filter, let config else { throw NSError(domain: "acu", code: 1) }
    let s = SCStream(filter: filter, configuration: config, delegate: self)
    try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamer.q)
    try await s.startCapture()
    if stopped { try? await s.stopCapture(); return }
    self.stream = s
  }

  func stop() async {
    stopped = true
    if let s = stream { stream = nil; try? await s.stopCapture() }
  }

  // Resize: drop the live stream without arming the death-restart. `stopped` stays false.
  func stopStream() async {
    if let s = stream { stream = nil; try? await s.stopCapture() }
  }

  @MainActor func restart() async {
    if restarting { return }
    restarting = true
    defer { restarting = false }
    while !stopped {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      if stopped { return }
      do {
        try await startStream()
        acuLog("capture restarted")
        streamer.forceKeyframe()
        return
      } catch { acuLog("capture restart failed (\(error)); retrying in 2 s") }
    }
  }
}

// Display state for log lines. Any display id; the callers read it on whatever thread they run on (the CG getters are thread-safe).
func displayBits(_ vid: CGDirectDisplayID) -> (asleep: Int, active: Int, main: Int, builtin: Int) {
  (CGDisplayIsAsleep(vid) != 0 ? 1 : 0, CGDisplayIsActive(vid) != 0 ? 1 : 0, CGDisplayIsMain(vid) != 0 ? 1 : 0, CGDisplayIsBuiltin(vid) != 0 ? 1 : 0)
}

func onlineDisplayIDs() -> [CGDirectDisplayID] {
  var count: UInt32 = 0
  CGGetOnlineDisplayList(0, nil, &count)
  if count == 0 { return [] }
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
  CGGetOnlineDisplayList(count, &ids, &count)
  return Array(ids.prefix(Int(count)))
}

// `main=<id> online=[<id>(asleep=0 active=1 main=1 builtin=0) ...]`; `online=[]` when the list is empty.
func displaySummary() -> String {
  let list = onlineDisplayIDs().map { id -> String in
    let b = displayBits(id)
    return "\(id)(asleep=\(b.asleep) active=\(b.active) main=\(b.main) builtin=\(b.builtin))"
  }
  return "main=\(CGMainDisplayID()) online=[\(list.joined(separator: " "))]"
}

// One line per display event. The begin-configuration callback carries no change and is not logged.
private func displayReconfigured(_ vid: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ info: UnsafeMutableRawPointer?) {
  let names: [(CGDisplayChangeSummaryFlags, String)] = [
    (.addFlag, "add"), (.removeFlag, "remove"), (.setMainFlag, "main"), (.setModeFlag, "mode"), (.enabledFlag, "enabled"),
    (.disabledFlag, "disabled"), (.mirrorFlag, "mirror"), (.unMirrorFlag, "unmirror"), (.movedFlag, "moved"),
    (.desktopShapeChangedFlag, "shape"),
  ]
  let what = names.filter { flags.contains($0.0) }.map(\.1)
  if what.isEmpty { return }
  let b = displayBits(vid)
  var line = "display: reconfig \(vid) \(what.joined(separator: "+")) asleep=\(b.asleep) active=\(b.active) main=\(b.main) builtin=\(b.builtin)"
  if !flags.contains(.removeFlag) {
    line += " pt=\(CGDisplayPixelsWide(vid))x\(CGDisplayPixelsHigh(vid))"
    if let m = CGDisplayCopyDisplayMode(vid) { line += " px=\(m.pixelWidth)x\(m.pixelHeight)" }
  }
  acuLog("\(line) mainDisplay=\(CGMainDisplayID())")
}

// Once per process; the callback runs on the main thread.
private let displayReconfigRegistered: Bool = {
  CGDisplayRegisterReconfigurationCallback(displayReconfigured, nil) == .success
}()

// Server state machine, main thread only: stopped -> starting -> running -> stopping -> stopped. One Streamer, capture, virtual display and
// sampler per Start; Stop releases all of them, so Start after Stop works repeatedly in one process.
final class ServerController {
  enum State { case stopped, starting, running, stopping }
  private(set) var state = State.stopped { didSet { if state != oldValue { onState?(state) } } }
  var onState: ((State) -> Void)?
  var onSnapshot: ((Streamer.Snapshot) -> Void)?  // running only
  var onFailure: ((String, Int32) -> Void)?  // start failed or the server died; state is .stopped already
  var onPermission: ((_ relaunch: Bool) -> Void)?  // Screen Recording missing at Start (relaunch: granted since, but this process cannot capture)
  private let configProvider: () -> ServerConfig
  private let alwaysOpenUdp: Bool
  private let keepAwakeSource: String
  private let followClientSize: Bool
  private let requireAuth: Bool
  var serverId: UUID?
  var pairingService = Pairing.serverService
  var testPairCode: String?  // ACU_TEST_PAIR_CODE after the self-test and bundle gates; never logged
  var requirePairingCode = false
  var persistPairedClients = true  // false for the UI self-test: pairedClients stays off the user's defaults
  private var modePx = (0, 0)
  private var modePt = (0, 0)
  private var descriptorMax = (0, 0)  // descriptor maxPixelsWide/High, set in run(); mode backing cannot exceed it
  private var resizeBusy = false
  private var queuedSize: (msg: DisplaySizeMessage, conn: NWConnection)?  // a newer request replaces this one; the replaced request is not answered
  var onDisplayMode: ((String) -> Void)?  // main thread; the window's shared-screen line
  private(set) var streamer: Streamer?
  private(set) var config: ServerConfig
  private var virtualDisplay: CGVirtualDisplay?
  private var displayID: CGDirectDisplayID = 0
  private var capture: Capture?
  private var cursorSender: CursorSender?
  private var inputSampler: InputSampler?
  private var starts = 0
  private var sawDenied = false
  // Own observers. main.swift's sleep/wake tokens only log. Kept for this object's life so the notes are not dropped.
  private var screensAsleep = false
  private var wakeGeneration = 0
  private var screenNoteTokens: [NSObjectProtocol] = []
  private var releasing = false
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
  private var terminating = false
  private var terminateWaiters: [CheckedContinuation<Void, Never>] = []

  init(config: @escaping () -> ServerConfig, alwaysOpenUdp: Bool, keepAwakeSource: String, followClientSize: Bool, requireAuth: Bool = false) {
    configProvider = config; self.alwaysOpenUdp = alwaysOpenUdp; self.keepAwakeSource = keepAwakeSource
    self.followClientSize = followClientSize
    self.requireAuth = requireAuth
    self.config = config()
    startScreenNotes()
  }

  // Two notes, kept on `screenNoteTokens` for this object's life. Dropping the tokens removes the observers.
  private func startScreenNotes() {
    let notes = NSWorkspace.shared.notificationCenter
    screenNoteTokens = [
      notes.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
        self?.screensAsleep = true
      },
      notes.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
        guard let self else { return }
        self.screensAsleep = false
        self.wakeGeneration &+= 1
      },
    ]
    if screenNoteTokens.count != 2 { acuLog("display: sleep observers \(screenNoteTokens.count)") }
    if !displayReconfigRegistered { acuLog("display: reconfiguration callback not registered") }
  }

  func start() {
    guard state == .stopped, !terminating else { return }  // Start pressed during the quit wait would create a display the exit then orphans
    if !CGPreflightScreenCaptureAccess() {
      sawDenied = true
      // Preflight only reads the state; the request shows the system prompt and adds the app to the Screen Recording list.
      let granted = CGRequestScreenCaptureAccess()
      acuLog("server: screen recording not granted (request: \(granted ? "granted" : "not granted yet"))")
      onPermission?(false)
      return
    }
    if sawDenied {  // denied earlier in this process: capture cannot start here even after the grant
      acuLog("server: screen recording granted after launch; relaunch required")
      onPermission?(true)
      return
    }
    let cfg = configProvider()
    guard cfg.isValid, let dims = cfg.dims else { onFailure?("invalid settings (size \(cfg.size), codec \(cfg.codec), transport \(cfg.transport), udpPayload \(cfg.udpPayload))", 2); return }
    config = cfg
    state = .starting
    Task { @MainActor in await run(cfg, dims.0, dims.1) }
  }

  func stop(reason: String) {
    guard state == .running else { return }
    state = .stopping
    Task { @MainActor in
      await tearDown(reason: reason)
      state = .stopped
      acuLog("server: stopped (\(reason))")
    }
  }

  // Signal and Quit arrive on the main queue. The wake wait has to yield: a blocking wait in that handler never
  // delivers screensDidWake, and the display callbacks run on desc.queue (the main queue) so they would not run either.
  // A second call waits for the first. `terminating` stays set: this process is exiting.
  @MainActor func terminate(reason: String) async {
    if terminating {
      await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in terminateWaiters.append(k) }
      return
    }
    terminating = true
    streamer?.shutdown()
    streamer = nil
    if let c = capture { await c.stop(); capture = nil }
    cursorSender?.stop(); cursorSender = nil
    inputSampler?.stop(); inputSampler = nil
    await releaseOwnedDisplay(reason: reason)
    let waiters = terminateWaiters
    terminateWaiters.removeAll()
    for w in waiters { w.resume() }
  }

  @MainActor private func fail(_ msg: String, code: Int32 = 1) async {
    acuLog(msg)
    await tearDown(reason: msg)
    state = .stopped
    acuLog("server: stopped (\(msg))")
    onFailure?(msg, code)
  }

  @MainActor private func run(_ cfg: ServerConfig, _ pw: UInt32, _ ph: UInt32) async {
    starts += 1
    acuLog("server: starting")
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = "acu-lux"
    // UI server: the ceiling is the largest later client size, not the size created now, so a display opened at the
    // settings default can take 5120x2880 or a custom size afterwards. Flag launches stay capped at the flag size.
    if followClientSize {
      desc.maxPixelsWide = 7680
      desc.maxPixelsHigh = 4320
    } else {
      desc.maxPixelsWide = pw
      desc.maxPixelsHigh = ph
    }
    descriptorMax = (Int(desc.maxPixelsWide), Int(desc.maxPixelsHigh))
    desc.sizeInMillimeters = CGSize(width: 597, height: 336)
    desc.vendorID = 0x3456
    desc.productID = 0x1234
    desc.serialNum = UInt32(getpid()) &+ UInt32(starts) << 20  // identical vendor/product/serial makes init return nil, also for a display that is still going away
    desc.terminationHandler = { _, _ in acuLog("virtual display terminated by system") }
    await flushOrphanDisplays()
    guard let vd = CGVirtualDisplay(descriptor: desc) else { await fail("CGVirtualDisplay init returned nil"); return }
    virtualDisplay = vd
    let vid = CGDirectDisplayID(vd.displayID)
    displayID = vid
    // Created size is an @2x request: 5120×2880 px is 2560×1440 pt. Listing only the point mode keeps that backing.
    let pxW = Int(pw), pxH = Int(ph), ptW = Int(pw / 2), ptH = Int(ph / 2)
    let settings = virtualDisplaySettings(pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH)
    acuLog("virtual display \(vid) created, apply=\(vd.applySettings(settings))")

    let st = Streamer(width: Int(pw), height: Int(ph), fps: cfg.fps, profile444: cfg.profile == "444", port: cfg.port, choice: cfg.choice, proresFlavor: cfg.proresFlavor,
                      bonjourType: cfg.bonjourType, transportUdp: cfg.transport == "udp", udpPayload: cfg.udpPayload)
    st.alwaysOpenUdp = alwaysOpenUdp
    streamer = st
    let cap = Capture(streamer: st)
    capture = cap

    var found: (SCDisplay, SCContentFilter, Int, Int, Int, Int)?
    let deadline = Date().addingTimeInterval(10)
    var modesLogged = false, failLogged = false
    var lastModes: [CGDisplayMode] = []
    while Date() < deadline {
      let modes = copyDisplayModes()
      if !modes.isEmpty { lastModes = modes }
      _ = selectExactMode(pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH, logged: &modesLogged, failLogged: &failLogged)
      if let f = await findDisplay(vid) {
        found = f
        if f.4 == pxW && f.5 == pxH { break }
      }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    if !modesLogged { logModeList(lastModes) }
    guard let (_, filter, wpt, hpt, wpx, hpx) = found else { await fail("virtual display never appeared in SCShareableContent"); return }
    if wpx != pxW || hpx != pxH { acuLog("warning: display is \(wpx)x\(hpx)px, requested \(pw)x\(ph)") }
    acuLog("capture target: \(wpt)x\(hpt) pt, \(wpx)x\(hpx) px")
    modePx = (wpx, hpx)
    modePt = (wpt, hpt)

    let cfgSC = SCStreamConfiguration()
    cfgSC.width = wpx
    cfgSC.height = hpx
    cfgSC.showsCursor = cfg.cursor == "video"
    acuLog("cursor mode: \(cfg.cursor) (\(cfg.cursor == "video" ? "baked into the video" : "sent as metadata at 120 Hz, drawn by the client"))")
    var cs: CursorSender?
    if cfg.cursor == "overlay" {
      let c = CursorSender(display: vid) { [st] in st.sendControl($0) }
      c.start()
      cursorSender = c
      cs = c
    }
    let sampler = InputSampler(display: vid) { [st] in st.sendControl($0) }  // main queue only
    sampler.start()
    inputSampler = sampler
    st.onClientReady = { cs?.clientConnected(); Task { @MainActor in sampler.clientConnected() } }
    st.onClientGone = { cs?.clientGone(); Task { @MainActor in sampler.clientGone() } }
    st.onSnapshot = { [weak self, weak st] s in if let self, self.state == .running, self.streamer === st { self.onSnapshot?(s) } }
    let stId = ObjectIdentifier(st)  // Streamer is not Sendable: the main-queue hop carries its identity only
    st.onFatal = { [weak self] msg in
      Task { @MainActor in
        guard let self, self.state == .running, self.streamer.map(ObjectIdentifier.init) == stId else { return }
        self.state = .stopping
        await self.fail(msg, code: 5)
      }
    }
    cfgSC.pixelFormat = kCVPixelFormatType_32BGRA
    cfgSC.colorSpaceName = CGColorSpace.sRGB
    cfgSC.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(cfg.fps))
    cfgSC.queueDepth = 6

    st.width = wpx
    st.height = hpx
    // UI server lists a point mode and selects it. Pixels that still differ are restored and reported.
    st.acceptDisplaySize = followClientSize
    st.inputDisplayID = vid  // once, before listen; noteInput reads it on q
    st.requireAuth = requireAuth
    st.requirePairingCode = requirePairingCode
    st.persistPairedClients = persistPairedClients
    st.serverId = serverId
    st.pairingService = pairingService
    st.onDisplaySize = { [weak self] msg, reason, conn in
      guard let self else { return }
      if let reason {
        self.replyDisplaySize(msg, px: self.modePx, pt: self.modePt, reason: reason, to: conn)
        return
      }
      self.enqueueDisplaySize(msg, from: conn)
    }
    guard st.setupEncoder() else { await fail("encoder setup failed", code: 4); return }
    do { try st.listen() } catch { await fail("listen failed: \(error)", code: 5); return }
    st.startStats()
    if let testPairCode { st.useFixedPairingCode(testPairCode) }
    st.setKeepAwake(cfg.keepAwake, source: keepAwakeSource)

    cap.filter = filter
    cap.config = cfgSC
    do { try await cap.startStream() } catch { await fail("startCapture failed: \(error)"); return }
    acuLog("ready: virtual display \(vid) \(wpx)x\(hpx)px (\(wpt)x\(hpt)pt), port \(cfg.port), bonjour \"\(st.bonjourName)\"")
    acuLog("server: started (display \(vid), port \(cfg.port))")
    state = .running
  }

  func setRequirePairingCode(_ on: Bool) {
    requirePairingCode = on
    streamer?.setRequirePairingCode(on)
  }

  // A running server forgets on its queue. Stopped: the record and the defaults row go here; the window drops the row.
  func forgetClient(_ id: UUID) {
    if let st = streamer { st.forgetClient(id); return }
    let service = pairingService
    let key = id.uuidString
    let persist = persistPairedClients
    DispatchQueue.global(qos: .userInitiated).async {
      _ = PairingKeychain.delete(service: service, account: key)
      var name = "Unknown Mac"
      if persist {
        let d = Bundle.main.bundleIdentifier == ServerSettings.suite ? UserDefaults.standard : (UserDefaults(suiteName: ServerSettings.suite) ?? .standard)
        var raw = d.dictionary(forKey: Pairing.pairedClientsKey) ?? [:]
        if let row = raw[key] as? [String: Any], let n = row["name"] as? String, !n.isEmpty { name = n }
        raw.removeValue(forKey: key)
        d.set(raw, forKey: Pairing.pairedClientsKey)
      }
      acuLog("auth: forgot \(name)")
    }
  }

  // Order: client closed first (with the reason), then listener / Bonjour / UDP / encoder / assertion, capture, samplers, virtual display.
  @MainActor private func tearDown(reason: String) async {
    if let st = streamer {
      await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in st.stop(reason: reason) { k.resume() } }
      streamer = nil
    }
    if let c = capture { await c.stop(); capture = nil }
    cursorSender?.stop(); cursorSender = nil
    inputSampler?.stop(); inputSampler = nil
    await releaseOwnedDisplay(reason: releaseTag(reason))
    displayID = 0
  }

  // WindowServer defers CGXVirtualDisplayDestroy while the display is not awake ("Deferred hotplugs cannot be processed
  // in a non-wake state"): the id stays online, and can stay main, after this process is gone. Wake first. The user-activity
  // assertion stays until the id has left or the 3 s wait ends, so the remove is not deferred again.
  @MainActor private func releaseOwnedDisplay(reason: String) async {
    if releasing {
      await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in releaseWaiters.append(k) }
      return
    }
    releasing = true
    await performRelease(reason: reason)
    let waiters = releaseWaiters
    releaseWaiters.removeAll()
    releasing = false
    for w in waiters { w.resume() }
  }

  @MainActor private func performRelease(reason: String) async {
    guard virtualDisplay != nil else { return }
    let vid = displayID
    let assertion = await wakeAsleepDisplay(vid, wakingLine: "display: waking before release (\(reason))")
    virtualDisplay = nil
    await waitOffline(vid, orphan: false)
    if assertion != 0 { IOPMAssertionRelease(assertion) }
    if displayID == vid { displayID = 0 }
  }

  private func releaseTag(_ reason: String) -> String {
    if reason == "settings apply" { return "settings" }
    if reason.hasPrefix("stop requested") { return "stop" }
    return "fail"
  }

  // Serial is `pid &+ starts << 20`. A display whose pid is us (an earlier start still leaving) or not running is an
  // orphan from a release that WindowServer deferred, or from kill -9 / a crash (nothing in that process runs). A pid
  // that is still alive is another server: smoke runs a flag server beside the installed server, and that display is not touched.
  @MainActor private func flushOrphanDisplays() async {
    var orphans: [CGDirectDisplayID] = []
    for id in acuLuxDisplayIDs() {
      let serial = CGDisplaySerialNumber(id)
      let pid = pid_t(serial & 0xFFFFF)
      let mine = pid == getpid()
      if mine || ownerMissing(pid) {
        let who = mine ? "this process" : "not running"
        let bits = displayBits(id)
        acuLog("display: orphan \(id) serial \(serial) (pid \(pid), \(who)) asleep=\(bits.asleep) main=\(bits.main)")
        orphans.append(id)
      } else {
        acuLog("display: \(id) belongs to running pid \(pid)")
      }
    }
    guard !orphans.isEmpty else { return }
    var assertion: IOPMAssertionID = 0
    if let asleepID = orphans.first(where: { isAsleep($0) }) {
      assertion = await wakeAsleepDisplay(asleepID, wakingLine: "display: waking orphan \(asleepID)")
    }
    for id in orphans { await waitOffline(id, orphan: true) }
    if assertion != 0 { IOPMAssertionRelease(assertion) }
  }

  // EPERM means the pid exists and is not ours. kill(0, 0) would hit this process group, so a non-positive pid is "missing" without a call.
  private func ownerMissing(_ pid: pid_t) -> Bool {
    if pid <= 0 { return true }
    if kill(pid, 0) == 0 { return false }
    return errno == ESRCH
  }

  private func isAsleep(_ vid: CGDirectDisplayID) -> Bool {
    screensAsleep || CGDisplayIsAsleep(vid) != 0
  }

  // `kIOPMUserActiveLocal` is what `caffeinate -u` declares. Held by the caller until the following offline wait ends.
  @MainActor private func wakeAsleepDisplay(_ vid: CGDirectDisplayID, wakingLine: String) async -> IOPMAssertionID {
    guard isAsleep(vid) else { return 0 }
    acuLog(wakingLine)
    var assertion: IOPMAssertionID = 0
    let created = IOPMAssertionDeclareUserActivity("acu-lux release" as CFString, kIOPMUserActiveLocal, &assertion)
    if created != kIOReturnSuccess {
      acuLog("display: user activity failed (\(created))")
      assertion = 0
    }
    let gen = wakeGeneration
    let start = Date()
    var awake = false
    for _ in 0..<50 {
      if wakeGeneration != gen || CGDisplayIsAsleep(vid) == 0 { awake = true; break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    if !awake && (wakeGeneration != gen || CGDisplayIsAsleep(vid) == 0) { awake = true }
    if awake { acuLog("display: awake after \(elapsedMs(start)) ms") }
    else { acuLog("display: still asleep after 5000 ms, releasing anyway") }
    return assertion
  }

  // A new display with the same vendor/product fails init while this id is still online. Every release waits for it to leave.
  @MainActor private func waitOffline(_ vid: CGDirectDisplayID, orphan: Bool) async {
    let start = Date()
    var gone = false
    for _ in 0..<30 {
      if !onlineDisplayIDs().contains(vid) { gone = true; break }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    if !gone && !onlineDisplayIDs().contains(vid) { gone = true }
    if gone {
      let ms = elapsedMs(start)
      acuLog(orphan ? "display: orphan \(vid) gone after \(ms) ms" : "virtual display \(vid) gone after \(ms) ms")
      return
    }
    if orphan {
      acuLog("error: display: orphan \(vid) still online 3000 ms after wake")
      return
    }
    let bits = displayBits(vid)
    acuLog("error: virtual display \(vid) still online 3000 ms after release (asleep=\(bits.asleep), active=\(bits.active), main=\(bits.main))")
  }

  private func elapsedMs(_ start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

  private func acuLuxDisplayIDs() -> [CGDirectDisplayID] {
    onlineDisplayIDs().filter { CGDisplayVendorNumber($0) == 0x3456 && CGDisplayModelNumber($0) == 0x1234 }
  }

  // Latest client size wins while a resize is in flight. Main thread only.
  // Replacing `queuedSize` drops the previous request with no displaySizeResult.
  private func enqueueDisplaySize(_ msg: DisplaySizeMessage, from conn: NWConnection) {
    queuedSize = (msg, conn)
    guard !resizeBusy else { return }
    resizeBusy = true
    Task { @MainActor in
      while let next = self.queuedSize {
        self.queuedSize = nil
        await self.applyClientSize(next.msg, from: next.conn)
      }
      self.resizeBusy = false
    }
  }

  // A listed mode is a point size. With hiDPI on, CoreGraphics uses a @2x backing when 2× the mode fits under the
  // descriptor max (2*dim <= max on both axes). Listing 2940×1912 came back 5880×3824. An @2x request (pixels = 2× points)
  // lists only the point mode, so that backing is the requested pixels. A 1x request lists the pixel size; if 2× of it still
  // fits under the max, hiDPI is off so the backing cannot double, otherwise the max already blocks the double.
  private func virtualDisplaySettings(pxW: Int, pxH: Int, ptW: Int, ptH: Int) -> CGVirtualDisplaySettings {
    let settings = CGVirtualDisplaySettings()
    let twoX = ptW > 0 && ptH > 0 && pxW == ptW * 2 && pxH == ptH * 2
    if twoX {
      settings.hiDPI = 1
      settings.modes = [CGVirtualDisplayMode(width: UInt32(ptW), height: UInt32(ptH), refreshRate: 60)]
    } else {
      let (maxW, maxH) = descriptorMax
      let fitsDoubled = pxW > 0 && pxH > 0 && pxW * 2 <= maxW && pxH * 2 <= maxH
      settings.hiDPI = fitsDoubled ? 0 : 1
      settings.modes = [CGVirtualDisplayMode(width: UInt32(pxW), height: UInt32(pxH), refreshRate: 60)]
    }
    return settings
  }

  private func copyDisplayModes() -> [CGDisplayMode] {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    return (CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode]) ?? []
  }

  private func logModeList(_ modes: [CGDisplayMode]) {
    guard !modes.isEmpty else { acuLog("display size: modes (none)"); return }
    let list = modes.map { "\($0.pixelWidth)x\($0.pixelHeight)px/\($0.width)x\($0.height)pt" }.joined(separator: " ")
    acuLog("display size: modes \(list)")
  }

  private func modeIs(_ mode: CGDisplayMode, pxW: Int, pxH: Int, ptW: Int, ptH: Int) -> Bool {
    mode.pixelWidth == pxW && mode.pixelHeight == pxH && mode.width == ptW && mode.height == ptH
  }

  // Logs the candidate list once. Configures only when the active mode is not already the requested pixels and points.
  @discardableResult
  private func selectExactMode(pxW: Int, pxH: Int, ptW: Int, ptH: Int, logged: inout Bool, failLogged: inout Bool) -> Bool {
    let modes = copyDisplayModes()
    guard let mode = modes.first(where: { modeIs($0, pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH) }) else { return false }
    if !logged { logged = true; logModeList(modes) }
    if let cur = CGDisplayCopyDisplayMode(displayID), modeIs(cur, pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH) { return true }
    var cfg: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&cfg)
    guard begin == .success, let cfg else {
      if !failLogged { failLogged = true; acuLog("display size: select failed begin=\(begin.rawValue)") }
      return false
    }
    let setErr = CGConfigureDisplayWithDisplayMode(cfg, displayID, mode, nil)
    if setErr != .success {
      CGCancelDisplayConfiguration(cfg)
      if !failLogged { failLogged = true; acuLog("display size: select failed set=\(setErr.rawValue)") }
      return false
    }
    let doneErr = CGCompleteDisplayConfiguration(cfg, .forSession)  // a new display serial on every Start; .permanently would write a preferences entry each time
    if doneErr != .success {
      if !failLogged { failLogged = true; acuLog("display size: select failed done=\(doneErr.rawValue)") }
      return false
    }
    return true
  }

  private func replyDisplaySize(_ msg: DisplaySizeMessage, px: (Int, Int), pt: (Int, Int), reason: String, to conn: NWConnection) {
    let result = DisplaySizeResultMessage(
      pixelWidth: msg.pixelWidth, pixelHeight: msg.pixelHeight,
      appliedPixelWidth: UInt16(clamping: max(px.0, 0)), appliedPixelHeight: UInt16(clamping: max(px.1, 0)),
      appliedPointWidth: UInt16(clamping: max(pt.0, 0)), appliedPointHeight: UInt16(clamping: max(pt.1, 0)),
      reason: reason)
    streamer?.sendControl(wireMessage(.displaySizeResult, result.payload()), to: conn)
  }

  // Restore does not log modes again: the request already logged the list it refused.
  @MainActor private func restoreDisplaySettings(px: (Int, Int), pt: (Int, Int)) async {
    guard let vd = virtualDisplay else { return }
    let back = vd.applySettings(virtualDisplaySettings(pxW: px.0, pxH: px.1, ptW: pt.0, ptH: pt.1))
    acuLog("display size: restore apply=\(back)")
    var logged = true, failLogged = false
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      guard virtualDisplay != nil else { return }
      if selectExactMode(pxW: px.0, pxH: px.1, ptW: pt.0, ptH: pt.1, logged: &logged, failLogged: &failLogged) { return }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    acuLog("display size: restore did not reach \(px.0)x\(px.1) px")
  }

  @MainActor private func applyClientSize(_ msg: DisplaySizeMessage, from conn: NWConnection) async {
    let pxW = Int(msg.pixelWidth), pxH = Int(msg.pixelHeight), ptW = Int(msg.pointWidth), ptH = Int(msg.pointHeight)
    guard state == .running, let vd = virtualDisplay, let cap = capture, let st = streamer else {
      acuLog("display size: ignored, server not running")
      replyDisplaySize(msg, px: modePx, pt: modePt, reason: "apply failed", to: conn)
      return
    }
    // Height stops at the descriptor max high. A mode taller than that cannot be applied.
    guard pxW % 2 == 0, pxH % 2 == 0, (640...7680).contains(pxW), (640...4320).contains(pxH) else {
      acuLog("display size: rejected \(pxW)x\(pxH) px")
      replyDisplaySize(msg, px: modePx, pt: modePt, reason: "rejected: out of range", to: conn)
      return
    }
    if pxW == modePx.0, pxH == modePx.1, ptW == modePt.0, ptH == modePt.1 {
      acuLog("display size: requested \(pxW)x\(pxH) px, \(ptW)x\(ptH) pt, already \(modePx.0)x\(modePx.1) px, \(modePt.0)x\(modePt.1) pt")
      replyDisplaySize(msg, px: modePx, pt: modePt, reason: "", to: conn)
      return
    }
    let ok = vd.applySettings(virtualDisplaySettings(pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH))
    acuLog("display size: requested \(pxW)x\(pxH) px, \(ptW)x\(ptH) pt, apply=\(ok)")
    guard ok else {
      acuLog("display size: apply failed, keeping \(modePx.0)x\(modePx.1) px")
      replyDisplaySize(msg, px: modePx, pt: modePt, reason: "apply failed", to: conn)
      return
    }
    let prevPx = modePx, prevPt = modePt
    guard let oldFilter = cap.filter, let oldConfig = cap.config else {
      acuLog("display size: capture not configured, restoring \(prevPx.0)x\(prevPx.1) px")
      await restoreDisplaySettings(px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    var picked: (Int, Int, Int, Int)?
    let deadline = Date().addingTimeInterval(5)
    var modesLogged = false, failLogged = false
    var lastModes: [CGDisplayMode] = []
    while Date() < deadline {
      guard state == .running, virtualDisplay != nil else {
        replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
        return
      }
      let modes = copyDisplayModes()
      if !modes.isEmpty { lastModes = modes }
      _ = selectExactMode(pxW: pxW, pxH: pxH, ptW: ptW, ptH: ptH, logged: &modesLogged, failLogged: &failLogged)
      if let f = await findDisplay(displayID) {
        picked = (f.2, f.3, f.4, f.5)
        if f.4 == pxW && f.5 == pxH { break }
      }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    if !modesLogged { logModeList(lastModes) }
    guard state == .running, virtualDisplay != nil, let (wpt, hpt, wpx, hpx) = picked else {
      acuLog("display size: mode not readable, keeping \(prevPx.0)x\(prevPx.1) px")
      await restoreDisplaySettings(px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    let hz = Int((CGDisplayCopyDisplayMode(displayID)?.refreshRate ?? 0).rounded())
    acuLog("display size: mode \(wpx)x\(hpx) px, \(wpt)x\(hpt) pt @\(hz)Hz")
    if wpx != pxW || hpx != pxH {
      acuLog("display size: mode \(wpx)x\(hpx) px is not requested \(pxW)x\(pxH), restoring \(prevPx.0)x\(prevPx.1)")
      await restoreDisplaySettings(px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "not applied: mode came back \(wpx)x\(hpx)", to: conn)
      return
    }
    if wpx == prevPx.0, hpx == prevPx.1 {
      modePt = (wpt, hpt)
      acuLog("display size: mode stayed \(wpx)x\(hpx) px, stream unchanged")
      replyDisplaySize(msg, px: (wpx, hpx), pt: (wpt, hpt), reason: "", to: conn)
      return
    }
    await cap.stopStream()
    guard state == .running, virtualDisplay != nil, streamer === st else {
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    let encOK = await retarget(st, width: wpx, height: hpx)
    guard state == .running, virtualDisplay != nil, streamer === st else {
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    guard encOK else {
      acuLog("display size: encoder setup failed, keeping \(prevPx.0)x\(prevPx.1) px")
      await restoreCapture(cap, st, filter: oldFilter, config: oldConfig, px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "encoder setup failed", to: conn)
      return
    }
    guard state == .running, virtualDisplay != nil, let found = await findDisplay(displayID) else {
      acuLog("display size: capture target missing after resize, keeping \(prevPx.0)x\(prevPx.1) px")
      await restoreCapture(cap, st, filter: oldFilter, config: oldConfig, px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    let cfgSC = SCStreamConfiguration()
    cfgSC.width = wpx
    cfgSC.height = hpx
    cfgSC.showsCursor = oldConfig.showsCursor
    cfgSC.pixelFormat = oldConfig.pixelFormat
    cfgSC.colorSpaceName = oldConfig.colorSpaceName
    cfgSC.minimumFrameInterval = oldConfig.minimumFrameInterval
    cfgSC.queueDepth = oldConfig.queueDepth
    cap.filter = found.1
    cap.config = cfgSC
    do {
      try await cap.startStream()
    } catch {
      acuLog("display size: startCapture failed (\(error)), keeping \(prevPx.0)x\(prevPx.1) px")
      await restoreCapture(cap, st, filter: oldFilter, config: oldConfig, px: prevPx, pt: prevPt)
      replyDisplaySize(msg, px: prevPx, pt: prevPt, reason: "apply failed", to: conn)
      return
    }
    modePx = (wpx, hpx)
    modePt = (wpt, hpt)
    onDisplayMode?(ServerWindow.screenText(size: "\(wpx)x\(hpx)", fps: config.fps))
    st.forceKeyframe()
    replyDisplaySize(msg, px: (wpx, hpx), pt: (wpt, hpt), reason: "", to: conn)
  }

  @MainActor private func restoreCapture(_ cap: Capture, _ st: Streamer, filter: SCContentFilter, config: SCStreamConfiguration, px: (Int, Int), pt: (Int, Int)) async {
    await restoreDisplaySettings(px: px, pt: pt)
    guard await retarget(st, width: px.0, height: px.1), state == .running else { return }
    cap.filter = filter
    cap.config = config
    do { try await cap.startStream() } catch { acuLog("display size: capture restart failed (\(error))") }
  }

  private func retarget(_ st: Streamer, width: Int, height: Int) async -> Bool {
    await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
      st.retarget(width: width, height: height) { k.resume(returning: $0) }
    }
  }

  private func findDisplay(_ vid: CGDirectDisplayID) async -> (SCDisplay, SCContentFilter, Int, Int, Int, Int)? {
    guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
          let d = content.displays.first(where: { $0.displayID == vid }) else { return nil }
    let filter = SCContentFilter(display: d, excludingWindows: [])
    let info = SCShareableContent.info(for: filter)
    let s = Double(info.pointPixelScale)
    return (d, filter, Int(info.contentRect.width), Int(info.contentRect.height), Int((info.contentRect.width * s).rounded()), Int((info.contentRect.height * s).rounded()))
  }
}
