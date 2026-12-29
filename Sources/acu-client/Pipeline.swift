import AcuShared
import AppKit
import CoreMedia
import CryptoKit
import Foundation
import Network
import VideoToolbox
import os

final class Stats {
  private let lock = NSLock()
  private var recv = 0, decoded = 0, shown = 0, bytes = 0, keys = 0
  private var decSum = 0.0, decMax = 0.0, ageSum = 0.0, ageMax = 0.0, ageN = 0
  func received(bytes b: Int, key: Bool) { lock.lock(); recv += 1; bytes += b; if key { keys += 1 }; lock.unlock() }
  func decodedOne(ms: Double, ageMs: Double) {
    lock.lock(); decoded += 1; decSum += ms; decMax = max(decMax, ms); ageSum += ageMs; ageMax = max(ageMax, ageMs); ageN += 1; lock.unlock()
  }
  func shownOne() { lock.lock(); shown += 1; lock.unlock() }
  // Presentation cadence. `presented` runs on the main queue right before the layer gets a frame; the interval is between
  // consecutive hand-overs (monotonic). `refreshNs` is the window screen's refresh period, 0 until known (late/doubled stay 0 then).
  private var refreshNs = 0.0, lastPresentNs: UInt64 = 0
  private var presN = 0, presSum = 0.0, presMax = 0.0, presLate = 0, presDoubled = 0
  func setRefresh(hz: Int) { lock.lock(); refreshNs = hz > 0 ? 1e9 / Double(hz) : 0; lock.unlock() }
  func presented() {
    let now = DispatchTime.now().uptimeNanoseconds
    lock.lock(); defer { lock.unlock() }
    defer { lastPresentNs = now }
    guard lastPresentNs != 0 else { return }
    let d = Double(now &- lastPresentNs)
    presN += 1; presSum += d; presMax = max(presMax, d)
    if refreshNs > 0 { if d > 1.5 * refreshNs { presLate += 1 } else if d < 0.5 * refreshNs { presDoubled += 1 } }
  }
  private var udpOn = false, udpLine = ""
  func setUdp(active: Bool) { lock.lock(); udpOn = active; lock.unlock() }
  // The receiver's once-per-second udp part of the stats line (", udp frames ok ..."), empty when not on UDP.
  func setUdpLine(_ s: String) { lock.lock(); udpLine = s; lock.unlock() }
  // One second of numbers; the 1 Hz tick takes it once and feeds both the `stats:` log line and the HUD.
  struct Snapshot {
    var recv = 0, decoded = 0, shown = 0, keys = 0
    var mbit = 0.0, decAvg = 0.0, decMax = 0.0, ageAvg = 0.0, ageMax = 0.0
    var udpOn = false, udpLine = ""
    var presN = 0, presAvg = 0.0, presMax = 0.0, presLate = 0, presDoubled = 0
    // Empty when no frame was shown this second. Interval between frames handed to the layer, `late` > 1.5x and `doubled` < 0.5x the screen refresh period.
    var presentLine: String? {
      presN > 0 ? String(format: "present: interval avg/max %.1f/%.1f ms, late %d, doubled %d", presAvg, presMax, presLate, presDoubled) : nil
    }
    // scripts/log-summary.ts and scripts/smoke-local.sh grep this text.
    var line: String {
      String(format: "stats: recv %d fps, decoded %d fps, shown %d fps, %.1f Mbit/s, decode %.1f/%.1f ms avg/max, age %.0f/%.0f ms avg/max, keyframes %d",
             recv, decoded, shown, mbit, decAvg, decMax, ageAvg, ageMax, keys) + (udpOn ? udpLine : "")
    }
  }
  func snapshot() -> Snapshot {
    lock.lock(); defer { lock.unlock(); recv = 0; decoded = 0; shown = 0; bytes = 0; keys = 0; decSum = 0; decMax = 0; ageSum = 0; ageMax = 0; ageN = 0
      presN = 0; presSum = 0; presMax = 0; presLate = 0; presDoubled = 0 }
    return Snapshot(recv: recv, decoded: decoded, shown: shown, keys: keys, mbit: Double(bytes) * 8 / 1e6, decAvg: decoded > 0 ? decSum / Double(decoded) : 0,
                    decMax: decMax, ageAvg: ageN > 0 ? ageSum / Double(ageN) : 0, ageMax: ageMax, udpOn: udpOn, udpLine: udpLine,
                    presN: presN, presAvg: presN > 0 ? presSum / Double(presN) / 1e6 : 0, presMax: presMax / 1e6, presLate: presLate, presDoubled: presDoubled)
  }
}

// Decodes every frame (P-frames chain) synchronously on its own queue, hands the newest picture to `onFrame`.
final class Decoder {
  let queue = DispatchQueue(label: "acu.decode")
  private var fmt: CMVideoFormatDescription?
  private var session: VTDecompressionSession?
  private var index: Int64 = 0
  private var failedFrames = 0, failLogNs: UInt64 = 0  // on `queue`
  let stats: Stats
  var onFormat: ((Int, Int) -> Void)?
  var onFrame: ((CVPixelBuffer) -> Void)?
  init(stats: Stats) { self.stats = stats }

  // HUD text of the current format ("HEVC 4:4:4", "ProRes 422 HQ"); set on `queue`, read from main.
  // `keyframes` counts keyframes `frame()` has decoded since launch; `codecKeys` is its value when the current format was set.
  // All change under `codecLock`, so a reader cannot see a new codec and the previous count.
  private let codecLock = NSLock()
  private var codecName = "-"
  private var keyframes = 0, codecKeys = 0
  var codecText: String { codecLock.lock(); defer { codecLock.unlock() }; return codecName }
  var keyframesDecoded: Int { codecLock.lock(); defer { codecLock.unlock() }; return keyframes }
  enum UdpGate { case ready, needKeyframe, noFormat }
  // What a UDP receiver that started when `keyframesDecoded` was `base` may feed: nothing without a format; HEVC frames only after a keyframe was
  // decoded since the receiver started and since the current format was set (a reconnect, retarget or codec switch breaks the chain). ProRes is
  // intra-only: ready once its text is set.
  func udpGate(since base: Int) -> UdpGate {
    codecLock.lock(); defer { codecLock.unlock() }
    if codecName == "-" { return .noFormat }
    return codecName.hasPrefix("HEVC") && keyframes <= max(base, codecKeys) ? .needKeyframe : .ready
  }
  func setCodecText(_ s: String) { codecLock.lock(); codecName = s; codecKeys = keyframes; codecLock.unlock() }
  func noteKeyframe() { codecLock.lock(); keyframes += 1; codecLock.unlock() }

  // general_profile_idc of the SPS (NAL type 33): 4 = RExt (the server's Main444), 1/2 = Main/Main10 (4:2:0). Anything else: plain "HEVC".
  private static func hevcText(_ sets: [Data]) -> String {
    guard let sps = sets.first(where: { $0.count > 3 && (($0[$0.startIndex] >> 1) & 0x3f) == 33 }) else { return "HEVC" }
    switch sps[sps.startIndex + 3] & 0x1f {
    case 4: return "HEVC 4:4:4"
    case 1, 2: return "HEVC 4:2:0"
    default: return "HEVC"
    }
  }

  func format(_ m: FormatMessage) {
    let mem = m.parameterSets.map { d -> UnsafeMutablePointer<UInt8> in
      let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: p, count: d.count); return p
    }
    defer { mem.forEach { $0.deallocate() } }
    let ptrs = mem.map { UnsafePointer($0) }
    let sizes = m.parameterSets.map { $0.count }
    var fd: CMVideoFormatDescription?
    let st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: sizes,
                                                                 nalUnitHeaderLength: Int32(m.nalLengthSize), extensions: nil, formatDescriptionOut: &fd)
    guard st == noErr, let fd else { acuLog("bad format description: \(st)"); return }
    if let old = fmt, CMFormatDescriptionEqual(old, otherFormatDescription: fd), session != nil { return }
    if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
    var s: VTDecompressionSession?
    let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
    let cs = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: spec as CFDictionary,
                                          imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
    guard cs == noErr, let s else {
      acuLog("no hardware HEVC decoder for this profile; run the server with PROFILE=main")
      acuLog("decoder session create status \(cs)")
      exit(1)
    }
    fmt = fd; session = s
    setCodecText(Decoder.hevcText(m.parameterSets))
    acuLog("codec: hevc")
    acuLog("decoder: hardware HEVC session \(m.width)x\(m.height)")
    acuLog("format: \(codecText), \(m.width)x\(m.height) px, hardware decode")
    onFormat?(m.width, m.height)
  }

  // ProRes: the format description is built from codec + size alone (no parameter sets), the session is hardware and BGRA IOSurface like HEVC.
  func formatV2(_ m: FormatV2Message) {
    guard let codec = VideoCodec(rawValue: m.codec), codec.isProRes else {
      acuLog("format: unsupported codec \(String(m.codec, radix: 16)); no decoder started")
      return
    }
    var fd: CMVideoFormatDescription?
    let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: CMVideoCodecType(m.codec), width: Int32(m.width), height: Int32(m.height),
                                            extensions: nil, formatDescriptionOut: &fd)
    guard st == noErr, let fd else { acuLog("bad format description: \(st)"); return }
    if let old = fmt, CMFormatDescriptionEqual(old, otherFormatDescription: fd), session != nil { return }
    if let s = session { VTDecompressionSessionInvalidate(s); session = nil }
    var s: VTDecompressionSession?
    let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
    let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
    let cs = VTDecompressionSessionCreate(allocator: nil, formatDescription: fd, decoderSpecification: spec as CFDictionary,
                                          imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
    guard cs == noErr, let s else { acuLog("decoder session create status \(cs) (no hardware \(codec.label) decoder)"); exit(1) }
    fmt = fd; session = s
    setCodecText(codec == .prores4444 ? "ProRes 4444" : "ProRes 422 HQ")
    acuLog("codec: \(codec.label)")
    acuLog("decoder: hardware \(codec.label) session \(m.width)x\(m.height)")
    acuLog("format: \(codecText), \(m.width)x\(m.height) px, hardware decode")
    onFormat?(m.width, m.height)
  }

  func frame(_ f: FrameMessage) {
    guard let session, let fmt else { return }
    let n = f.data.count
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: nil, customBlockSource: nil,
                                             offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &block) == noErr, let block else { return }
    f.data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n) }
    index += 1
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: index, timescale: 1000), decodeTimeStamp: .invalid)
    var size = n
    var sb: CMSampleBuffer?
    guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 1,
                                    sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return }
    var out: CVPixelBuffer?
    let t0 = DispatchTime.now()
    let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
      if status == noErr { out = image }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
    guard st == noErr, let out else {
      // A broken chain fails every frame until the next keyframe (up to 60/s): one line per second with the count.
      failedFrames += 1
      let now = DispatchTime.now().uptimeNanoseconds
      if now &- failLogNs >= 1_000_000_000 { acuLog("decode failed status \(st), \(failedFrames) frames since the last line"); failedFrames = 0; failLogNs = now }
      return
    }
    if f.isKeyframe { noteKeyframe() }
    let age = (Double(wallClockNs()) - Double(f.captureNs)) / 1e6
    stats.decodedOne(ms: ms, ageMs: age)
    onFrame?(out)
  }
}

// Fixed host (`--host` or the settings Server field: one address, retried every second, no switching) or auto mode (no host): Bonjour browser runs and the bridge is polled on a 0.5 s tick for
// the whole process; Thunderbolt is preferred when the bridge is up and the service is seen on it, Wi-Fi (anything but the bridge) otherwise.
// A fixed-host `.waiting` is cancelled onto that same 1 s retry. It is not an auth hold. Bonjour `.waiting` is unchanged.
final class Link {
  let q = DispatchQueue(label: "acu.net")
  private(set) var host: String?, port: UInt16
  let bonjourType: String
  let stats: Stats
  let decoder: Decoder
  private var browser: NWBrowser?
  private var tick: DispatchSourceTimer?
  private var conn: NWConnection? {
    didSet {
      inputRoute.withLock {
        $0.connection &+= 1
        $0.paste = nil
        $0.locked = false
      }
      peerTextPaste = false
      peerScreen = .unlocked
    }
  }
  private let parser = MessageParser(maxMessageLength: MessageParser.clientMaxMessageLength)
  // Called on `q`; the receiver hops to the main thread.
  var onCursor: ((CursorMessage) -> Void)?
  var onCursorShape: ((CursorShapeMessage) -> Void)?
  var onInputState: ((InputStateMessage) -> Void)?
  var onServerInfo: ((String) -> Void)?
  var onConnected: (() -> Void)?  // main thread, once the connection is ready (send displaySize)
  var onDisplaySizeResult: ((DisplaySizeResultMessage) -> Void)?  // on q; the receiver hops to the main thread
  var onScreenLock: ((ScreenState) -> Void)?  // on q; one byte, a ScreenState; an unknown byte is ignored. The receiver hops to the main thread.
  // All below on `q`; read from main through `status()`.
  private var ready = false
  private var phase = "starting"
  private var started = false  // false until start(); Stop clears it so the status text does not become "not found"
  private var suspendReconnect = false
  private var life = 0  // bumped by start() and halt(); a scheduled retry from an older life does not run
  private var hinted = false
  // User-facing state, on `q`: read through `userPhase()`.
  private var denied = false, stopped = false
  private var stoppedReason = ""
  private var byeReason: String?  // set by `bye`, consumed by the following loss
  private var unreachable: (server: String, via: String?, cause: String)?
  private var lostAt: Date?  // when a ready connection was lost; cleared on the next .ready
  private var pinnedWaitAnnounced = false  // one pinned-host `link: … waiting …, retrying` per outage; cleared with lostAt
  private var failure: (server: String, via: String?, reason: String)?
  private var connStart = Date(), searchStart = Date()
  private var lastUserLog = ""
  // Pairing. The code the user just typed lives only here, bound to the serverId it was shown for, and is cleared after one proof.
  // The code step and the busy wait reconnect every 3 s; per-attempt connect and result lines stay quiet after the start line.
  // Generic rejected pauses that retry until Cancel, Stop or Start. A Thunderbolt browse result does not leave the pause.
  private var pendingCode: String?
  private var pendingCodeServer: UUID?
  private var authPaused = false
  private var pairingWait = false
  private let pairingRetry: TimeInterval = 3
  private var codeStale = false  // result 1 after a kind-1 proof: this server no longer has the secret
  private var codeStepActive = false  // first result 1 of this step until result 0, cancel, stop or start; a later result 1 is not a new entry
  private var testSubmissions = 0
  private enum AuthHold {
    case needsCode(server: String, serverID: String, otherID: String?, attemptsLeft: Int?, bound: UUID)
    case busy(server: String)
    case rejected(server: String, reason: String)
  }
  private var authHold: AuthHold?
  private var authClientId: UUID?
  private var authPriv: Curve25519.KeyAgreement.PrivateKey?
  private var authChallenge: AuthChallengeMessage?
  private var sentKind: UInt8 = 0
  private var sentUserCode = false
  private var memoryClientId: UUID?
  private var pairingService: String { ProcessInfo.processInfo.environment["ACU_TEST"] == "1" ? Pairing.clientServiceTest : Pairing.clientService }
  // Set once. A missing or malformed value is nil; the digits are never logged.
  private let testPairCode: String? = Link.honouredTestPairCode()

  private enum Kind { case thunderbolt, fallback, fixed }
  private var kind: Kind = .fixed
  private var results: [NWBrowser.Result] = []
  private var bridgeName: String?  // the local Thunderbolt Bridge while it is up with an active cable (activeThunderboltBridge, polled on the tick)
  private var bridgeSince = Date()
  private var bridgeWarned = false
  private var tbBlockedUntil = Date.distantPast
  private var nextAttempt = Date.distantPast
  private var settle: DispatchWorkItem?
  private var tbDeadline: DispatchWorkItem?
  private var connReason = ""
  private var liveName = "?", liveLabel = "none"  // interface of the live connection (resolved at .ready)
  private var liveServer = ""  // Bonjour service name, or the --host address
  private var lastLink = "none"  // "<label>/<iface>" of the last connection that was ready

  private let tbSettle = 1.0, tbReadyWithin = 3.0, fbReadyWithin = 4.0, tbRetryBlock = 30.0, bonjourWarnAfter = 10.0

  // Video over UDP, on `q`: the receiver of the live connection; `offered` = the server sent udpOffer, `transportLogged` = this connection's transport line is out.
  private(set) var transportUdp: Bool
  private var udpRx: UdpReceiver?
  private var offered = false, transportLogged = false
  private var progressBase: (seq: UInt32, ok: Int)?  // The previous udpProgress and the receiver's completed frames at that moment

  init(host: String?, port: UInt16, bonjourType: String = Acu.bonjourType, stats: Stats, decoder: Decoder, transportUdp: Bool = true) {
    self.host = host; self.port = port; self.bonjourType = bonjourType; self.stats = stats; self.decoder = decoder; self.transportUdp = transportUdp
  }

  private var stallWindow = UdpStallWindow()
  private var lastProgressNs: UInt64?  // monotonic time of the previous udpProgress, for the gap line
  private static let progressGapLog = 1.5  // the server sends one per second; beyond this a gap is worth a line

  private func stopUdp() { udpRx?.stop(); udpRx = nil; progressBase = nil; lastProgressNs = nil; stallWindow.reset() }

  // Public API for the toolbar, any thread. udp: the server re-offers (new token) and the normal hello follows; tcp: frames come over TCP from the next one.
  func requestTransport(udp: Bool) {
    q.async { [self] in
      guard ready, let c = conn else { acuLog("transport: request \(udp ? "udp" : "tcp") ignored (not connected)"); return }
      if udp {
        transportUdp = true
        c.send(content: wireMessage(.transportSwitch, Data([1])), completion: .contentProcessed { _ in })
        acuLog("transport: tcp -> udp requested")
      } else {
        let was = udpRx != nil
        stopUdp()
        c.send(content: wireMessage(.transportSwitch, Data([0])), completion: .contentProcessed { _ in })
        acuLog(was ? "transport: udp -> tcp (client request)" : "transport: tcp requested (already tcp)")
      }
    }
  }

  // Server's per-second progress (last UDP frame seq sent). The window rule is `UdpStallWindow`: UDP completing under 10% of what the server
  // sent, two windows running (one window when nothing completed out of >= 10 sent), is frozen while TCP lives, so go back to TCP.
  // Quiet on a healthy link: a line only for a bad window or a late progress message.
  private func handleProgress(_ payload: Data) {
    guard payload.count == 4, let rx = udpRx, rx.alive, let c = conn, ready else { progressBase = nil; lastProgressNs = nil; return }
    let nowNs = DispatchTime.now().uptimeNanoseconds
    if let last = lastProgressNs, Double(nowNs &- last) / 1e9 > Link.progressGapLog {
      acuLog(String(format: "udp progress: no progress message for %.1f s", Double(nowNs &- last) / 1e9))
    }
    lastProgressNs = nowNs
    let s = payload.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    let ok = rx.completed
    defer { progressBase = (s, ok) }
    guard let b = progressBase else { return }
    let sent = Int(s &- b.seq)
    guard sent < 1 << 30 else { stallWindow.reset(); return }
    let done = ok - b.ok
    switch stallWindow.window(sent: sent, completed: done) {
    case .good: return
    case .bad(let streak):
      acuLog("udp progress: sent \(sent), completed +\(done), bad window \(streak) of \(UdpStallWindow.badWindowsToSwitch)")
      return
    case .stalled:
      acuLog("udp progress: sent \(sent), completed +\(done), bad window \(stallWindow.badStreak) of \(UdpStallWindow.badWindowsToSwitch)")
    }
    acuLog("transport: udp -> tcp (udp stalled: server sent \(sent) frames, \(done) complete in the last progress window)")
    stopUdp()
    c.send(content: wireMessage(.transportSwitch, Data([2])), completion: .contentProcessed { _ in })
  }

  private func handleOffer(_ payload: Data, _ c: NWConnection) {
    offered = true
    stopUdp()
    guard transportUdp else { acuLog("transport: tcp (--transport tcp)"); return }
    guard let m = UdpOfferMessage(payload: payload), case .hostPort(let h, _)? = c.currentPath?.remoteEndpoint,
          let rx = UdpReceiver(host: "\(h)", port: m.port, ifName: liveName, token: m.token, stats: stats, decoder: decoder) else {
      acuLog("transport: tcp (no usable server address for udp)")
      return
    }
    udpRx = rx
    rx.onGiveUp = { [weak self, weak rx] in
      self?.q.async {  // the server may already be sending to us: tell it
        guard let self, let rx, self.udpRx === rx, let c = self.conn, self.ready else { return }
        self.udpRx = nil; self.progressBase = nil; self.lastProgressNs = nil; self.stallWindow.reset()
        c.send(content: wireMessage(.transportSwitch, Data([3])), completion: .contentProcessed { _ in })
      }
    }
    rx.onSilent = { [weak self, weak rx] secs in  // log only, never a switch
      self?.q.async {
        guard let self, let rx, self.ready, self.udpRx === rx else { return }
        let age = self.lastProgressNs.map { String(format: "%.1f", Double(DispatchTime.now().uptimeNanoseconds &- $0) / 1e9) } ?? "never"
        acuLog("udp progress: 0 datagrams for \(secs) s, last progress message \(age) s ago")
      }
    }
    rx.onEvicted = { [weak self, weak rx] in
      self?.q.async {
        guard let self, let rx, self.ready, self.udpRx === rx, let c = self.conn else { return }
        c.send(content: wireMessage(.transportSwitch, Data([4])), completion: .contentProcessed { _ in })
      }
    }
    rx.start()
  }

  // Log forwarding: lines are sent as .log messages; while unconnected they wait in a capped buffer. Never acuLog from here (sink recursion).
  private var pendingLog: [String] = []
  private var offlineDropped = 0  // lines dropped so the held backlog stays within Pairing.logBacklogCap
  private var logBacklogSent = false
  // Same gate as sendLog: a UI server has already accepted this client. Events before that are dropped, not queued.
  // The latest input-source id is kept and sent once the gate opens, and again after a reconnect (last id wins).
  private var wantedSource: Data?
  private var sentSource: Data?
  private var longSourceLogged = false
  // Promised pasteboard data can involve another process. Keep the read out of the tap callback and off q, while inputs keep arrival order.
  private let pasteReadQ = DispatchQueue(label: "acu.net.pasteboard", qos: .userInitiated)
  private var pasteRead: UUID?
  private var waitsForPaste = false
  private var deferredInput: [() -> Void] = []
  private struct InputRoute {
    var connection: UInt64 = 0
    var paste: UUID?
    var locked = false  // a paste-capable server says its session is locked or its display asleep (the reply's reason)
  }
  private let inputRoute = OSAllocatedUnfairLock(initialState: InputRoute())
  private var peerTextPaste = false
  private var peerScreen = ScreenState.unlocked
  var textPasteRoute: UUID? { inputRoute.withLock { $0.paste } }
  var textPasteLocked: Bool { inputRoute.withLock { $0.locked } }
  // Whether the mini takes pasted text on this connection, locked or not; nil until it has accepted the connection.
  var textPasteSupported: Bool? { q.sync { ready && logBacklogSent && byeReason == nil ? peerTextPaste : nil } }

  private func refreshTextPasteRoute() {
    let permitsPaste = peerTextPaste && peerScreen == .unlocked
    let locked = peerTextPaste && peerScreen != .unlocked
    inputRoute.withLock { route in
      route.locked = locked
      if !permitsPaste { route.paste = nil }
      else if route.paste == nil { route.paste = UUID() }
    }
  }

  let inputCounters = InputCounters()
  func sendInput(_ type: MessageType, _ payload: Data) {
    let connection = inputRoute.withLock { $0.connection }
    q.async { [self] in
      orderInput { [self] in
        if type == .inputSource { wantedSource = payload }
        writeInput(type, payload, connection: connection)
      }
    }
  }

  private func writeInput(_ type: MessageType, _ payload: Data, connection: UInt64) {
    let counted = type == .keyEvent || type == .pointerEvent || type == .scrollEvent
    guard ready, logBacklogSent, let c = conn, type == .inputSource || inputRoute.withLock({ $0.connection == connection }) else {
      if counted { inputCounters.dropped(guardState: "ready=\(ready) backlogSent=\(logBacklogSent) conn=\(conn == nil ? "nil" : "set")", kinds: DropKinds.of(type, payload)) }
      return
    }
    if type == .inputSource { deliverSource(on: c); return }
    if counted { inputCounters.sent(type, payload) }
    c.send(content: wireMessage(type, payload), completion: .contentProcessed { _ in })
  }

  func sendTextPaste(route: UUID, captureIsCurrent: @escaping () -> Bool) {
    q.async { [self] in
      guard captureIsCurrent(), textPasteRoute == route else { acuLog("input: paste skipped, capture or route changed before read"); return }
      guard pasteRead == nil else { acuLog("input: paste skipped, clipboard read in progress"); return }
      let request = UUID()
      pasteRead = request
      waitsForPaste = true
      q.asyncAfter(deadline: .now() + 0.2) { [weak self] in
        guard let self, self.pasteRead == request, self.waitsForPaste else { return }
        acuLog("input: paste skipped, clipboard read timed out")
        self.finishWaitingForPaste()
      }
      pasteReadQ.async { [self] in
        let result = captureIsCurrent() && textPasteRoute == route ? TextPasteCapture.read() : .drop("capture or route changed before read")
        q.async { [self] in
          pasteRead = nil
          guard waitsForPaste else { return }
          defer { finishWaitingForPaste() }
          guard captureIsCurrent(), ready, logBacklogSent, let c = conn, textPasteRoute == route else {
            acuLog("input: paste skipped, capture or connection changed after read")
            return
          }
          switch result {
          case .text(let paste, let transient):
            c.send(content: wireMessage(.textPaste, paste.payload()), completion: .contentProcessed { _ in })
            acuLog("input: paste text queued, bytes=\(paste.text.utf8.count) transient=\(transient)")
          case .drop(let reason):
            acuLog("input: paste skipped, marked clipboard unavailable (\(reason))")
          }
        }
      }
    }
  }

  // Text handed over the dictation socket: no pasteboard read. It takes its turn in input order, and it goes out only
  // if the gate is still open then.
  func sendDictatedText(_ message: TextPasteMessage, route: UUID, gate: DictationGate, captureIsCurrent: @escaping () -> Bool) {
    q.async { [self] in
      orderInput { [self] in
        let current = captureIsCurrent()
        let routed = ready && logBacklogSent && textPasteRoute == route
        if let refusal = DictationOutcome.recheckRefusal(captureCurrent: current, locked: textPasteLocked, routeAvailable: routed) {
          gate.refuse(refusal)
          return
        }
        guard let c = conn else { gate.refuse(.noRoute); return }
        guard gate.claimSend() else { return }
        c.send(content: wireMessage(.textPaste, message.payload()), completion: .contentProcessed { _ in })
        gate.sent()
        acuLog("input: dictation socket text queued, bytes=\(message.text.utf8.count)")
      }
    }
  }

  private func orderInput(_ write: @escaping () -> Void) {
    if waitsForPaste {
      if deferredInput.count < 128 { deferredInput.append(write); return }
      acuLog("input: paste skipped, input arrived before clipboard read")
      finishWaitingForPaste()
    }
    write()
  }

  private func finishWaitingForPaste() {
    waitsForPaste = false
    let writes = deferredInput
    deferredInput.removeAll()
    for write in writes { write() }
  }

  func clearInputSource() {
    q.async { [self] in orderInput { [self] in wantedSource = nil } }
  }
  // An id over 256 bytes is not a message. One line per connection, without the id.
  func noteLongInputSource() {
    q.async { [self] in
      guard !longSourceLogged else { return }
      longSourceLogged = true
      acuLog("input: source dropped, over 256 bytes")
    }
  }
  private func deliverSource(on c: NWConnection) {
    guard ready, logBacklogSent, conn === c, let payload = wantedSource, payload != sentSource else { return }
    sentSource = payload
    c.send(content: wireMessage(.inputSource, payload), completion: .contentProcessed { _ in })
  }

  func sendLog(_ line: String) {
    q.async { [self] in
      // Live lines wait with the backlog until the server has accepted this client.
      if ready, logBacklogSent, let c = conn { c.send(content: wireMessage(.log, Data(line.utf8)), completion: .contentProcessed { _ in }); return }
      if line.utf8.count > Pairing.logBacklogCap { offlineDropped += 1; return }
      pendingLog.append(line)
      self.trimBacklog()
    }
  }

  private func backlogBytes(_ lines: [String]) -> Int {
    guard !lines.isEmpty else { return 0 }
    return lines.reduce(0) { $0 + $1.utf8.count } + lines.count - 1
  }

  // The drop marker is not stored. Room for it is kept inside the cap, and the count is rewritten at flush.
  private func trimBacklog() {
    while true {
      let mark = offlineDropped > 0 ? "log: \(offlineDropped) earlier lines dropped while offline".utf8.count : 0
      let sep = (offlineDropped > 0 && !pendingLog.isEmpty) ? 1 : 0
      if backlogBytes(pendingLog) + mark + sep <= Pairing.logBacklogCap { return }
      guard !pendingLog.isEmpty else { return }
      pendingLog.removeFirst()
      offlineDropped += 1
    }
  }
  // Quit: the caller has just logged "client: quitting (...)", which sendLog queued on `q` ahead of this call. After the last byte is
  // sent a TCP FIN follows and the connection is cancelled; `done` runs once, after that or after `within` seconds. Reconnect logic is bypassed.
  func closeGracefully(within: Double, done: @escaping () -> Void) {
    q.async { [self] in
      var finished = false
      let finish = { if !finished { finished = true; done() } }
      tbDeadline?.cancel(); tbDeadline = nil
      settle?.cancel(); settle = nil
      browser?.cancel(); tick?.cancel()
      stopUdp()
      guard ready, let c = conn else { drop(); finish(); return }
      conn = nil; ready = false
      c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel(); finish() })
      q.asyncAfter(deadline: .now() + within) { c.cancel(); finish() }
    }
  }

  // Stream window visibility: remembered here and re-sent at every new connection's ready when hidden (the server assumes visible per connection).
  private var viewVisible = true
  func setViewVisible(_ v: Bool) {
    q.async { [self] in
      viewVisible = v
      if ready, let c = conn { c.send(content: wireMessage(.viewState, Data([v ? 1 : 0])), completion: .contentProcessed { _ in }) }
    }
  }
  // Hello only. The pre-connect backlog stays until the server has accepted this client.
  private func sendHello(_ c: NWConnection) {
    var hello = "client: host \(ProcessInfo.processInfo.hostName), \(acuBuildInfo(app: "AcuLux Client").displayString), macOS \(ProcessInfo.processInfo.operatingSystemVersionString), dropped \(offlineDropped) lines while unconnected"
    // Host stays the text before the first comma. ACU_TEST sends no codec token. The pairing code is not in this line.
    if ProcessInfo.processInfo.environment["ACU_TEST"] != "1" {
      let codec = UserDefaults.standard.string(forKey: ClientSettings.codecKey) ?? "auto"
      if codec == "hevc" || codec == "prores" || codec == "auto" { hello += ", codec \(codec)" }
    }
    c.send(content: wireMessage(.log, Data(hello.utf8)), completion: .contentProcessed { _ in })
  }

  // Once per connection: `authResult` 0, or the first message that is not an auth message (flag server).
  private func flushBacklog(_ c: NWConnection) {
    guard !logBacklogSent else { return }
    logBacklogSent = true
    var parts: [String] = []
    if offlineDropped > 0 { parts.append("log: \(offlineDropped) earlier lines dropped while offline") }
    parts.append(contentsOf: pendingLog)
    pendingLog = []
    offlineDropped = 0
    if !parts.isEmpty {
      let text = parts.joined(separator: "\n")
      c.send(content: wireMessage(.log, Data(text.utf8)), completion: .contentProcessed { _ in })
    }
    deliverSource(on: c)
  }

  private func releasesLogBacklog(_ type: MessageType) -> Bool {
    switch type {
    case .authHello, .authProof, .authChallenge, .authResult: return false
    default: return true
    }
  }

  // Right after the .log hello. A flag server never answers; the client then just proceeds.
  // Render and the UI self-test share the client's defaults with a real launch, so they do not create `clientId`.
  // `ACU_TEST=1` keeps its id in memory: that bundle id is `dev.acu-lux`, the same domain as the installed client.
  private func authHello(_ c: NWConnection) {
    let env = ProcessInfo.processInfo.environment
    let test = env["ACU_TEST"] == "1"
    let persist = env["ACU_UI_SELFTEST"] != "1" && env["ACU_UI_RENDER"] == nil && !test
    let id: UUID?
    if test {
      if memoryClientId == nil { memoryClientId = Pairing.randomUUID() }
      id = memoryClientId
    } else if persist {
      id = Pairing.ensureIdentity(defaults: .standard, key: Pairing.clientIdKey)
    } else {
      id = UserDefaults.standard.string(forKey: Pairing.clientIdKey).flatMap { UUID(uuidString: $0) }
    }
    guard let id else { acuLog("auth: no client id"); return }
    let priv = Curve25519.KeyAgreement.PrivateKey()
    authClientId = id
    authPriv = priv
    authChallenge = nil
    sentKind = 0
    sentUserCode = false
    let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    let msg = AuthHelloMessage(version: Pairing.version, clientId: id, clientEphemeral: priv.publicKey.rawRepresentation, name: Pairing.displayName(raw))
    c.send(content: wireMessage(.authHello, msg.payload()), completion: .contentProcessed { _ in })
  }

  // First match wins: a typed code bound to this serverId, then a stored secret, else none. The challenge's link byte is ignored.
  // A code bound to another serverId is dropped and does not become kind 3. The code and the MAC are not logged. A second challenge is ignored.
  private func handleChallenge(_ c: NWConnection, _ payload: Data) {
    guard let msg = AuthChallengeMessage(payload: payload) else { acuLog("auth: malformed challenge"); return }
    guard authChallenge == nil, let priv = authPriv, let clientId = authClientId else { acuLog("auth: malformed challenge"); return }
    authChallenge = msg
    let transcript = Pairing.transcript(serverId: msg.serverId, clientId: clientId, nonce: msg.nonce, serverEphemeral: msg.serverEphemeral, clientEphemeral: priv.publicKey.rawRepresentation)
    sentUserCode = false
    let proof: AuthProofMessage
    if let code = pendingCode, pendingCodeServer == msg.serverId {
      pendingCode = nil
      pendingCodeServer = nil
      sentKind = 3
      sentUserCode = true
      proof = AuthProofMessage(kind: 3, mac: Pairing.mac(key: Pairing.codeKey(code), transcript: transcript))
    } else {
      if pendingCode != nil { pendingCode = nil; pendingCodeServer = nil }
      if let secret = PairingKeychain.get(service: pairingService, account: msg.serverId.uuidString) {
        sentKind = 1
        proof = AuthProofMessage(kind: 1, mac: Pairing.mac(key: SymmetricKey(data: secret), transcript: transcript))
      } else {
        sentKind = 0
        proof = AuthProofMessage(kind: 0, mac: Data())
      }
    }
    c.send(content: wireMessage(.authProof, proof.payload()), completion: .contentProcessed { _ in })
  }

  // Result 0 stays on this connection. Result 1 and result 2 stay on the code step and retry every 3 s.
  // Result 4 value 1, result 3 and an unknown code pause until Cancel, Stop or Start. Any other result 4 is the busy wait (same retry).
  // True means the caller must stop reading. The server's reason string is not shown.
  private func handleResult(_ c: NWConnection, _ payload: Data) -> Bool {
    guard let msg = AuthResultMessage(payload: payload) else { acuLog("auth: malformed result"); return false }
    let name = liveServer
    switch msg.code {
    case AuthResultMessage.ok:
      if pairingWait { acuLog("auth: result 0") }
      pairingWait = false
      authPaused = false
      authHold = nil
      codeStale = false
      codeStepActive = false
      if msg.pairedNow { storePairedSecret() }
      flushBacklog(c)
      peerTextPaste = sentKind == 1 && msg.supportsTextPaste
      refreshTextPasteRoute()
      return false
    case AuthResultMessage.required:
      if sentKind == 1, let id = authChallenge?.serverId {
        codeStale = true
        if PairingKeychain.delete(service: pairingService, account: id.uuidString) {
          acuLog("auth: \(Pairing.fingerprint(id)) no longer knows this Mac, stale secret dropped")
        }
      }
      let onCode: Bool
      if case .needsCode = authHold { onCode = true } else { onCode = false }
      if !pairingWait || !onCode { acuLog("auth: result 1") }
      let entering = !codeStepActive
      var attempts: Int?
      if codeStepActive, case .needsCode(_, _, _, let left, _) = authHold { attempts = left }
      holdCode(name: name, attempts: attempts)
      lost(c, reason: "auth result \(msg.code)")
      if entering { submitTestCodeIfNeeded() }
      return true
    case AuthResultMessage.wrongCode:
      if !pairingWait { acuLog("auth: result 2") }
      holdCode(name: name, attempts: Int(msg.value))
      lost(c, reason: "auth result \(msg.code)")
      submitTestCodeIfNeeded()
      return true
    case AuthResultMessage.rejected where msg.value == 1:
      acuLog("auth: result 4 (declined)")
      endAuthWait(hold: .rejected(server: name, reason: "Pairing was cancelled on \(UserPhase.serverName(name))."))
      lost(c, reason: "auth result \(msg.code)")
      return true
    case AuthResultMessage.rejected:
      let wasBusy: Bool
      if case .busy = authHold { wasBusy = true } else { wasBusy = false }
      if !pairingWait || !wasBusy { acuLog("auth: result 4 value \(msg.value), retrying every 3 s") }
      pairingWait = true
      authPaused = false
      codeStepActive = false
      authHold = .busy(server: name)
      pendingCode = nil
      pendingCodeServer = nil
      lost(c, reason: "auth result \(msg.code)")
      return true
    default:
      acuLog("auth: result \(msg.code)")
      endAuthWait(hold: .rejected(server: name, reason: msg.reason))
      lost(c, reason: "auth result \(msg.code)")
      return true
    }
  }

  // Code step. `pairingWait` is set before `lost` so the 3 s retry is scheduled and the window does not flash to Connecting.
  private func holdCode(name: String, attempts: Int?) {
    let id = authChallenge.map { Pairing.fingerprint($0.serverId) } ?? ""
    let other = authChallenge.flatMap { otherFingerprint(name: name, serverId: $0.serverId) }
    let bound = authChallenge?.serverId ?? UUID()
    authHold = .needsCode(server: name, serverID: id, otherID: other, attemptsLeft: attempts, bound: bound)
    pairingWait = true
    authPaused = false
    codeStepActive = true
    pendingCode = nil
    pendingCodeServer = nil
  }

  // Generic rejected: no retry. `authPaused` is set before `lost`, which logs `auth: waiting for the user`.
  private func endAuthWait(hold: AuthHold) {
    pairingWait = false
    authPaused = true
    codeStepActive = false
    codeStale = false
    authHold = hold
    pendingCode = nil
    pendingCodeServer = nil
  }

  // On code-step entry and after each result 2, at most 4 times per process. `submitCode` bumps `life`, so the scheduled retry does not also fire.
  private func submitTestCodeIfNeeded() {
    guard let code = testPairCode, testSubmissions < 4 else { return }
    testSubmissions += 1
    acuLog("auth: test code submitted")
    submitCode(code)
  }

  // Called only when result 0 carries the paired flag, whatever kind this connection sent.
  // A derive or keychain failure is logged; the session still continues. `ACU_TEST=1` writes the test service and no `pairedServers`.
  private func storePairedSecret() {
    guard let priv = authPriv, let ch = authChallenge, let clientId = authClientId else { acuLog("auth: derive failed"); return }
    guard let secret = Pairing.derive(own: priv, peerPublic: ch.serverEphemeral, nonce: ch.nonce, serverId: ch.serverId, clientId: clientId) else {
      acuLog("auth: derive failed")
      return
    }
    let label = liveServer.isEmpty ? "acu-lux" : liveServer
    let existing = PairingKeychain.get(service: pairingService, account: ch.serverId.uuidString)
    guard PairingKeychain.set(service: pairingService, account: ch.serverId.uuidString, secret: secret, label: label) else { return }
    if existing != nil { acuLog("auth: secret replaced for \(Pairing.fingerprint(ch.serverId))") }
    acuLog("auth: paired with \(liveServer)")
    rememberPairedServer(id: ch.serverId, name: liveServer)
  }

  // serverId → Bonjour name. One name maps to one id: storing drops every other key with that name. Not a secret.
  private func rememberPairedServer(id: UUID, name: String) {
    guard ProcessInfo.processInfo.environment["ACU_TEST"] != "1", !name.isEmpty else { return }
    var dict = UserDefaults.standard.dictionary(forKey: Pairing.pairedServersKey) as? [String: String] ?? [:]
    for (k, v) in dict where v == name && k != id.uuidString { dict.removeValue(forKey: k) }
    dict[id.uuidString] = name
    UserDefaults.standard.set(dict, forKey: Pairing.pairedServersKey)
  }

  // Keychain accounts of this client's pairing service, named from `pairedServers`. No name → `Unknown server`.
  // `ACU_TEST=1` does not read `pairedServers`. Any thread; the menu reads this on open.
  func rememberedServers() -> [(id: UUID, name: String)] {
    let accounts = PairingKeychain.accounts(service: pairingService)
    let names: [String: String]
    if ProcessInfo.processInfo.environment["ACU_TEST"] == "1" {
      names = [:]
    } else {
      names = UserDefaults.standard.dictionary(forKey: Pairing.pairedServersKey) as? [String: String] ?? [:]
    }
    return accounts.compactMap { raw -> (id: UUID, name: String)? in
      guard let id = UUID(uuidString: raw) else { return nil }
      let stored = names[raw] ?? ""
      return (id, stored.isEmpty ? "Unknown server" : stored)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  // Drops the Keychain record and the `pairedServers` entry. True when this session's challenge is that server:
  // the caller then runs Stop. Not called from inside a path that waits on main.
  func forgetServer(_ id: UUID) -> Bool {
    q.sync {
      let streaming = started && authChallenge?.serverId == id
      if PairingKeychain.delete(service: pairingService, account: id.uuidString) {
        acuLog("auth: forgot server \(Pairing.fingerprint(id))")
      }
      if ProcessInfo.processInfo.environment["ACU_TEST"] != "1" {
        var dict = UserDefaults.standard.dictionary(forKey: Pairing.pairedServersKey) as? [String: String] ?? [:]
        if dict.removeValue(forKey: id.uuidString) != nil {
          UserDefaults.standard.set(dict, forKey: Pairing.pairedServersKey)
        }
      }
      return streaming
    }
  }

  // The id recorded for this Bonjour name, when it is not the server that just challenged.
  private func otherFingerprint(name: String, serverId: UUID) -> String? {
    guard !name.isEmpty, ProcessInfo.processInfo.environment["ACU_TEST"] != "1" else { return nil }
    guard let dict = UserDefaults.standard.dictionary(forKey: Pairing.pairedServersKey) as? [String: String] else { return nil }
    guard let key = dict.first(where: { $0.value == name })?.key, let recorded = UUID(uuidString: key), recorded != serverId else { return nil }
    return Pairing.fingerprint(recorded)
  }

  // `ACU_TEST_PAIR_CODE` on an `ACU_TEST=1` client whose bundle is not under /Applications. Otherwise nil, and one log line when the variable is set.
  private static func honouredTestPairCode() -> String? {
    let env = ProcessInfo.processInfo.environment
    guard let raw = env["ACU_TEST_PAIR_CODE"] else { return nil }
    guard Pairing.sixDigits(raw) != nil, env["ACU_TEST"] == "1", !Pairing.bundleUnderApplications() else {
      acuLog("auth: test pair code ignored")
      return nil
    }
    return raw
  }

  // Pair: one reconnect with the digits. The code is not logged.
  func submitCode(_ raw: String) {
    let digits = String(raw.filter(\.isNumber).prefix(6))
    guard digits.count == 6 else { return }
    q.async { [self] in
      let bound: UUID?
      if case .needsCode(_, _, _, _, let b) = authHold { bound = b } else { bound = authChallenge?.serverId }
      pendingCode = digits
      pendingCodeServer = bound
      authPaused = false
      pairingWait = false
      authHold = nil
      life += 1
      failure = nil
      denied = false
      stopped = false
      stoppedReason = ""
      byeReason = nil
      unreachable = nil
      lostAt = nil
      pinnedWaitAnnounced = false
      nextAttempt = .distantPast
      suspendReconnect = false
      drop()
      if host == nil {
        if browser == nil { startBody() } else { evaluate() }
      } else {
        startBody()
      }
    }
  }

  // `label` / `interface` / `server` describe the live connection (for the HUD); "none" / "?" / "" while not ready.
  // `transport`: "udp" while a UDP receiver is running (offer answered or being answered), "tcp" when connected without one, "-" when not connected.
  func status() -> (connected: Bool, text: String, label: String, interface: String, server: String, transport: String) {
    q.sync { (ready, phase, ready ? liveLabel : "none", ready ? liveName : "?", ready ? liveServer : "", !ready ? "-" : (udpRx?.alive == true ? "udp" : "tcp")) }
  }

  // What the user is told, any thread; one technical log line per change.
  // `.stopped` and `.unreachable` stay up while a retry is in flight (`conn != nil` would otherwise say "Connecting…").
  // A same-client bye does not retry: `nextAttempt` stays `.distantFuture` until `retry()`.
  // A denial or a never-ready failure still wins only when this link has not already been up.
  func userPhase() -> UserPhase {
    if !hasStarted() { return .searching }  // settings window is up; do not log a connection phase
    let p: UserPhase = q.sync {
      let now = Date()
      let viaName: String? = kind == .thunderbolt ? "Thunderbolt" : kind == .fallback ? "Wi-Fi" : nil
      if let hold = authHold {
        switch hold {
        case .needsCode(let server, let id, let other, let attempts, _):
          return .pairing(server: server, serverID: id, otherID: other, attemptsLeft: attempts, stale: codeStale)
        case .busy(let server):
          return .waitingToPair(server: server)
        case .rejected(let server, let reason):
          return .rejected(server: server, reason: reason)
        }
      }
      if ready { return .connected(server: liveServer, via: ClientStatusItem.linkShort(liveLabel).name) }
      if stopped { return .stopped(reason: stoppedReason) }
      if let u = unreachable {
        // Same 30 s as `tbRetryBlock`. False until `lostAt` is that old; `.ready` clears `lostAt`.
        let stalled = lostAt.map { now.timeIntervalSince($0) >= tbRetryBlock } ?? false
        return .unreachable(server: u.server, via: u.via, cause: u.cause, stalled: stalled)
      }
      if denied { return .denied }
      if let f = failure { return .noResponse(server: f.server, via: f.via, reason: f.reason) }
      if conn != nil {
        if now.timeIntervalSince(connStart) > 5 { return .noResponse(server: liveServer, via: viaName, reason: "no answer within 5 seconds") }
        return .connecting(server: liveServer, via: viaName)
      }
      if let r = results.first, host == nil, case .service(let n, _, _, _) = r.endpoint { return .connecting(server: n, via: nil) }
      return now.timeIntervalSince(searchStart) >= 10 ? .notFound : .searching
    }
    let logged: String
    switch p {
    case .pairing(let server, let id, _, let attempts, let stale): logged = "pairing \(server) \(id) attempts \(attempts.map(String.init) ?? "-") stale \(stale)"
    case .waitingToPair(let server): logged = "waiting \(server)"
    case .rejected(let server, let reason): logged = "rejected \(server) \(reason)"
    default: logged = "\(p)"
    }
    if logged != lastUserLog { lastUserLog = logged; acuLog("ui: status \(logged)") }
    return p
  }

  private func fail(_ k: Kind, _ e: NWError) {
    guard k != .thunderbolt else { return }  // the fallback follows at once; shown only if that fails too
    let reason: String
    switch e {
    case .posix(let c) where c == .ECONNREFUSED: reason = "the connection was refused"
    case .posix(let c) where c == .ETIMEDOUT: reason = "no answer within 5 seconds"
    case .posix(let c) where c == .EHOSTUNREACH || c == .ENETUNREACH: reason = "the Mac mini cannot be reached"
    default: reason = "the connection failed"
    }
    failure = (liveServer, k == .fallback ? "Wi-Fi" : nil, reason)
  }

  // The window's Connect button: forget every failure, search and connect again at once.
  func retry() {
    q.async { [self] in
      acuLog("ui: connect pressed")
      life += 1
      suspendReconnect = false
      drop()
      authPaused = false
      pairingWait = false
      authHold = nil
      codeStale = false
      codeStepActive = false
      pendingCode = nil
      pendingCodeServer = nil
      denied = false; stopped = false; stoppedReason = ""; byeReason = nil; unreachable = nil; failure = nil; hinted = false
      searchStart = Date(); nextAttempt = .distantPast; tbBlockedUntil = .distantPast
      results = []
      if host == nil { browser?.cancel(); browser = nil; tick?.cancel(); tick = nil; startBody() } else { startBody() }
    }
  }

  // Settings Start. Empty host is Bonjour. Must be queued before `start` so the next startBody sees it.
  func setEndpoint(host: String?, port: UInt16) {
    q.async { [self] in self.host = host; self.port = port }
  }

  // `udp` overrides the transport for this session (the settings window). Nil keeps the value from init.
  func start(transportUdp udp: Bool? = nil) {
    q.async { [self] in
      if let udp { transportUdp = udp }
      life += 1
      suspendReconnect = false
      authPaused = false
      pairingWait = false
      authHold = nil
      codeStale = false
      codeStepActive = false
      pendingCode = nil
      pendingCodeServer = nil
      // A user Start wants the picture; the previous window's hidden bit must not pause the new connection.
      viewVisible = true
      startBody()
    }
  }

  func hasStarted() -> Bool { q.sync { started } }

  func sendDisplaySize(_ payload: Data) {
    q.async { [self] in
      guard ready, let c = conn else { return }
      c.send(content: wireMessage(.displaySize, payload), completion: .contentProcessed { _ in })
    }
  }

  // Stop: cancel browse and the connection, do not reconnect. The caller has just logged "client: quitting (stop)",
  // which sendLog queued on `q` ahead of this call. The process stays up; `done` runs on the main queue.
  func halt(done: @escaping () -> Void) {
    q.async { [self] in
      life += 1
      suspendReconnect = true
      started = false
      authPaused = false
      pairingWait = false
      authHold = nil
      codeStale = false
      codeStepActive = false
      pendingCode = nil
      pendingCodeServer = nil
      nextAttempt = .distantPast
      var finished = false
      let finish = { if !finished { finished = true; DispatchQueue.main.async(execute: done) } }
      tbDeadline?.cancel(); tbDeadline = nil
      settle?.cancel(); settle = nil
      browser?.cancel(); browser = nil
      tick?.cancel(); tick = nil
      stopUdp()
      phase = "stopped by user"
      denied = false; failure = nil; stopped = false; stoppedReason = ""; byeReason = nil; unreachable = nil; lostAt = nil; pinnedWaitAnnounced = false
      guard ready, let c = conn else { drop(); finish(); return }
      conn = nil; ready = false
      c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel(); finish() })
      q.asyncAfter(deadline: .now() + 0.3) { c.cancel(); finish() }
    }
  }

  private func startBody() {
    guard !suspendReconnect else { return }
    started = true
    nextAttempt = .distantPast
    if let host {
      if conn != nil { return }
      kind = .fixed
      connect(NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!), via: nil, prohibit: nil, reason: "--host")
    } else if browser == nil {
      startAuto()
    }
  }

  // macOS 15+ Local Network privacy: a denied terminal app shows up as DNS PolicyDenied (-65570) on browse
  // and as EHOSTUNREACH / ENETUNREACH / EPERM on a LAN connect, with no dialog after the first refusal.
  private func hintIfDenied(_ e: NWError) {
    var isDenied = false
    switch e {
    case .dns(let c): isDenied = c == -65570
    case .posix(let c): isDenied = c == .EHOSTUNREACH || c == .ENETUNREACH || c == .EPERM
    default: break
    }
    guard isDenied else { return }
    denied = true
    guard !hinted else { return }
    hinted = true
    acuLog("hint: macOS is probably blocking Local Network access for this terminal app (\(e)). System Settings > Privacy & Security > Local Network: enable the terminal (iTerm / Terminal), quit and reopen it, run the client again. Check from the same terminal: ping <mini IP>.")
  }

  // MARK: auto mode

  private func startAuto() {
    // A client with no server anywhere and only a bare status reads as "broken".
    phase = "browsing for \(bonjourType), 0 result(s)"
    searchStart = Date()
    let b = NWBrowser(for: .bonjour(type: bonjourType, domain: nil), using: .tcp)
    b.browseResultsChangedHandler = { [weak self] results, _ in
      guard let self else { return }
      self.results = Array(results)
      for r in results { acuLog("bonjour: \(r.endpoint) on [\(r.interfaces.map { "\($0.name) (\(classifyInterface(name: $0.name, type: $0.type)))" }.joined(separator: ", "))]") }
      if self.conn == nil { self.phase = "browsing for \(bonjourType), \(results.count) result(s)" }
      self.evaluate()
    }
    b.stateUpdateHandler = { [weak self] st in
      acuLog("browser state: \(st)")
      guard let self, self.conn == nil else { return }
      switch st {
      case .waiting(let e), .failed(let e): self.phase = "browser \(st)"; self.hintIfDenied(e)
      default: break
      }
    }
    b.start(queue: q)
    browser = b
    acuLog("browsing for \(bonjourType) (macOS may ask for Local Network access on first use)")

    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now() + 0.5, repeating: 0.5)
    t.setEventHandler { [weak self] in self?.evaluate() }
    t.resume()
    tick = t
  }

  private func pollBridge() {
    let now = activeThunderboltBridge()
    guard now != bridgeName else { return }
    if let now { acuLog("path: thunderbolt interface \(now) available"); bridgeSince = Date() }
    else { acuLog("path: thunderbolt interface \(bridgeName ?? "?") gone"); bridgeWarned = false }
    bridgeName = now
  }

  // The NWInterface of the bridge, from what Bonjour reported (NWPathMonitor does not list it).
  private func bridgeInterface() -> NWInterface? {
    guard let n = bridgeName else { return nil }
    for r in results { if let i = r.interfaces.first(where: { $0.name == n }) { return i } }
    return nil
  }

  private func seenOnBridge(_ r: NWBrowser.Result) -> Bool {
    guard let b = bridgeName else { return false }
    return r.interfaces.contains { $0.name == b }
  }

  // The one decision point (auto mode), on `q`: browser results, connection events and a 0.5 s tick all land here.
  private func evaluate() {
    guard !suspendReconnect, host == nil else { return }
    if authPaused {
      pollBridge()
      return
    }
    pollBridge()
    let now = Date()
    if let b = bridgeName, !bridgeWarned, now.timeIntervalSince(bridgeSince) > bonjourWarnAfter, !results.contains(where: seenOnBridge) {
      bridgeWarned = true
      acuLog("bonjour: service not seen on \(b); Thunderbolt not used (HOST=<mini bridge IP> forces it)")
    }
    let fbTarget = results.first { r in r.interfaces.contains { !isThunderboltInterface($0) } }
    // A recent Thunderbolt failure blocks it for 30 s, unless the service is seen nowhere else.
    let tbTarget = bridgeName != nil && (now >= tbBlockedUntil || fbTarget == nil) ? results.first(where: seenOnBridge) : nil

    guard conn != nil else {
      guard now >= nextAttempt else { return }
      if let r = tbTarget, let b = bridgeInterface() { kind = .thunderbolt; connect(r.endpoint, via: b, prohibit: nil, reason: "bridge available and service seen on it") }
      else if let r = fbTarget { kind = .fallback; connect(r.endpoint, via: nil, prohibit: bridgeInterface(), reason: bridgeName == nil ? "no bridge" : "service not seen on the bridge") }
      return
    }
    switch kind {
    case .thunderbolt:
      if bridgeName == nil { fallbackNow("bridge gone (interface down or no cable)") }
    case .fallback:
      if tbTarget != nil {
        if settle == nil {
          let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settle = nil
            guard self.kind == .fallback, self.conn != nil, let r = self.results.first(where: self.seenOnBridge), let b = self.bridgeInterface() else { return }
            self.drop()
            self.kind = .thunderbolt
            self.connect(r.endpoint, via: b, prohibit: nil, reason: "cable back: bridge available and service seen on it")
          }
          settle = w
          q.asyncAfter(deadline: .now() + tbSettle, execute: w)
        }
      } else { settle?.cancel(); settle = nil }
    case .fixed: break
    }
  }

  // Cancel the live connection without going through `lost` (conn is cleared first, so its .cancelled event is ignored).
  // `lostCause` set: a ready connection counts as unreachable. Callers that drop on purpose (retry, cable-back switch) pass nil.
  private func drop(lostCause: String? = nil) {
    tbDeadline?.cancel(); tbDeadline = nil
    settle?.cancel(); settle = nil
    stopUdp()
    guard let c = conn else { return }
    let wasReady = ready
    conn = nil; ready = false
    c.cancel()
    if wasReady, let lostCause { markLost(cause: lostCause) }
  }

  private func fallbackNow(_ reason: String) {
    drop(lostCause: causeWords(reason, error: nil))
    nextAttempt = .distantPast
    guard let r = results.first(where: { r in r.interfaces.contains { !isThunderboltInterface($0) } }) else {
      acuLog("link: \(lastLink) -> none, reason: \(reason); no non-Thunderbolt service seen")
      phase = "thunderbolt lost (\(reason)); waiting for the service on another interface"
      if failure == nil { failure = (liveServer, "Thunderbolt", "it did not answer") }
      return
    }
    kind = .fallback
    connect(r.endpoint, via: nil, prohibit: bridgeInterface(), reason: reason)
  }

  // MARK: connection

  private func connect(_ ep: NWEndpoint, via: NWInterface?, prohibit: NWInterface?, reason: String) {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true; tcp.keepaliveIdle = 2; tcp.keepaliveInterval = 1; tcp.keepaliveCount = 3
    tcp.connectionTimeout = 3
    let params = NWParameters(tls: nil, tcp: tcp)
    if let via { params.requiredInterface = via }
    if let prohibit { params.prohibitedInterfaces = [prohibit] }
    let c = NWConnection(to: ep, using: params)
    conn = c
    connStart = Date()
    connReason = reason
    if case .service(let name, _, _, _) = ep { liveServer = name } else { liveServer = host ?? "\(ep)" }
    let kindNow = kind
    phase = "connecting to \(ep)"
    parser.reset()
    logBacklogSent = false
    sentSource = nil
    longSourceLogged = false
    stopUdp(); offered = false; transportLogged = false
    if !pairingWait && !pinnedWaitAnnounced { acuLog("link: connecting to \(ep) (\(kind)\(via.map { " via \($0.name)" } ?? "")), reason: \(reason)") }  // pinned outage: one line; pairing wait: none after the start line
    if kindNow == .thunderbolt {
      let w = DispatchWorkItem { [weak self, weak c] in
        guard let self, let c, self.conn === c, !self.ready else { return }
        self.tbBlockedUntil = Date().addingTimeInterval(self.tbRetryBlock)
        acuLog("link: thunderbolt connection not ready within \(Int(self.tbReadyWithin)) s; back to fallback, no Thunderbolt retry for \(Int(self.tbRetryBlock)) s")
        self.fallbackNow("thunderbolt not ready in \(Int(self.tbReadyWithin)) s")
      }
      tbDeadline = w
      q.asyncAfter(deadline: .now() + tbReadyWithin, execute: w)
    } else if kindNow == .fallback, host == nil, !pairingWait {
      // A fallback connection stuck in neither ready, failed nor waiting is dropped and retried from the current Bonjour results.
      let w = DispatchWorkItem { [weak self, weak c] in
        guard let self, let c, self.conn === c, !self.ready else { return }
        let path = c.currentPath == nil ? "none" : { let p = describePath(c.currentPath); return "\(p.label)/\(p.name)" }()
        acuLog("link: fallback connection not ready within \(Int(self.fbReadyWithin)) s (state \(c.state), path \(path)); retrying from current Bonjour results")
        self.drop()
        self.nextAttempt = .distantPast
        self.evaluate()
      }
      tbDeadline = w
      q.asyncAfter(deadline: .now() + fbReadyWithin, execute: w)
    }
    c.stateUpdateHandler = { [weak self, weak c] st in
      guard let self, let c, self.conn === c else { return }
      switch st {
      case .ready:
        self.tbDeadline?.cancel(); self.tbDeadline = nil
        let p = describePath(c.currentPath)
        let from = self.lastLink
        self.liveName = p.name; self.liveLabel = p.label
        self.lastLink = "\(p.label)/\(p.name)"
        if let t = self.lostAt {
          let n = max(0, Int(Date().timeIntervalSince(t).rounded()))
          if !self.pairingWait { acuLog("link: reconnected after \(n) s (\(ClientStatusItem.linkShort(p.label).name))") }
        }
        self.lostAt = nil
        self.pinnedWaitAnnounced = false
        self.ready = true
        self.denied = false; self.failure = nil; self.stopped = false; self.stoppedReason = ""; self.byeReason = nil; self.unreachable = nil
        if !self.pairingWait {
          acuLog("connected to \(ep), local interface \(p.name) (\(p.label))")
          acuLog("link: \(from) -> \(self.lastLink), reason: \(self.connReason)")
        }
        self.sendHello(c); self.authHello(c); self.receive(c)
        if !self.viewVisible { c.send(content: wireMessage(.viewState, Data([0])), completion: .contentProcessed { _ in }) }
        let connected = self.onConnected
        DispatchQueue.main.async { connected?() }
      case .failed(let e):
        if !self.pairingWait { acuLog("connection to \(ep) failed: \(e)") }
        self.phase = "connection to \(ep) failed: \(e)"; self.hintIfDenied(e); self.fail(kindNow, e)
        self.lost(c, reason: "\(kindNow) connection failed: \(e)", error: e)
      case .cancelled: self.lost(c, reason: "cancelled")
      case .waiting(let e):
        if self.pairingWait {
          // Result 4 owns the retry (3 s). A pinned-host .waiting must not take the 1 s path or log again.
          self.phase = "connecting to \(ep), waiting: \(e)"; self.hintIfDenied(e); self.fail(kindNow, e)
          self.lost(c, reason: "waiting: \(e)", error: e)
        } else if self.host != nil, !self.authPaused {
          self.phase = "connecting to \(ep), waiting: \(e)"; self.hintIfDenied(e); self.fail(kindNow, e)
          self.pinnedHostWaiting(c, ep: ep, error: e)
        } else {
          acuLog("waiting: \(e)"); self.phase = "connecting to \(ep), waiting: \(e)"; self.hintIfDenied(e); self.fail(kindNow, e)
          if kindNow == .thunderbolt, self.host == nil { self.tbFailed("thunderbolt connection waiting: \(e)") }
        }
      default: break
      }
    }
    c.viabilityUpdateHandler = { [weak self, weak c] viable in
      guard let self, let c, self.conn === c, !viable else { return }
      acuLog("link: connection not viable (\(kindNow))")
      if kindNow == .thunderbolt, self.host == nil, self.ready { self.tbFailed("thunderbolt connection not viable") }
    }
    c.start(queue: q)
  }

  // Thunderbolt connection broke (or never came up): never retried for 30 s when it did not get ready; fallback at once.
  private func tbFailed(_ reason: String) {
    if !ready { tbBlockedUntil = Date().addingTimeInterval(tbRetryBlock); acuLog("link: no Thunderbolt retry for \(Int(tbRetryBlock)) s") }
    fallbackNow(reason)
  }

  // Result 4: one attempt at a time, at least 3 s after the previous one ended. Fixed host reconnects through startBody;
  // auto mode waits on the evaluate tick. A Pair or Cancel bumps `life` or clears `pairingWait`, so this does not also fire.
  private func schedulePairingRetry() {
    let life = self.life
    if host != nil {
      q.asyncAfter(deadline: .now() + pairingRetry) { [self] in
        guard life == self.life, !suspendReconnect, pairingWait, conn == nil else { return }
        startBody()
      }
    } else {
      nextAttempt = Date().addingTimeInterval(pairingRetry)
    }
  }

  // Words for `.unreachable` and the `link: unreachable` line. The technical `reason` stays in the existing disconnect line.
  private func causeWords(_ reason: String, error: NWError?) -> String {
    if let error {
      switch error {
      case .posix(let c) where c == .ETIMEDOUT: return "it timed out"
      case .posix(let c) where c == .ECONNREFUSED: return "the connection was refused"
      case .posix(let c) where c == .ECONNRESET: return "the connection was reset"
      case .posix(let c) where c == .EHOSTUNREACH || c == .ENETUNREACH || c == .EHOSTDOWN: return "the Mac mini cannot be reached"
      case .posix(let c) where c == .EPIPE || c == .ENOTCONN: return "the connection closed"
      default: break
      }
    }
    let r = reason.lowercased()
    if r.contains("bridge") || r.contains("cable") || r.contains("not viable") { return "the Thunderbolt link dropped" }
    if r.contains("timed out") || r.contains("timeout") { return "it timed out" }
    if reason == "closed by the server" || r.contains("eof") { return "the connection closed" }
    if reason == "cancelled" { return "the connection was cancelled" }
    return "the connection failed"
  }

  // A ready connection ended. `bye` → `.stopped`; anything else → `.unreachable`. One `link: unreachable` line per outage.
  private func markLost(cause: String) {
    let first = lostAt == nil
    if lostAt == nil { lostAt = Date() }
    if let bye = byeReason {
      stopped = true
      stoppedReason = bye
      unreachable = nil
    } else {
      stopped = false
      let via: String? = liveLabel.isEmpty || liveLabel == "none" ? nil : ClientStatusItem.linkShort(liveLabel).name
      unreachable = (liveServer, via, cause)
      if first { acuLog("link: unreachable (\(cause)), last frame kept, reconnecting") }
    }
    byeReason = nil
  }

  // Network.framework leaves `.waiting` (ECONNREFUSED) until cancel: a listener that appears later does not make it `.ready`.
  // One line per outage. The retry is `lost`'s 1 s path, so `lostAt` and `link: reconnected after` stay as they are. Not an auth hold.
  private func pinnedHostWaiting(_ c: NWConnection, ep: NWEndpoint, error: NWError) {
    guard host != nil, !authPaused else { return }
    if !pinnedWaitAnnounced {
      pinnedWaitAnnounced = true
      acuLog("link: \(ep) waiting (\(error)), retrying")
    }
    lost(c, reason: "waiting: \(error)", error: error, announce: false)
  }

  // `announce` is false for a pinned-host `.waiting` retry: that outage already logged once, and a retry adds no disconnect line.
  private func lost(_ c: NWConnection, reason: String, error: NWError? = nil, announce: Bool = true) {
    guard conn === c else { return }
    tbDeadline?.cancel(); tbDeadline = nil
    let wasTb = kind == .thunderbolt, wasReady = ready
    ready = false
    conn = nil
    stopUdp()
    c.cancel()
    if authPaused {
      acuLog("auth: waiting for the user")
      return
    }
    if pairingWait {
      schedulePairingRetry()
      return
    }
    if wasReady { markLost(cause: causeWords(reason, error: error)) }
    // `evaluate` connects while `nextAttempt` is `.distantPast`. Park it; `retry()` clears it. Not `suspendReconnect` (that is Stop).
    if wasReady, stoppedReason == byeReplacedBySameClient {
      settle?.cancel(); settle = nil
      nextAttempt = .distantFuture
      acuLog("link: replaced by this Mac, not retrying")
      return
    }
    if host != nil {
      if announce { acuLog("disconnected, keeping the last frame; retrying in 1 s") }
      let life = self.life
      q.asyncAfter(deadline: .now() + 1) { [self] in
        guard life == self.life, !suspendReconnect else { return }
        startBody()
      }
      return
    }
    if wasTb {
      if !wasReady { tbBlockedUntil = Date().addingTimeInterval(tbRetryBlock) }
      acuLog("disconnected (\(reason)), keeping the last frame; switching to the fallback at once")
      fallbackNow(reason)
    } else {
      acuLog("disconnected (\(reason)), keeping the last frame; retrying in 1 s")
      nextAttempt = Date().addingTimeInterval(1)
    }
  }

  private func receive(_ c: NWConnection) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
      guard let self, self.conn === c else { return }
      if let data, !data.isEmpty {
        self.parser.append(data)
        var stop = false
        while let (type, payload) = self.parser.next() {
          if self.releasesLogBacklog(type) { self.flushBacklog(c) }
          switch type {
          case .format:
            if let m = FormatMessage(payload: payload) { self.decoder.queue.async { self.decoder.format(m) } }
          case .formatV2:
            if let m = FormatV2Message(payload: payload) { self.decoder.queue.async { self.decoder.formatV2(m) } }
          case .log, .viewState: break  // client -> server only
          case .serverInfo:
            if let s = String(data: payload, encoding: .utf8) { onServerInfo?(s) }
          case .cursor:
            if let m = CursorMessage(payload: payload) { onCursor?(m) }
          case .inputState:
            if let m = InputStateMessage(payload: payload) { onInputState?(m) }
          case .cursorShape:
            if let m = CursorShapeMessage(payload: payload) { onCursorShape?(m) }
          case .udpOffer: self.handleOffer(payload, c)
          case .udpProgress: self.handleProgress(payload)
          case .transportSwitch, .displaySize: break  // client -> server only
          case .displaySizeResult:
            if let m = DisplaySizeResultMessage(payload: payload) { onDisplaySizeResult?(m) }
          case .authHello, .authProof: break  // client -> server only
          case .keyEvent, .pointerEvent, .scrollEvent, .inputSource, .systemAction, .textPaste: break  // client -> server only
          case .authChallenge: self.handleChallenge(c, payload)
          case .authResult: if self.handleResult(c, payload) { stop = true }
          case .bye:
            let reason = String(data: payload, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "server stopped"
            self.byeReason = reason
            peerTextPaste = false
            refreshTextPasteRoute()
            acuLog("link: server said bye (\(reason))")
          case .screenLock:
            guard payload.count == 1, let b = payload.first, let state = ScreenState(rawValue: b) else { break }
            peerScreen = state
            refreshTextPasteRoute()
            onScreenLock?(state)
          case .frame:
            if !self.offered, !self.transportLogged { self.transportLogged = true; acuLog(self.transportUdp ? "transport: tcp (no udp offer from the server)" : "transport: tcp (--transport tcp)") }
            if let f = FrameMessage(payload: payload) {
              self.stats.received(bytes: payload.count + 5, key: f.isKeyframe)
              self.decoder.queue.async { self.decoder.frame(f) }
            }
          }
          if stop { break }
        }
        if self.parser.malformed {
          acuLog("link: malformed message")
          self.lost(c, reason: "malformed message")
          return
        }
        if self.parser.overflow {
          acuLog("link: message too large (\(self.parser.overflowLength) bytes)")
          self.lost(c, reason: "message too large (\(self.parser.overflowLength) bytes)")
          return
        }
      }
      guard self.conn === c else { return }
      if done || err != nil { self.lost(c, reason: err.map { "\($0)" } ?? "closed by the server", error: err); return }
      self.receive(c)
    }
  }
}
