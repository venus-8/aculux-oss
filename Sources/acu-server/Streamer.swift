import AcuShared
import AppKit
import CoreMedia
import CryptoKit
import Foundation
import IOKit.pwr_mgt
import Network
import VideoToolbox

// Copy rule: the caller releases. `CGSSessionScreenIsLocked` is a CFBoolean in this dictionary, not a function.
@_silgen_name("CGSSessionCopyCurrentSessionProperties")
private func CGSSessionCopyCurrentSessionProperties() -> Unmanaged<CFDictionary>?

// Everything below runs on `q` (one serial queue): newest-frame-wins is decided BEFORE the encoder,
// so a dropped frame never breaks the P-frame chain. Up to `maxInFlight` frames are between submit and send-complete at once:
// the hardware encoder is a pipeline (bench: one frame alone takes ~25 ms, but two in flight give ~17 ms/frame
// throughput; a third only adds queueing latency).
enum CodecChoice { case auto, forced(VideoCodec) }

final class Streamer {
  let q = DispatchQueue(label: "acu.streamer")
  var width: Int, height: Int  // set to the measured capture pixels before setupEncoder()
  let fps: Int, profile444: Bool, port: UInt16
  // ProRes (Thunderbolt mode): every frame is a sync frame (intra-only), so no keyframe gate, forced keyframe or keep-warm; frames are ~10 MB.
  // The encoder slot is released only by the codec owner's send. A slow extra client skips, it does not queue unbounded frames and it does not lower everyone else's fps.
  // Per connection (--codec auto): ProRes when the connection arrived over the Thunderbolt Bridge, else HEVC. The codec owner is the first client, then the handover target. Changes only on `q`.
  private(set) var codec: VideoCodec
  private(set) var choice: CodecChoice
  let proresFlavor: VideoCodec
  let bitrate = 40_000_000
  // Adaptive depth: the hardware encoder drops into a slow state (~117 ms per frame, GPU ~20 %) after an idle stretch, and with 2
  // frames in flight throughput is then 2/117 ms = 17 fps and never leaves it. Bench (motion scenario): depth 3 or 4 leaves the
  // slow state within ~7-9 s, depth 2 does not within 20 s. So: depth 2 normally, depth 3 for `boostSeconds` when the vt latency of a whole second
  // exceeds `slowVtMs`, then back to 2 (re-boosted if still slow).
  let baseInFlight = 2, boostInFlight = 3, slowVtMs = 70.0, boostSeconds = 15
  private(set) var maxInFlight = 2
  private var boostLeft = 0
  // Keep-warm: the slow state comes with sparse work (isolated typing frames 75-78 ms, 117 ms after an idle gap). Bench: re-submitting the
  // last buffer at 30 fps while no new frame arrives keeps real frames at ~35-40 ms and no slow state after idle; 60 fps costs motion fps
  // (44 instead of 59); MaximizePowerEfficiency=false changes nothing (its default is already off). Duplicates are normal P-frames (the chain stays
  // intact) at ~25-30 KB each, ~7 Mbit/s while idle; only sent while a client is connected and has its keyframe.
  let warmIntervalMs = 33
  private var lastSubmitNs: UInt64 = 0
  private var cWarm = 0
  private var warmTimer: DispatchSourceTimer?

  private var session: VTCompressionSession?

  private var last: (CVPixelBuffer, UInt64)?
  private var pending: (CVPixelBuffer, UInt64)?
  private var inFlight = 0  // frames submitted and not yet released by the codec owner's send, <= maxInFlight
  private var gen = 0  // bumped when the first client connects, when the last disconnects, and when a handover changes codec: a frame submitted under an older gen is dropped when it comes back
  private var sendEpoch = 0  // bumped with that codec change so an extra client's late TCP completion does not drain the new `tcpInFlight`
  private var needKey = false
  // One forced HEVC keyframe at a time for lagging extra clients, at most once per second. 0 = none yet.
  private var lagKeyframeNs: UInt64 = 0
  private var lagKeyframePending = false  // a request the gate held; its one timer is armed
  // TCP frame payloads an extra client may have queued. The codec owner is not capped: their send is `inFlight`.
  private let extraInFlightBound = 2
  // Paused only when every live client is hidden. `last` keeps updating so a resume sends the current picture.
  // Nothing is encoded while paused, so the HEVC reference chain stays intact on resume.
  private var videoPaused = false
  private var lastPTSms: Int64 = 0

  private var listener: NWListener?
  // Up to 4 live clients. The codec owner (`offeredUdp`) chooses the codec and releases `inFlight`; later clients get the same bytes with their own TCP bound.
  private struct LiveClient {
    let conn: NWConnection
    var info: ClientInfo
    var hello: String? = nil  // promote-time hello, so a handover can run `clientCodec`
    var gotKey = false
    var quitReason: String?
    var offeredUdp = false  // codec owner: `offerUdp` / `transportSwitch` / `udpProgress` target, and the send that releases `inFlight`
    var visible = true  // Assumed visible at promote; `viewState` updates it
    var tcpInFlight = 0  // TCP frame sends queued for this extra client and not yet `contentProcessed`
    var skipping = false  // true while frames are being dropped for this client; logged once per episode
    var skippedEpisode = 0
    var skippedSec = 0  // frames not sent this stats second
    var clientId: UUID?  // set when auth succeeds; Forget and lastSeen key on it
    var inputAccepted = false  // True only after sendOk has sent authResult 0
    var proofKind: UInt8 = 0  // 1 only when this connection's authProof was a valid stored secret
    var inputDropLogged = false
    var inputCaptureLogged = false
    var inputBadKey = false, inputBadPointer = false, inputBadScroll = false, inputBadSource = false, inputBadAction = false
    var inputSecretLogged = false
    var inputPrompted = false, inputHold = false, inputInjectFailed = false
    var inputScrollPhaseLogged = false
    var inputSourceFailedID: String?
    var inputSourceID: String?
    var held = HeldInput()  // posted and not yet released
  }
  private var clients: [LiveClient] = []
  private let maxClients = 4
  // What the later UI reads (on `q`): the connected client, its path and the codec in use.
  struct ClientInfo { var endpoint: String, interface: String, label: String, codec: VideoCodec, reason: String, build: String, host: String? = nil }
  // One remembered Mac for the server window. `pairedAt` nil: the Keychain record predates this metadata.
  struct RememberedMac: Equatable {
    var id: String
    var name: String
    var connected: Bool
    var pairedAt: Date?
    var lastSeen: Date?
  }
  // One second of state for the status item, built on `q` and delivered on the main thread (never `q.sync` from main).
  // `client` is the first connected client (the window). `clients` is every connected client (the menu bar).
  // `pairingEpoch` increments when a code is shown or replaced, so the window comes forward once per code.
  struct Snapshot { var client: ClientInfo?; var clients: [ClientInfo] = []; var width: Int, height: Int, encFps: Int, mbit: Double, encMs: Double, paused: Bool, udpActive: Bool, pairingCode: String? = nil, pairingClient: String? = nil, pairingNewCode: Bool = false, pairingEpoch: Int = 0, requirePairingCode: Bool = false, remembered: [RememberedMac] = [] }
  var onSnapshot: ((Snapshot) -> Void)?  // set before startStats()
  private var connReady = false
  // UI server only. Flag launches leave this false and promote on the first message.
  var requireAuth = false
  var requirePairingCode = false
  var serverId: UUID?
  var pairingService = Pairing.serverService
  var persistPairedClients = true  // false for the UI self-test: the defaults domain is the user's
  // Cursor hooks, called on `q`.
  var onClientReady: (() -> Void)?
  var onClientGone: (() -> Void)?
  var onFatal: ((String) -> Void)?  // UI launch: the listener died; the controller stops the server instead of the process exiting
  // UI server applies displaySize; a flag server logs once and drops it. Set before listen().
  var acceptDisplaySize = false
  var inputDisplayID: UInt32 = 0  // CGDirectDisplayID of the CGVirtualDisplay; written once on the main thread before listen, read on q
  var onDisplaySize: ((DisplaySizeMessage, String?, NWConnection) -> Void)?  // main thread. Nil reason: apply. A string is the refusal already decided here. The connection is the client that sent displaySize.
  private var loggedSizeIgnore = false
  private var dead = false

  // Small side-channel messages (cursor). Ordered with the video on the same connection; never counted in `inFlight`.
  func sendControl(_ wire: Data) {
    q.async {
      guard self.connReady, !self.clients.isEmpty else { return }
      for c in self.clients.map(\.conn) { c.send(content: wire, completion: .contentProcessed { _ in }) }
    }
  }

  // displaySizeResult and any other reply that belongs to one client. Dropped when that connection is no longer live.
  func sendControl(_ wire: Data, to conn: NWConnection) {
    q.async {
      guard self.connReady, self.clients.contains(where: { $0.conn === conn }) else { return }
      conn.send(content: wire, completion: .contentProcessed { _ in })
    }
  }
  // Power assertion, all state on `q`. This one is held only while keep-awake is on; a connected client does not hold it.
  // A visible client window holds the separate `displayHold`. PreventUserIdleDisplaySleep also blocks idle system sleep (IOPMLib.h).
  private var assertion: IOPMAssertionID = 0
  private var assertionReason = ""
  private var keepAwake = false
  private var cIdleCaptured = 0  // frames since the last idle line (10 min); separate from the per-second stats counters
  private var idleTimer: DispatchSourceTimer?

  // stats, reset every second
  private var cCaptured = 0, cEncoded = 0, cSkipped = 0, cBytes = 0, cBiggest = 0
  private var encMsSum = 0.0, encMsMax = 0.0, cInFlightMax = 0
  private var sendMsSum = 0.0, sendMsMax = 0.0, cSent = 0
  private var inputButtons = ButtonTally()
  private var inputKeys = 0, inputPointer = 0, inputScroll = 0  // Reset with the 1 Hz stats timer
  private var injectN = 0, injectMsSum = 0.0, injectMsMax = 0.0, activityMsMax = 0.0  // Per-event handling cost, reset with the stats timer
  private var keyPendingNs: UInt64?  // Injection time (uptime ns) of the earliest key-down not yet followed by a captured frame
  private var k2fN = 0, k2fSum = 0.0, k2fMax = 0.0
  private var statsTimer: DispatchSourceTimer?
  // Login-session lock and display sleep. `screenLockSeen` and `displayAsleep` are main-queue; `q` hears an edge only.
  private var screenState = ScreenState.unlocked
  private var screenLockKnown = false
  private var screenLockTimer: DispatchSourceTimer?
  private var screenLockSeen: ScreenState?
  private var displayAsleep = false
  // Client input wakes the display and carries lock telemetry, all on `q`. One user-activity assertion id is passed back on every
  // declaration (IOPMLib.h: the id may change per call, track the returned value); it times out on its own and is released in `stop`.
  private var activityAssertion: IOPMAssertionID = 0
  private var lastActivity = Date.distantPast
  // Display held awake while any client's window is visible, all on `q`. `displayHoldWanted` is the last decided state, so a failed
  // create logs once per edge and is not retried on every event; the id is non-zero only while the assertion exists.
  private var displayHold: IOPMAssertionID = 0
  private var displayHoldWanted = false
  // System sleep held while any client is connected, all on `q`; same `Wanted` convention as `displayHold`.
  private var systemHold: IOPMAssertionID = 0
  private var systemHoldWanted = false
  private var wakeEpisode: Date?  // set while a wake request waits for its result line
  private var activityRC: IOReturn?  // result of the latest IOPMAssertionDeclareUserActivity call; nil before the first
  private var wakeEpisodeTrigger = "client input"  // what started the episode, named on its result line
  private var wakeEpisodeRC = "none"  // `activityRC` as text at the episode's request, repeated on its result line
  private var lockedKeys = 0  // key-downs injected during the current lock episode
  private var secureKeys = 0  // key-downs posted without unicode in the current secure-input stretch
  private var secureNonASCIIKeys = 0  // of those, with non-ASCII MacBook text
  private var screenSleepObservers: [NSObjectProtocol] = []
  private let bonjourType: String

  // Video over UDP, all on `q`: the socket lives for the process; token and target are per connection. Frames switch to UDP once a hello with the current token arrived. Parameter sets stay on TCP, and the HEVC frame that carries them goes on TCP with them.
  private(set) var transportUdp: Bool
  let udpPayload: Int
  var alwaysOpenUdp = false  // UI launch: the transport can switch to UDP later, so the socket exists even when the first choice is tcp
  private var udp: UdpSender?
  private var udpToken: Data?
  private var udpTarget: sockaddr_storage?
  private var udpSeq: UInt32 = 0
  private var offerTimer: DispatchWorkItem?
  private var cUdpFail = 0

  init(width: Int, height: Int, fps: Int, profile444: Bool, port: UInt16, choice: CodecChoice = .auto, proresFlavor: VideoCodec = .prores4444, bonjourType: String = Acu.bonjourType,
       transportUdp: Bool = true, udpPayload: Int = UdpVideo.defaultPayload) {
    self.transportUdp = transportUdp; self.udpPayload = udpPayload
    self.bonjourType = bonjourType
    self.width = width; self.height = height; self.fps = fps; self.profile444 = profile444; self.port = port
    self.choice = choice; self.proresFlavor = proresFlavor
    if case .forced(let c) = choice { codec = c } else { codec = .hevc }
  }

  // MARK: encoder

  // Low-latency rate control is deliberately NOT enabled: measured on this M4 at 5120x2880 it costs ~20 ms per frame
  // (25 ms vs 44 ms, one in flight) and halves throughput, with the same frame sizes (bench).
  private func makeSession() -> (VTCompressionSession?, String?) {
    let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
    var s: VTCompressionSession?
    let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: CMVideoCodecType(codec.rawValue),
                                        encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                        outputCallback: nil, refcon: nil, compressionSessionOut: &s)
    guard st == noErr, let sess = s else { return (nil, "create status \(st)") }
    if codec.isProRes {
      // Bench settings: RealTime + ExpectedFrameRate, no bitrate / profile / colour keys (ProRes ignores rate control).
      let pp: [(String, CFString, CFTypeRef)] = [
        ("RealTime", kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
        ("ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber),
      ]
      for (name, key, value) in pp {
        let r = VTSessionSetProperty(sess, key: key, value: value)
        if r != noErr { VTCompressionSessionInvalidate(sess); return (nil, "\(name) status \(r)") }
      }
      let p = VTCompressionSessionPrepareToEncodeFrames(sess)
      if p != noErr { VTCompressionSessionInvalidate(sess); return (nil, "prepare status \(p)") }
      return (sess, nil)
    }
    let profile: CFString = profile444 ? "HEVC_Main444_AutoLevel" as CFString : kVTProfileLevel_HEVC_Main_AutoLevel
    let props: [(String, CFString, CFTypeRef)] = [
      ("RealTime", kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
      ("AllowFrameReordering", kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
      ("ProfileLevel", kVTCompressionPropertyKey_ProfileLevel, profile),
      ("AverageBitRate", kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber),
      ("ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber),
      ("MaxKeyFrameInterval", kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 60) as CFNumber),
      ("ColorPrimaries", kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2),
      ("TransferFunction", kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2),
      ("YCbCrMatrix", kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2),
    ]
    for (name, key, value) in props {
      let r = VTSessionSetProperty(sess, key: key, value: value)
      if r != noErr { VTCompressionSessionInvalidate(sess); return (nil, "\(name) status \(r)") }
    }
    let p = VTCompressionSessionPrepareToEncodeFrames(sess)
    if p != noErr { VTCompressionSessionInvalidate(sess); return (nil, "prepare status \(p)") }
    return (sess, nil)
  }

  func setupEncoder() -> Bool {
    let (s, err) = makeSession()
    if let e = err {
      acuLog("encoder: failed: \(e)")
      if e.hasPrefix("ProfileLevel") { acuLog("hint: the hardware encoder rejected the profile; run the server with PROFILE=main") }
      return false
    }
    session = s
    logEncoder()
    return true
  }

  private func logEncoder() {
    if codec.isProRes {
      acuLog(String(format: "codec: %@, ~%.1f MB/frame", codec.label, codec.approxFrameMB(width: width, height: height)))
      acuLog("encoder: \(codec.label) hardware, every frame a sync frame, keep-warm off (no slow state measured), \(fps) fps, in-flight depth \(maxInFlight)")
      return
    }
    acuLog("codec: hevc")
    acuLog("encoder: HEVC hardware, low-latency rate control OFF, profile \(profile444 ? "Main444" : "Main"), \(bitrate / 1_000_000) Mbit/s, \(fps) fps, in-flight depth \(maxInFlight), keyframe every \(fps * 60) frames, no data-rate limits, no quality floor")
  }

  // One line per connection (a codec switch only happens at a connection's start): the stream format in use, from the encoder settings.
  private func logFormat() {
    if codec.isProRes {
      acuLog("format: \(codec == .prores4444 ? "ProRes 4444" : "ProRes 422 HQ"), \(width)x\(height) px, intra-only, \(fps) fps target")
    } else {
      acuLog("format: HEVC \(profile444 ? "Main 4:4:4" : "Main 4:2:0"), \(width)x\(height) px, \(fps) fps target, \(bitrate / 1_000_000) Mbit/s avg, keep-warm \(1000 / warmIntervalMs) fps")
    }
  }

  // Called at a connection's .ready, before its first encode. Same codec: the session stays. Different: new session; if that fails, HEVC.
  // Frames of the old session come back under an older `gen` and are dropped.
  private func useCodec(_ want: VideoCodec) {
    guard want != codec || session == nil else { return }
    let old = codec
    if let s = session { VTCompressionSessionInvalidate(s); session = nil }
    codec = want
    var (s, err) = makeSession()
    if s == nil, want != .hevc {
      acuLog("encoder: \(want.label) session failed (\(err ?? "?")); falling back to hevc")
      codec = .hevc
      (s, err) = makeSession()
    }
    guard let s else { acuLog("encoder: hevc session failed (\(err ?? "?")); no encoder"); exit(4) }
    session = s
    maxInFlight = baseInFlight; boostLeft = 0
    acuLog("encoder: switched \(old.label) -> \(codec.label)")
    logEncoder()
  }

  // MARK: capture in, newest wins

  func captured(_ buf: CVPixelBuffer, ptsNs: UInt64) {
    let ns = wallClockNs()
    let arrival = DispatchTime.now().uptimeNanoseconds
    q.async {
      // First frame whose own capture time is at or after the earliest pending key-down; an older frame cannot show the key.
      if let k = self.keyPendingNs {
        let t = ptsNs != 0 ? ptsNs : arrival
        if t >= k {
          let ms = Double(t - k) / 1e6
          self.k2fN += 1; self.k2fSum += ms; self.k2fMax = max(self.k2fMax, ms)
          self.keyPendingNs = nil
        }
      }
      self.cCaptured += 1; self.cIdleCaptured += 1
      self.last = (buf, ns)
      guard self.connReady, !self.videoPaused else { return }
      if self.inFlight >= self.maxInFlight {
        if self.pending != nil { self.cSkipped += 1 }
        self.pending = (buf, ns)
      } else {
        let k = self.needKey; self.needKey = false
        self.encode(buf, ns, key: k)
      }
    }
  }

  // After a capture restart the client's reference chain may be stale: the next encoded frame is a keyframe.
  func forceKeyframe() {
    q.async { self.needKey = true; self.encodeNext() }
  }

  // New capture size. Drops the old session and the last frame (it is the previous size). `done` is on the main queue.
  // Does not exit: a failed session leaves the caller to put the previous size back.
  func retarget(width: Int, height: Int, done: @escaping (Bool) -> Void) {
    q.async {
      if self.dead { DispatchQueue.main.async { done(false) }; return }
      if let s = self.session { VTCompressionSessionInvalidate(s); self.session = nil }
      self.width = width
      self.height = height
      self.gen += 1
      self.inFlight = 0
      self.pending = nil
      self.last = nil
      for i in self.clients.indices { self.clients[i].gotKey = false }
      self.needKey = true
      let ok = self.setupEncoder()
      if ok { self.logFormat() }
      DispatchQueue.main.async { done(ok) }
    }
  }

  private func encodeNext() {
    guard connReady, !videoPaused, inFlight < maxInFlight else { return }
    if let p = pending {
      pending = nil
      let k = needKey; needKey = false
      encode(p.0, p.1, key: k)
    } else if needKey, let l = last {
      needKey = false
      encode(l.0, l.1, key: true)
    }
  }

  private func encode(_ buf: CVPixelBuffer, _ ns: UInt64, key: Bool) {
    guard let session else { return }
    inFlight += 1
    lastSubmitNs = DispatchTime.now().uptimeNanoseconds
    cInFlightMax = max(cInFlightMax, inFlight)
    let myGen = gen
    let t0 = DispatchTime.now()
    var ms = Int64(ns / 1_000_000)
    if ms <= lastPTSms { ms = lastPTSms + 1 }
    lastPTSms = ms
    let props: CFDictionary? = key && !codec.isProRes ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let st = VTCompressionSessionEncodeFrame(session, imageBuffer: buf, presentationTimeStamp: CMTime(value: ms, timescale: 1000),
                                             duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [self] status, _, sb in
      q.async { self.encoded(status, sb, ns, t0, myGen) }
    }
    if st != noErr {
      acuLog("encoder: encode call failed status \(st)")
      inFlight -= 1
      needKey = true  // the lost frame may be the last change on a still screen: re-encode `last` as a keyframe
      // Deferred: a synchronous encodeNext here recurses while VideoToolbox keeps failing.
      q.asyncAfter(deadline: .now() + 0.05) { [self] in encodeNext() }
    }
  }

  // Every path out of here releases the in-flight slot exactly once (the codec owner's send completion)
  // and that release restarts encoding, except a stale-gen frame: the path that bumped `gen` already set the counter to 0.
  private func encoded(_ status: OSStatus, _ sb: CMSampleBuffer?, _ ns: UInt64, _ t0: DispatchTime, _ frameGen: Int) {
    guard frameGen == gen else { return }
    let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
    if status != noErr {
      acuLog("encoder: frame failed status \(status)")
      inFlight -= 1
      needKey = true
      // Same defer as the encode-call failure: a status error on every frame would tight-loop encodeNext.
      q.asyncAfter(deadline: .now() + 0.05) { [self] in encodeNext() }
      return
    }
    guard let sb, !clients.isEmpty, let block = CMSampleBufferGetDataBuffer(sb) else {
      inFlight -= 1
      encodeNext()
      return
    }
    var isKey = true
    if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]], let d = a.first,
       let notSync = d[kCMSampleAttachmentKey_NotSync] as? Bool, notSync { isKey = false }
    if codec.isProRes { isKey = true }
    if !isKey && !clients.contains(where: { $0.gotKey }) {  // P-frame of the previous chain, nobody can decode it yet
      inFlight -= 1
      encodeNext()
      return
    }
    var formatPrefix = Data()
    if codec.isProRes {
      formatPrefix = wireMessage(.formatV2, FormatV2Message(codec: codec.rawValue, width: width, height: height).payload())
    } else if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
      var count = 0, nal: Int32 = 0
      CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                          parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nal)
      var sets: [Data] = []
      for i in 0..<count {
        var p: UnsafePointer<UInt8>?; var n = 0
        if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                              parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p {
          sets.append(Data(bytes: p, count: n))
        }
      }
      formatPrefix = wireMessage(.format, FormatMessage(width: width, height: height, nalLengthSize: Int(nal), parameterSets: sets).payload())
    }
    let len = CMBlockBufferGetDataLength(block)
    var data = Data(count: len)
    data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
    let framePayload = FrameMessage(isKeyframe: isKey, captureNs: ns, data: data).payload()
    let frameWire = wireMessage(.frame, framePayload)
    let viaUdp = udpTarget != nil && udp != nil
    let fresh = clients.contains { !$0.gotKey }
    cEncoded += 1; cBytes += (fresh && !formatPrefix.isEmpty ? formatPrefix.count : 0) + (viaUdp ? framePayload.count : frameWire.count); cBiggest = max(cBiggest, len)
    encMsSum += ms; encMsMax = max(encMsMax, ms)
    let tSend = DispatchTime.now()
    // Same encoded bytes to every client. Format is prefixed once per client that has not had it.
    // The codec owner's send (UDP completion, or its TCP `contentProcessed`) is the only release of `inFlight`.
    // Each extra client is capped at `extraInFlightBound` TCP frames; past that the frame is skipped for that client only.
    let ownerOnUdp = viaUdp && clients.contains(where: \.offeredUdp)
    var ownerTCP: (NWConnection, Data)?
    var ownerSide: (NWConnection, Data)?
    var extras: [(NWConnection, Data)] = []
    var ownerTookUdp = false
    let epoch = sendEpoch
    for idx in clients.indices {
      let isOwner = clients[idx].offeredUdp
      if !isOwner && clients[idx].tcpInFlight >= extraInFlightBound {
        noteExtraSkip(idx)
        continue
      }
      let needsFormat = !clients[idx].gotKey && !formatPrefix.isEmpty
      if !clients[idx].gotKey && !needsFormat {
        // HEVC client already skipping: still waiting for the keyframe this bound-skip asked for.
        if !isOwner && clients[idx].skipping {
          clients[idx].skippedEpisode += 1
          clients[idx].skippedSec += 1
          requestLagKeyframe()
        }
        continue
      }
      if needsFormat { clients[idx].gotKey = true }
      // HEVC's first frame carries the parameter sets. A UDP datagram can arrive before the TCP format message,
      // and the client drops datagrams until the decoder has a codec, so that frame goes on TCP with the format.
      // Later HEVC frames stay on UDP. ProRes keeps the format as a side send and the frame on UDP.
      if ownerOnUdp && isOwner && (!needsFormat || codec.isProRes) {
        if needsFormat { ownerSide = (clients[idx].conn, formatPrefix) }
        ownerTookUdp = true
        continue
      }
      if !isOwner { noteExtraResume(idx) }
      var wire = Data()
      if needsFormat { wire.append(formatPrefix) }
      wire.append(frameWire)
      if isOwner {
        ownerTCP = (clients[idx].conn, wire)
      } else {
        clients[idx].tcpInFlight += 1
        extras.append((clients[idx].conn, wire))
      }
    }
    for (conn, wire) in extras { sendExtraFrame(conn, wire, epoch) }
    if let side = ownerSide { sendOwnerSide(side.0, side.1) }
    if ownerTookUdp, let udp, let target = udpTarget {
      let seq = udpSeq; udpSeq &+= 1
      udp.send(framePayload, seq: seq, to: target, chunk: udpPayload) { [weak self] _, failed in
        guard let self else { return }
        self.q.async {
          guard frameGen == self.gen else { return }
          self.noteOwnerSent(tSend, udpFails: failed)
          self.encodeNext()
        }
      }
      return
    }
    if let own = ownerTCP {
      sendOwnerFrame(own.0, own.1, frameGen, tSend)
      return
    }
    // The owner took nothing (no owner, or a P-frame before its keyframe). The slot still has to open.
    if frameGen == gen {
      inFlight -= 1
      encodeNext()
    }
  }

  // Codec owner's TCP frame. This completion releases `inFlight` and then calls `encodeNext`, including on error.
  // A cancelled send after handover (no codec switch, `gen` unchanged) finds the client already removed: `end` returns
  // without encoding, and this `encodeNext` is what starts the keyframe once the slot is free. A send error ends that client and nobody else.
  private func sendOwnerFrame(_ conn: NWConnection, _ wire: Data, _ frameGen: Int, _ tSend: DispatchTime) {
    conn.send(content: wire, completion: .contentProcessed { [weak self] err in
      guard let self else { return }
      self.q.async {
        guard frameGen == self.gen else { return }
        self.noteOwnerSent(tSend, udpFails: 0)
        if let err { self.end(conn, "send error: \(err)") }
        self.encodeNext()
      }
    })
  }

  // Format prefix on the TCP connection while the owner's frames go by UDP. Not a frame, so it does not touch `inFlight`.
  private func sendOwnerSide(_ conn: NWConnection, _ wire: Data) {
    conn.send(content: wire, completion: .contentProcessed { [weak self] err in
      guard let self, let err else { return }
      self.q.async { self.end(conn, "send error: \(err)") }
    })
  }

  // One extra client's frame. `tcpInFlight` is the counter; the completion never releases the encoder slot.
  // `epoch` drops a completion that belongs to a codec the handover already replaced.
  private func sendExtraFrame(_ conn: NWConnection, _ wire: Data, _ epoch: Int) {
    conn.send(content: wire, completion: .contentProcessed { [weak self] err in
      guard let self else { return }
      self.q.async {
        if epoch == self.sendEpoch, let i = self.clients.firstIndex(where: { $0.conn === conn }), self.clients[i].tcpInFlight > 0 {
          self.clients[i].tcpInFlight -= 1
        }
        if let err { self.end(conn, "send error: \(err)") }
      }
    })
  }

  private func noteOwnerSent(_ tSend: DispatchTime, udpFails: Int) {
    let sm = Double(DispatchTime.now().uptimeNanoseconds - tSend.uptimeNanoseconds) / 1e6
    sendMsSum += sm; sendMsMax = max(sendMsMax, sm); cSent += 1
    if udpFails > 0 { cUdpFail += udpFails }
    inFlight -= 1
  }

  // Over the per-client bound. ProRes just drops this frame (the next one under the bound is a sync frame).
  // HEVC cannot resume on a P-frame: `gotKey` is cleared and one keyframe is requested per second for every lagger.
  private func noteExtraSkip(_ i: Int) {
    if !clients[i].skipping {
      clients[i].skipping = true
      clients[i].skippedEpisode = 0
      acuLog("client \(clients[i].info.endpoint): skipping frames (tcp in flight \(clients[i].tcpInFlight), bound \(extraInFlightBound))")
    }
    clients[i].skippedEpisode += 1
    clients[i].skippedSec += 1
    if !codec.isProRes {
      clients[i].gotKey = false
      requestLagKeyframe()
    }
  }

  private func noteExtraResume(_ i: Int) {
    guard clients[i].skipping else { return }
    let n = clients[i].skippedEpisode
    clients[i].skipping = false
    clients[i].skippedEpisode = 0
    acuLog("client \(clients[i].info.endpoint): resumed after skipping \(n) frames")
  }

  // Shared by every lagging HEVC client and by a UDP gap: the next encoded frame is a keyframe, then not again for a second.
  // False for ProRes and when the 1 s gate holds the request, so the caller logs only a request that happened.
  // A held request is not lost: one `q.asyncAfter` for the rest of the gate, armed only when none is, repeats the request.
  // True sets `needKey` only; a caller that must produce the frame on a still screen then calls `encodeNext()`.
  @discardableResult
  private func requestLagKeyframe() -> Bool {
    let now = DispatchTime.now().uptimeNanoseconds
    let elapsed = now &- lagKeyframeNs
    let gateOpen = lagKeyframeNs == 0 || elapsed >= 1_000_000_000
    switch Self.keyframeDecision(isProRes: codec.isProRes, code: 4, gateOpen: gateOpen) {
    case .none:
      return false
    case .pending:
      guard !lagKeyframePending else { return false }
      lagKeyframePending = true
      q.asyncAfter(deadline: .now() + .nanoseconds(Int(1_000_000_000 - elapsed))) { [self] in
        lagKeyframePending = false
        if requestLagKeyframe() { acuLog("transport: held keyframe request ran"); encodeNext() }
      }
      return false
    case .now:
      lagKeyframeNs = now
      needKey = true
      return true
    }
  }

  // MARK: network

  func listen() throws {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    // A client that vanished with the cable is dropped within ~5 s (idle 2 s + 3 probes at 1 s), which releases the display assertion.
    tcp.enableKeepalive = true; tcp.keepaliveIdle = 2; tcp.keepaliveInterval = 1; tcp.keepaliveCount = 3
    let l = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: NWEndpoint.Port(rawValue: port)!)
    let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    l.service = NWListener.Service(name: name, type: bonjourType)
    l.newConnectionHandler = { [weak self] c in self?.q.async { self?.accept(c) } }
    l.stateUpdateHandler = { [weak self] st in
      if case .failed(let e) = st {
        acuLog("listener failed: \(e)")
        if let f = self?.onFatal { f("listener failed: \(e)") } else { exit(5) }
      }
    }
    l.start(queue: q)
    listener = l
    bonjourName = name
    if transportUdp || alwaysOpenUdp {
      if let u = UdpSender(port: port, payload: udpPayload) {
        u.onHello = { [weak self] token, from in self?.q.async { self?.udpHello(token, from) } }
        u.start()
        udp = u
        acuLog("udp: socket on port \(port), sndbuf \(u.sndbuf) B, payload \(udpPayload) B")
      } else { acuLog("udp: socket on port \(port) failed (errno \(errno)); frames stay on TCP") }
    }
  }

  // Per connection, from promote: offer UDP when the transport setting is UDP and a socket is open, or say why the connection stays on TCP.
  private func offerUdp(_ c: NWConnection) {
    offerTimer?.cancel(); offerTimer = nil
    udpTarget = nil; udpToken = nil
    guard transportUdp else { acuLog("transport: tcp (--transport tcp)"); return }
    guard udp != nil else { acuLog("transport: tcp (udp socket unavailable)"); return }
    let token = randomToken()
    udpToken = token
    c.send(content: wireMessage(.udpOffer, UdpOfferMessage(port: port, token: token).payload()), completion: .contentProcessed { _ in })
    let w = DispatchWorkItem { [weak self] in
      guard let self, self.udpToken == token, self.udpTarget == nil else { return }
      self.udpToken = nil
      acuLog("transport: tcp (client did not answer udp offer within \(Int(UdpVideo.helloTimeout)) s)")
    }
    offerTimer = w
    q.asyncAfter(deadline: .now() + UdpVideo.helloTimeout, execute: w)
  }

  private func udpHello(_ token: Data, _ from: sockaddr_storage) {
    guard clients.contains(where: { $0.offeredUdp }), udpTarget == nil, let t = udpToken, t == token else { return }
    udpTarget = from; udpSeq = 0
    offerTimer?.cancel(); offerTimer = nil
    acuLog("transport: udp to \(describeSockaddr(from)), payload \(udpPayload) B")
    keyframeForTransportChange(1)  // frames move to UDP from here
  }
  // Client's transport request, on `q`; codes in Protocol.swift. tcp: the next frame goes over TCP. udp: a fresh offer (new token, 2 s hello rule).
  // Code 4 is an evicted frame: stay on UDP. It is handled before any path that clears `udpTarget`.
  private func transportSwitch(_ code: UInt8, _ c: NWConnection) {
    guard clients.contains(where: { $0.offeredUdp && $0.conn === c }), connReady else { return }
    if code == 4 {
      // `encodeNext` produces the frame from `last` on a still screen; `warmTick` does not encode while `needKey` is set.
      if requestLagKeyframe() { acuLog("transport: udp gap, keyframe"); encodeNext() }
      else if lagKeyframePending { acuLog("transport: udp gap, keyframe held by the 1 s gate") }
      return
    }
    if code == 1 {
      guard transportUdp, udp != nil else { acuLog("transport: udp request declined (udp unavailable for this connection)"); return }
      guard udpTarget == nil else { return }
      acuLog("transport: tcp -> udp (client request), offering")
      offerUdp(c)
      return
    }
    let why = code == 2 ? "client: udp stalled" : code == 3 ? "client: no udp video within the hello timeout" : "client request"
    guard udpTarget != nil || udpToken != nil else { return }
    let wasUdp = udpTarget != nil
    let was = wasUdp ? "udp" : "udp offer"
    offerTimer?.cancel(); offerTimer = nil
    udpTarget = nil; udpToken = nil
    acuLog("transport: \(was) -> tcp (\(why))")
    // The P-frames after the switch reference frames the client may have lost on UDP. An unanswered offer sent every frame on TCP: nothing lost.
    if wasUdp { keyframeForTransportChange(code) }
  }

  // Transport change: the first frame on the new path is a keyframe, produced from `last` when the screen is still. Not gated.
  private func keyframeForTransportChange(_ code: UInt8) {
    guard Self.keyframeDecision(isProRes: codec.isProRes, code: code, gateOpen: true) == .now else { return }
    needKey = true
    encodeNext()
  }
  private(set) var bonjourName = ""

  // Connection lifecycle: an incoming connection is a candidate until it is promoted.
  // A UI server (`requireAuth`) promotes only after `authResult` 0. A flag server promotes on the first message and ignores auth messages.
  // A UI server admits at most 8 candidates once the path is ready, whatever the link.
  // Before ready, at most 32 connections. A flag server keeps the 8-candidate cap at accept.
  // Up to 4 live clients; the codec owner (`offeredUdp`) is the first, then the handover target.
  private enum ProofState {
    case awaitHello
    case challenged(id: UUID, pub: Data, name: String, priv: Curve25519.KeyAgreement.PrivateKey, nonce: Data)
    case answered  // a parsed proof is in evaluation; another authHello or authProof ends the candidate
  }
  private final class Candidate {
    var timer: DispatchWorkItem?
    var c: NWConnection?
    var hello: String?
    var clientBuild: String?
    var host: String?
    var clientId: UUID?
    var proofKind: UInt8 = 0  // 1 only for a valid stored-secret proof on this connection
    var codeVerified = false  // the pairing code MAC verified on this connection
    var proof = ProofState.awaitHello
    var displaySize: Data?  // last payload; applied only after authResult 0
    var viewState: UInt8?  // last byte
    var logs: [Data] = []  // non-hello .log payloads, arrival order
    var logBytes = 0
    var logBytesDropped = 0
    var ready = false
    var preAuthBytes = 0
    var preAuthMessages = 0
    var authOkSent = false  // pre-auth caps stop once authResult 0 has been sent
  }
  private var candidates: [ObjectIdentifier: Candidate] = [:]
  private let candidateTimeout = 5.0
  private let candidateLogCap = 64 * 1024  // held non-hello .log payloads per candidate; the rest are counted and dropped
  private var candidateCapLogged = false
  private var notReadyCapLogged = false
  private let keychainQ = DispatchQueue(label: "acu.pairing.keychain")

  private func accept(_ c: NWConnection) {
    // stop/shutdown: listener cancel can still deliver a connection already accepted by the kernel.
    if dead {
      acuLog("accept: refused peer \(c.endpoint) (server shutting down)")
      c.cancel()
      return
    }
    // Local peers only: refused before start, so no byte is read and nothing reaches auth.
    guard isLocalPeer(c.endpoint) else {
      peerRefusalLog.note("accept: refused peer \(c.endpoint) (not a local address)")
      c.cancel()
      return
    }
    if requireAuth {
      let notReady = candidates.values.filter { !$0.ready }.count
      if notReady >= Pairing.notReadyCap {
        if !notReadyCapLogged {
          notReadyCapLogged = true
          acuLog("auth: not-ready cap \(Pairing.notReadyCap), closing extras")
        }
        c.cancel()
        return
      }
      notReadyCapLogged = false
    } else if candidates.count >= Pairing.maxCandidates {
      if !candidateCapLogged {
        candidateCapLogged = true
        acuLog("auth: candidate cap \(Pairing.maxCandidates), closing extras")
      }
      c.cancel()
      return
    } else {
      candidateCapLogged = false
    }
    let id = ObjectIdentifier(c)
    let cand = Candidate(); cand.c = c
    candidates[id] = cand
    let w = DispatchWorkItem { [weak self, weak c] in
      guard let self, let c, let cand = self.candidates[ObjectIdentifier(c)] else { return }
      self.end(c, "auth: stalled \(self.stallStage(cand))")
    }
    cand.timer = w
    q.asyncAfter(deadline: .now() + candidateTimeout, execute: w)
    c.stateUpdateHandler = { [weak self, weak c] st in
      guard let self, let c else { return }
      self.q.async {
        switch st {
        case .ready:
          guard let cand = self.candidates[id] else { return }
          cand.ready = true
          if self.requireAuth {
            let n = self.candidates.values.filter(\.ready).count
            if n > Pairing.maxCandidates {
              if !self.candidateCapLogged {
                self.candidateCapLogged = true
                acuLog("auth: candidate cap \(Pairing.maxCandidates), closing extras")
              }
              cand.timer?.cancel()
              self.candidates.removeValue(forKey: id)
              c.cancel()
              return
            }
            self.candidateCapLogged = false
          }
          let path = describePath(c.currentPath)
          acuLog("accept: peer \(c.endpoint), local interface \(path.name) (\(path.label))")
        case .failed(let e): self.end(c, "error: \(e)")
        case .cancelled: self.end(c, "cancelled")
        default: break
        }
      }
    }
    c.start(queue: q)
    watch(c, MessageParser(maxMessageLength: Pairing.maxMessageLength))
  }

  private func stallStage(_ cand: Candidate) -> String {
    switch cand.proof {
    case .awaitHello: return cand.hello == nil ? "before hello" : "before authHello"
    case .challenged: return "before authProof"
    case .answered: return "after proof"
    }
  }

  // First message of a candidate. Auth is checked while it is still a candidate, so a rejection cancels only that connection.
  // The hello is forwarded as a client log line. Strip the token so it never lands in a log.
  private func redactAuth(_ s: String) -> String {
    var out = s
    while let r = out.range(of: ", auth ") {
      let rest = out[r.upperBound...]
      let end = rest.firstIndex(where: { $0 == "," || $0 == "\n" }) ?? out.endIndex
      out.removeSubrange(r.lowerBound..<end)
    }
    return out
  }

  // Cancel after the bye is processed, or after 200 ms. A cancel in the same turn drops the bytes.
  private func byeThenCancel(_ c: NWConnection) {
    let wire = wireMessage(.bye, Data(byeReplacedBySameClient.utf8))
    var ran = false
    let finish = {
      guard !ran else { return }
      ran = true
      c.cancel()
    }
    c.send(content: wire, completion: .contentProcessed { [weak self] _ in
      self?.q.async { finish() }
    })
    q.asyncAfter(deadline: .now() + 0.2) { finish() }
  }

  enum KeyframeDecision: Equatable { case now, pending, none }

  // What a transport event asks of the encoder. `code` is the transport request code (Protocol.swift); code 1 is evaluated
  // when the UDP path opens. `gateOpen` is the shared 1 s lag gate. A gap request (code 4) waits for the gate instead of being dropped;
  // a transport change needs a decodable first frame on the new path whatever the gate says. ProRes is intra-only: never.
  static func keyframeDecision(isProRes: Bool, code: UInt8, gateOpen: Bool) -> KeyframeDecision {
    guard !isProRes else { return .none }
    if code == 4 { return gateOpen ? .now : .pending }
    return .now
  }

  // The clientId travels in clear in authHello, so a connection that proved nothing must not evict a live session of that id.
  static func mayReplaceSameClient(proofKind: UInt8, codeVerified: Bool) -> Bool { proofKind == 1 || codeVerified }

  // Only from `promote`. A flag server promotes before any clientId exists, so this no-ops there.
  // Other sockets with this id are removed before the cap check and before handover, so the new
  // connection does not fill a slot the old one still holds, and a doomed socket is not the codec owner.
  private func supersedeSameClient(_ clientId: UUID, incoming: NWConnection, keep: ObjectIdentifier) {
    let candKeys = candidates.keys.filter { key in key != keep && candidates[key]?.clientId == clientId }
    for key in candKeys {
      guard let other = candidates.removeValue(forKey: key) else { continue }
      other.timer?.cancel()
      guard let oc = other.c else { continue }
      acuLog("candidate \(oc.endpoint): dropped (\(byeReplacedBySameClient))")
      byeThenCancel(oc)
    }
    let doomed = clients.enumerated().filter { $0.element.clientId == clientId }
    guard !doomed.isEmpty else { return }
    let owner = doomed.first { $0.element.offeredUdp }
    let nextConn: NWConnection? = {
      guard let ownerIdx = owner?.offset else { return nil }
      if let i = clients.indices.first(where: { $0 > ownerIdx && clients[$0].clientId != clientId }) {
        return clients[i].conn
      }
      return clients.first { $0.clientId != clientId }?.conn
    }()
    clients.removeAll { $0.clientId == clientId }
    for item in doomed {
      let live = item.element
      if let id = live.clientId { noteLastSeen(id) }
      let reason = live.quitReason.map { "client quit (\($0))" } ?? byeReplacedBySameClient
      acuLog("client disconnected: \(live.conn.endpoint), \(reason)")
      logFiles?.appendClient("--- client \(live.conn.endpoint) disconnected (\(reason)) \(Date())\n")
      acuLog("replacing client \(live.conn.endpoint) by \(incoming.endpoint), same client")
      releaseHeldInput(live.held, why: "same client replaced")
      byeThenCancel(live.conn)
    }
    if let owner {
      udpTarget = nil; udpToken = nil; offerTimer?.cancel(); offerTimer = nil
      if !clients.isEmpty {
        let idx = nextConn.flatMap { conn in clients.firstIndex(where: { $0.conn === conn }) } ?? 0
        handover(oldEndpoint: "\(owner.element.conn.endpoint)", removedAt: idx)
      }
    }
    if clients.isEmpty {
      pending = nil; gen += 1; inFlight = 0
      connReady = false; videoPaused = false
      onClientGone?()
    }
  }

  private func promote(_ c: NWConnection, clientBuild: String?, host: String? = nil, hello: String? = nil, inputAccepted: Bool = false) {
    let id = ObjectIdentifier(c)
    guard candidates[id] != nil else { return }
    // Belt for any promote that still sees a candidate after beginDrain set `dead`.
    if dead {
      acuLog("accept: refused peer \(c.endpoint) (server shutting down)")
      end(c, "server shutting down")
      return
    }
    if let cand = candidates[id], let clientId = cand.clientId, Self.mayReplaceSameClient(proofKind: cand.proofKind, codeVerified: cand.codeVerified) {
      supersedeSameClient(clientId, incoming: c, keep: id)
    }
    if clients.count >= maxClients {
      refreshDisplayHold()  // `supersedeSameClient` above may have removed clients
      end(c, "too many clients")
      return
    }
    guard let cand = candidates.removeValue(forKey: id) else { return }
    cand.timer?.cancel()
    let path = describePath(c.currentPath)
    let first = clients.isEmpty
    let reason: String
    if first {
      videoPaused = false; pending = nil
      gen += 1; inFlight = 0
      let linkChoice = decide(label: path.label)
      let decided = clientCodec(hello) ?? linkChoice
      reason = decided.1
      useCodec(decided.0)
    } else {
      if let asked = clientCodec(hello), asked.0 != codec { acuLog("codec: client asked \(asked.1), session stays \(codec.label)") }
      reason = clients[0].info.reason
    }
    let info = ClientInfo(endpoint: "\(c.endpoint)", interface: path.name, label: path.label, codec: codec, reason: reason, build: clientBuild ?? "unknown", host: host)
    var live = LiveClient(conn: c, info: info, hello: hello)
    live.clientId = cand.clientId
    live.proofKind = cand.proofKind
    live.inputAccepted = inputAccepted
    live.offeredUdp = first
    clients.append(live)
    acuLog("client connected: peer \(c.endpoint), client \(clientBuild ?? "unknown"), local interface \(path.name) (\(path.label)), codec \(codec.label), reason: \(reason)")
    logFiles?.appendClient("--- client \(c.endpoint) connected \(Date())\n")
    if first {
      logFormat()
      connReady = true
      offerUdp(c)
    } else {
      acuLog("extra client on tcp")
    }
    c.send(content: wireMessage(.serverInfo, Data(acuBuildInfo(app: "AcuLux Server").displayString.utf8)), completion: .contentProcessed { _ in })
    tellScreenLock(c)
    // The .log hello was held on the candidate. A flag server forwards it from `watch` after promote.
    if requireAuth, let hello { noteClientLog(c, hello) }
    onClientReady?()
    needKey = true
    // A new client is visible, so a session paused because every previous window was hidden resumes.
    if !refreshVideoPause("client connected \(c.endpoint)") { encodeNext() }
    refreshDisplayHold()
  }

  // The one release path: posted down with no up, and modifiers that never got `flags 0`. Nothing when nothing is held.
  // No key codes in the log.
  private func releaseHeldInput(_ held: HeldInput, why: String) {
    let events = held.releaseEvents()
    if events.keys.isEmpty, events.pointers.isEmpty { return }
    acuLog("input: released held input (\(why)): \(held.summary)")
    for m in events.keys { _ = InputInject.postKey(m) }
    guard inputDisplayID != 0 else { return }
    for m in events.pointers { _ = InputInject.postPointer(m, streamW: width, streamH: height, display: inputDisplayID) }
  }

  // Ends a candidate or one live client, once; later events of the same connection find nothing and return.
  // A live client's own quit reason, when it gave one, takes precedence over `why`. The encoder resets only when the last client goes.
  // The codec owner leaving while others remain hands `offeredUdp` to the next client.
  private func end(_ c: NWConnection, _ why: String) {
    if let cand = candidates.removeValue(forKey: ObjectIdentifier(c)) {
      cand.timer?.cancel()
      acuLog("candidate \(c.endpoint): dropped (\(why.hasPrefix("closed by client") ? "closed before its first message" : why))")
      c.cancel()
      return
    }
    guard let idx = clients.firstIndex(where: { $0.conn === c }) else { return }
    var live = clients.remove(at: idx)
    if let line = live.held.takeStray() { acuLog(line) }
    releaseHeldInput(live.held, why: why)
    if let id = live.clientId { noteLastSeen(id) }
    let reason = live.quitReason.map { "client quit (\($0))" } ?? why
    acuLog("client disconnected: \(c.endpoint), \(reason)")
    logFiles?.appendClient("--- client \(c.endpoint) disconnected (\(reason)) \(Date())\n")
    let wasOwner = live.offeredUdp
    // `beginDrain` sets `dead` before ending clients. The reason strings stay as a belt for an end that raced the flag.
    let draining = dead || why == "server shutting down" || why.hasPrefix("server stopped:")
    if live.offeredUdp {
      udpTarget = nil; udpToken = nil; offerTimer?.cancel(); offerTimer = nil
      if !draining, !clients.isEmpty { handover(oldEndpoint: "\(c.endpoint)", removedAt: idx) }
    }
    if clients.isEmpty {
      pending = nil; gen += 1; inFlight = 0
      connReady = false; videoPaused = false
      onClientGone?()
    } else if !draining {
      let resumed = refreshVideoPause("client left \(c.endpoint)")
      if wasOwner && !resumed { encodeNext() }
    }
    refreshDisplayHold()
    c.cancel()
  }

  // Next client in connection order: the one now sitting at the removed index, or the first when the owner was last.
  private func handover(oldEndpoint: String, removedAt idx: Int) {
    let next = idx < clients.count ? idx : 0
    let decided = clientCodec(clients[next].hello) ?? decide(label: clients[next].info.label)
    let switching = decided.0 != codec
    if switching {
      // Bump `gen` before `useCodec`: frames of the old session come back and are dropped. A failed ProRes session falls back to HEVC inside `useCodec`, so every client is reset whenever a switch was attempted, not only when the label stuck.
      gen += 1
      inFlight = 0
      pending = nil
      sendEpoch += 1
      useCodec(decided.0)
      needKey = true
    } else if !codec.isProRes {
      // Always, including when the new owner already has a key. A still screen produces no capture, and warmTick
      // does not encode while needKey is set, so the keyframe is encodeNext's `last` frame as soon as a slot is free.
      needKey = true
    }
    let reason = codec == decided.0 ? decided.1 : "fallback \(codec.label)"
    if switching {
      for i in clients.indices where clients[i].skipping { noteExtraResume(i) }
    } else if clients[next].skipping {
      noteExtraResume(next)
    }
    for i in clients.indices {
      if i != next { clients[i].offeredUdp = false }
      if switching {
        clients[i].gotKey = false
        clients[i].tcpInFlight = 0
        clients[i].skipping = false
        clients[i].skippedEpisode = 0
        clients[i].info.codec = codec
        clients[i].info.reason = reason
      }
    }
    clients[next].offeredUdp = true
    clients[next].tcpInFlight = 0
    clients[next].info.codec = codec
    clients[next].info.reason = reason
    acuLog("handover: \(oldEndpoint) -> \(clients[next].conn.endpoint), codec \(codec.label), reason: \(reason)")
    offerUdp(clients[next].conn)
  }

  // First act of stop/shutdown on `q`: mark dead, take the listener, drop candidates.
  // Caller cancels the returned listener (so `stop` can attach a `.cancelled` handler first).
  @discardableResult
  private func beginDrain() -> NWListener? {
    dead = true
    let l = listener
    listener = nil
    if !candidates.isEmpty {
      acuLog("accept: dropped \(candidates.count) candidate(s) (server shutting down)")
    }
    for (_, cand) in candidates { cand.timer?.cancel(); cand.c?.cancel() }
    candidates.removeAll()
    return l
  }

  // Called on exit: each client's disconnect line gets its reason. Caller is not `q` (same as the old `q.sync`).
  // Cancels the listener before bye. Waits until `bye` is accepted or 0.5 s, so the process exit does not cancel the socket first.
  func shutdown() {
    let group = DispatchGroup()
    group.enter()
    q.async { [self] in
      if let l = self.beginDrain() { l.cancel() }
      self.refreshDisplayHold(stopped: true)
      self.closePending("server stopped")
      self.declined = nil
      sendBye("server quitting") {
        for c in self.clients.map(\.conn) { self.end(c, "server shutting down") }
        group.leave()
      }
    }
    _ = group.wait(timeout: .now() + 0.5)
  }

  // Server Stop. Cancels the listener and drops candidates first, then closes live clients with `reason`,
  // stops Bonjour / UDP / timers, invalidates the encoder and releases the power assertion.
  // `done` runs on the main queue once the listener is cancelled (the port is free again) and bye/cleanup finished.
  // The instance is dead afterwards: a new Start creates a new Streamer.
  func stop(reason: String, done: @escaping () -> Void) {
    q.async { [self] in
      let draining = beginDrain()
      self.refreshDisplayHold()
      self.closePending("server stopped")
      self.declined = nil
      let why = "server stopped: \(reason)"
      var listenerDone = draining == nil
      var byeDone = false
      var finished = false
      let tryFinish = {
        guard listenerDone, byeDone, !finished else { return }
        finished = true
        DispatchQueue.main.async { done() }
      }
      if let l = draining {
        l.stateUpdateHandler = { st in
          if case .cancelled = st {
            self.q.async { listenerDone = true; tryFinish() }
          }
        }
        l.cancel()
        self.q.asyncAfter(deadline: .now() + 2) { listenerDone = true; tryFinish() }
      }
      sendBye(why) {
        for c in self.clients.map(\.conn) { self.end(c, why) }
        self.gen += 1; self.inFlight = 0; self.pending = nil; self.last = nil
        self.offerTimer?.cancel(); self.offerTimer = nil
        for t in [self.warmTimer, self.statsTimer, self.idleTimer, self.screenLockTimer] { t?.cancel() }
        self.warmTimer = nil; self.statsTimer = nil; self.idleTimer = nil; self.screenLockTimer = nil
        for o in self.screenSleepObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        self.screenSleepObservers = []
        if let s = self.session { VTCompressionSessionInvalidate(s); self.session = nil }
        self.udp?.stop(); self.udp = nil; self.udpTarget = nil; self.udpToken = nil
        self.keepAwake = false
        self.updateAssertion()
        self.wakeEpisode = nil
        if self.activityAssertion != 0 { IOPMAssertionRelease(self.activityAssertion); self.activityAssertion = 0 }
        self.onSnapshot = nil; self.onClientReady = nil; self.onClientGone = nil; self.onFatal = nil; self.onDisplaySize = nil
        byeDone = true
        tryFinish()
      }
    }
  }

  // UTF-8 `bye` on each live connection. `then` runs on `q` after every send is processed, or after 200 ms, once.
  // `end` cancels: a cancel queued in the same turn drops the bye, so it runs from `then`.
  private func sendBye(_ reason: String, then: @escaping () -> Void) {
    let conns = clients.map(\.conn)
    guard !conns.isEmpty else { then(); return }
    let wire = wireMessage(.bye, Data(reason.utf8))
    var left = conns.count
    var ran = false
    let finish = {
      guard !ran else { return }
      ran = true
      then()
    }
    for c in conns {
      c.send(content: wire, completion: .contentProcessed { _ in
        self.q.async {
          left -= 1
          if left == 0 { finish() }
        }
      })
    }
    q.asyncAfter(deadline: .now() + 0.2) { finish() }
  }

  // Explicit hello `, codec hevc|prores` wins for this session. `codec auto` and a missing token keep decide(label:).
  private func clientCodec(_ hello: String?) -> (VideoCodec, String)? {
    guard let hello else { return nil }
    for raw in hello.components(separatedBy: ", ") {
      let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if p == "codec hevc" { return (.hevc, "client: hevc") }
      if p == "codec prores" { return (proresFlavor, "client: prores") }
    }
    return nil
  }

  private func decide(label: String) -> (VideoCodec, String) {
    switch choice {
    case .forced(let c): return (c, "forced by --codec")
    case .auto: return label == "thunderbolt" ? (proresFlavor, "auto: thunderbolt") : (.hevc, "auto: not thunderbolt")
    }
  }

  // Reads the client's messages (callbacks run on `q`). A flag server promotes on the first message.
  // A UI server keeps the connection a candidate until authResult 0. displaySize, viewState and non-hello
  // logs are held and applied in sendOk after promote; nothing is forwarded before that.
  private func watch(_ c: NWConnection, _ parser: MessageParser) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, weak c] data, _, done, err in
      guard let self, let c else { return }
      if let data, !data.isEmpty {
        parser.append(data)
        let idEarly = ObjectIdentifier(c)
        if self.requireAuth, let cand = self.candidates[idEarly], !cand.authOkSent {
          cand.preAuthBytes += data.count
          if cand.preAuthBytes > Pairing.preAuthBytes { self.end(c, "auth: pre-auth limit"); return }
        }
        while let (type, payload) = parser.next() {
          if self.requireAuth, let cand = self.candidates[idEarly], !cand.authOkSent {
            cand.preAuthMessages += 1
            if cand.preAuthMessages > Pairing.preAuthMessages { self.end(c, "auth: pre-auth limit"); return }
          }
          // The hello line `client: host H, <build display>, macOS V, dropped N lines ...` is the client's first message.
          var build: String?, host: String?, hello: String?
          if type == .log, let s = String(data: payload, encoding: .utf8), s.hasPrefix("client: host ") {
            hello = s
            let parts = s.components(separatedBy: ", ")
            if parts.count > 1 { build = parts[1] }
            var h = String(parts[0].dropFirst("client: host ".count))
            if h.hasSuffix(".local") { h.removeLast(6) }
            if !h.isEmpty { host = h }
          }
          let id = ObjectIdentifier(c)
          if self.requireAuth, let cand = self.candidates[id] {
            if let hello { cand.hello = hello; cand.clientBuild = build; cand.host = host }
            switch type {
            case .authHello: self.onAuthHello(c, payload)
            case .authProof: self.onAuthProof(c, payload)
            case .displaySize: cand.displaySize = payload
            case .viewState: if let v = payload.first { cand.viewState = v }
            case .log: if hello == nil { self.holdCandidateLog(cand, payload) }
            default: break  // nothing else is forwarded or acted on before promotion
            }
            if self.candidates[id] == nil, !self.clients.contains(where: { $0.conn === c }) { break }
            continue
          }
          self.promote(c, clientBuild: build, host: host, hello: hello)  // no-op unless c is a candidate
          guard self.clients.contains(where: { $0.conn === c }) else { continue }
          if type == .viewState, let v = payload.first { self.setClientVisible(c, v != 0) }
          if type == .transportSwitch, let v = payload.first { self.transportSwitch(v, c) }
          if type == .displaySize { self.handleDisplaySize(payload, c) }
          if type == .log, let s = String(data: payload, encoding: .utf8) { self.noteClientLog(c, s) }
          if type == .keyEvent || type == .pointerEvent || type == .scrollEvent || type == .inputSource || type == .systemAction || type == .textPaste { self.noteInput(type, payload, c) }
        }
        if parser.malformed {
          let why = self.candidates[ObjectIdentifier(c)] != nil ? "auth: malformed message" : "malformed message"
          self.end(c, why)
          return
        }
        if parser.overflow { self.end(c, "auth: message too large"); return }
      }
      if let err { self.end(c, "error: \(err)"); return }
      if done { self.end(c, "closed by client (EOF)"); return }
      self.watch(c, parser)
    }
  }

  // Non-hello `.log` only. The hello stays in `cand.hello` and is forwarded once, from `promote`.
  private func holdCandidateLog(_ cand: Candidate, _ payload: Data) {
    if cand.logBytes + payload.count <= candidateLogCap {
      cand.logs.append(payload)
      cand.logBytes += payload.count
    } else {
      cand.logBytesDropped += payload.count
    }
  }

  // After promote has put `c` in `clients`. Order: logs, the drop line, visibility, display size.
  private func applyHeld(_ c: NWConnection, _ cand: Candidate) {
    for payload in cand.logs {
      if let s = String(data: payload, encoding: .utf8) { noteClientLog(c, s) }
    }
    if cand.logBytesDropped > 0 {
      acuLog("candidate \(c.endpoint): \(cand.logBytesDropped) log bytes dropped before auth")
    }
    if let v = cand.viewState { setClientVisible(c, v != 0) }
    if let payload = cand.displaySize { handleDisplaySize(payload, c) }
  }

  private func noteClientLog(_ c: NWConnection, _ raw: String) {
    var s = redactAuth(raw)
    if let r = s.range(of: "client: quitting (", options: .backwards), let e = s.lastIndex(of: ")"), r.upperBound <= e,
       let idx = clients.firstIndex(where: { $0.conn === c }) {
      clients[idx].quitReason = String(s[r.upperBound..<e])
    }
    if !s.hasSuffix("\n") { s += "\n" }
    let files = logFiles
    files?.appendClient(s)
    for line in s.split(separator: "\n", omittingEmptySubsequences: true) { forwardedClientLine(String(line), stdout: files == nil) }
  }

  // MARK: pairing. All on `q`. The code, the secret, MACs, nonces and ephemeral keys are never logged.
  // At most one pending code, keyed by clientId. Link type is not an input. Result 3 is never sent.

  private struct OpenCode {
    var clientId: UUID
    var name: String
    var digits: String
    var wrong: Int
    var seen: Date
    var replaced: Bool
  }
  private struct ClientMeta {
    var name: String
    var pairedAt: Date?
    var lastSeen: Date?
  }
  private enum SecretRead {
    case valid, missing, mismatch
    case failed(OSStatus)
  }
  private var codePending: OpenCode?
  private var declined: (id: UUID, seen: Date)?
  private var fixedTestCode: String?
  private var pairingEpoch = 0
  private var busyLogged: Set<UUID> = []
  private var rememberedCache: [RememberedMac] = []
  private var memoryClients: [String: ClientMeta] = [:]

  // Cancel marks that clientId declined for one answer, then the mark is dropped.
  func cancelPairingWindow() { q.async { [self] in self.cancelPending("cancelled") } }

  func setRequirePairingCode(_ on: Bool) {
    q.async { [self] in
      self.requirePairingCode = on
      if !on {
        self.declined = nil
        if self.codePending != nil { self.closePending("code not required") }
      }
      self.publishSnapshot()
    }
  }

  // Deletes the Keychain record (the only trust) and the metadata. A live connection from that client ends now.
  func forgetClient(_ id: UUID) {
    q.async { [self] in
      let key = id.uuidString
      let name = self.loadMeta()[key]?.name ?? self.rememberedCache.first(where: { $0.id == key })?.name ?? "Unknown Mac"
      let service = self.pairingService
      self.keychainQ.async { [weak self] in
        _ = PairingKeychain.delete(service: service, account: key)
        self?.q.async {
          guard let self else { return }
          self.dropMeta(key)
          if self.codePending?.clientId == id { self.closePending("forgotten") }
          if self.declined?.id == id { self.declined = nil }
          acuLog("auth: forgot \(name)")
          let conns = self.clients.filter { $0.clientId == id }.map(\.conn)
            + self.candidates.values.compactMap { $0.clientId == id ? $0.c : nil }
          for c in conns { self.end(c, "forgotten") }
          self.refreshRemembered()
        }
      }
    }
  }

  // `ACU_TEST_PAIR_CODE` after the caller has already checked the self-test and bundle gates. Digits only; nothing is shown until a code is required.
  func useFixedPairingCode(_ code: String) {
    q.async { [self] in self.fixedTestCode = code }
  }

  // Control characters and newlines never reach the log. The 64-byte cap is the wire cap.
  private func logName(_ s: String) -> String {
    let strip = CharacterSet.controlCharacters.union(.newlines)
    let cleaned = String(s.unicodeScalars.filter { !strip.contains($0) }).trimmingCharacters(in: .whitespaces)
    guard !cleaned.isEmpty else { return "?" }
    var d = Data(cleaned.utf8)
    if d.count > Pairing.maxNameBytes { d = d.prefix(Pairing.maxNameBytes) }
    while !d.isEmpty, String(data: d, encoding: .utf8) == nil { d.removeLast() }
    let cut = String(data: d, encoding: .utf8) ?? ""
    return cut.isEmpty ? "?" : cut
  }

  private func cancelPending(_ why: String) {
    guard let id = codePending?.clientId else { return }
    closePending(why)
    if why == "cancelled" { declined = (id, Date()) }
  }

  private func closePending(_ why: String) {
    guard codePending != nil else { return }
    codePending = nil
    busyLogged.removeAll()
    acuLog("auth: pairing code closed (\(why))")
    publishSnapshot()
  }

  // No connection from that clientId, or a decline nobody consumed. Both are 10 s of silence.
  private func sweepPairing() {
    if let p = codePending, Date().timeIntervalSince(p.seen) >= Pairing.waitTimeout { closePending("client gone") }
    if let d = declined, Date().timeIntervalSince(d.seen) >= Pairing.waitTimeout { declined = nil }
  }

  private func touchPeer(_ id: UUID, name: String? = nil) {
    let now = Date()
    if codePending?.clientId == id {
      codePending?.seen = now
      if let name, name != "?" { codePending?.name = name }
    }
    if declined?.id == id { declined?.seen = now }
  }

  private func makeCode() -> String? {
    if let fixed = fixedTestCode { return fixed }
    return Pairing.generateCode()
  }

  private func onAuthHello(_ c: NWConnection, _ payload: Data) {
    guard let cand = candidates[ObjectIdentifier(c)] else { return }
    if case .answered = cand.proof { end(c, "auth: malformed proof"); return }
    guard case .awaitHello = cand.proof else { end(c, "auth: malformed hello"); return }
    guard let msg = AuthHelloMessage(payload: payload) else { end(c, "auth: malformed hello"); return }
    guard let serverId else { end(c, "auth: no server id"); return }
    guard let nonce = Pairing.randomBytes(32) else { end(c, "auth: nonce failed"); return }
    let priv = Curve25519.KeyAgreement.PrivateKey()
    cand.clientId = msg.clientId
    cand.proof = .challenged(id: msg.clientId, pub: msg.clientEphemeral, name: msg.name, priv: priv, nonce: nonce)
    touchPeer(msg.clientId, name: logName(msg.name))
    // The trusted-link byte stays on the wire and is always 0. The client ignores it.
    let challenge = AuthChallengeMessage(serverId: serverId, nonce: nonce, serverEphemeral: priv.publicKey.rawRepresentation, trustedLink: false)
    let path = describePath(c.currentPath)
    acuLog("auth: challenge to \(c.endpoint) via \(path.name)")
    c.send(content: wireMessage(.authChallenge, challenge.payload()), completion: .contentProcessed { _ in })
  }

  private func onAuthProof(_ c: NWConnection, _ payload: Data) {
    guard let cand = candidates[ObjectIdentifier(c)] else { return }
    guard case .challenged(let clientId, let clientPub, let name, let priv, let nonce) = cand.proof else {
      end(c, "auth: malformed proof"); return
    }
    guard let msg = AuthProofMessage(payload: payload) else { end(c, "auth: malformed proof"); return }
    cand.proof = .answered
    guard let serverId else { end(c, "auth: no server id"); return }
    let transcript = Pairing.transcript(serverId: serverId, clientId: clientId, nonce: nonce, serverEphemeral: priv.publicKey.rawRepresentation, clientEphemeral: clientPub)
    let who = logName(name)
    touchPeer(clientId, name: who)
    // Kind 2 is an older client's trusted-link proof. It is kind 0 here.
    let kind: UInt8 = msg.kind == 2 ? 0 : msg.kind
    guard kind == 0 || kind == 1 || kind == 3 else { end(c, "auth: malformed proof"); return }
    if kind == 1 {
      let service = pairingService
      let account = clientId.uuidString
      let mac = msg.mac
      keychainQ.async { [weak self] in
        let read: SecretRead
        switch PairingKeychain.read(service: service, account: account) {
        case .missing: read = .missing
        case .failed(let st): read = .failed(st)
        case .value(let secret):
          read = Pairing.verify(mac: mac, key: secret, transcript: transcript) ? .valid : .mismatch
        }
        self?.q.async {
          self?.decide(c, clientId: clientId, name: who, priv: priv, clientPub: clientPub, nonce: nonce, serverId: serverId, kind: kind, mac: mac, transcript: transcript, read: read)
        }
      }
    } else {
      decide(c, clientId: clientId, name: who, priv: priv, clientPub: clientPub, nonce: nonce, serverId: serverId, kind: kind, mac: msg.mac, transcript: transcript, read: .missing)
    }
  }

  // First match wins. A non-not-found Keychain status is never an unknown client: that would make the client drop a good secret.
  private func decide(_ c: NWConnection, clientId: UUID, name: String, priv: Curve25519.KeyAgreement.PrivateKey, clientPub: Data, nonce: Data, serverId: UUID, kind: UInt8, mac: Data, transcript: Data, read: SecretRead) {
    guard candidates[ObjectIdentifier(c)] != nil else { return }
    if kind == 1, case .valid = read {
      candidates[ObjectIdentifier(c)]?.proofKind = 1
      acuLog("auth: ok \(name)")
      sendOk(c, paired: false, clientId: clientId, name: name, remember: true, newSecret: false)
      return
    }
    if case .failed(let st) = read {
      acuLog("auth: keychain read failed (\(st))")
      sendResult(c, code: AuthResultMessage.rejected, value: 0, reason: "busy")
      return
    }
    if !requirePairingCode {
      if codePending != nil { closePending("code not required") }
      declined = nil
      let line = kind == 1 ? "auth: re-paired \(name) (stale secret)" : "auth: remembered \(name) (no code required)"
      storeAndOk(c, clientId: clientId, name: name, priv: priv, clientPub: clientPub, nonce: nonce, serverId: serverId, line: line)
      return
    }
    if let d = declined, d.id == clientId {
      declined = nil
      sendResult(c, code: AuthResultMessage.rejected, value: 1, reason: "declined")
      return
    }
    if let p = codePending, p.clientId != clientId {
      if busyLogged.insert(clientId).inserted {
        acuLog("auth: \(name) waits, pairing \(p.name) in progress")
      }
      sendResult(c, code: AuthResultMessage.rejected, value: 0, reason: "busy")
      return
    }
    if codePending?.clientId == clientId {
      if kind == 3 {
        if let digits = codePending?.digits, Pairing.verify(mac: mac, key: Pairing.codeKey(digits), transcript: transcript) {
          closePending("paired")
          candidates[ObjectIdentifier(c)]?.codeVerified = true
          storeAndOk(c, clientId: clientId, name: name, priv: priv, clientPub: clientPub, nonce: nonce, serverId: serverId, line: "auth: paired \(name) (code)")
        } else {
          noteWrong(c, name: name)
        }
      } else {
        codePending?.seen = Date()
        sendResult(c, code: AuthResultMessage.required, value: 0, reason: "code")
      }
      return
    }
    if showCode(clientId, name: name) {
      sendResult(c, code: AuthResultMessage.required, value: 0, reason: "code")
    } else {
      sendResult(c, code: AuthResultMessage.rejected, value: 0, reason: "busy")
    }
  }

  private func showCode(_ clientId: UUID, name: String) -> Bool {
    guard let digits = makeCode() else { return false }
    codePending = OpenCode(clientId: clientId, name: name, digits: digits, wrong: 0, seen: Date(), replaced: false)
    pairingEpoch += 1
    busyLogged.removeAll()
    acuLog("auth: code shown for \(name)")
    publishSnapshot()
    return true
  }

  // Value is tries left before a new code (2, then 1). The third wrong replaces the code and answers 0.
  private func noteWrong(_ c: NWConnection, name: String) {
    guard var p = codePending else { return }
    p.wrong += 1
    p.seen = Date()
    let n = p.wrong
    acuLog("auth: wrong code from \(name) (\(n)/3)")
    if n >= Pairing.maxAttempts {
      if let digits = makeCode() {
        p.digits = digits
        p.wrong = 0
        p.replaced = true
        pairingEpoch += 1
        codePending = p
        acuLog("auth: new code for \(name) after 3 wrong")
        publishSnapshot()
        sendResult(c, code: AuthResultMessage.wrongCode, value: 0, reason: "wrong code")
      } else {
        p.wrong = Pairing.maxAttempts - 1
        codePending = p
        sendResult(c, code: AuthResultMessage.wrongCode, value: 1, reason: "wrong code")
      }
      return
    }
    codePending = p
    let left = Pairing.maxAttempts - n
    sendResult(c, code: AuthResultMessage.wrongCode, value: UInt16(left), reason: "wrong code")
  }

  // The paired flag is set only after the Keychain write succeeds. A derive or write failure still admits this connection.
  private func storeAndOk(_ c: NWConnection, clientId: UUID, name: String, priv: Curve25519.KeyAgreement.PrivateKey, clientPub: Data, nonce: Data, serverId: UUID, line: String) {
    let service = pairingService
    let account = clientId.uuidString
    keychainQ.async { [weak self] in
      var stored = false
      if let secret = Pairing.derive(own: priv, peerPublic: clientPub, nonce: nonce, serverId: serverId, clientId: clientId) {
        stored = PairingKeychain.set(service: service, account: account, secret: secret, label: name)
      }
      self?.q.async {
        guard let self else { return }
        if !stored { acuLog("auth: derive failed") } else { acuLog(line) }
        guard self.candidates[ObjectIdentifier(c)] != nil else {
          if stored {
            self.noteAuth(clientId, name: name, newSecret: true)
            self.refreshRemembered()
          }
          return
        }
        self.sendOk(c, paired: stored, clientId: clientId, name: name, remember: stored, newSecret: stored)
      }
    }
  }

  // `authOkSent` is set before this returns to `watch`, so the rest of that chunk is not pre-auth.
  private func sendOk(_ c: NWConnection, paired: Bool, clientId: UUID, name: String, remember: Bool, newSecret: Bool) {
    guard let cand = candidates[ObjectIdentifier(c)] else { return }
    cand.authOkSent = true
    cand.clientId = clientId
    if remember { noteAuth(clientId, name: name, newSecret: newSecret) }
    var flags: UInt8 = paired ? AuthResultMessage.flagPaired : 0
    if cand.proofKind == 1 { flags |= AuthResultMessage.flagTextPaste }
    let msg = AuthResultMessage(code: AuthResultMessage.ok, flags: flags, value: 0, reason: "")
    c.send(content: wireMessage(.authResult, msg.payload()), completion: .contentProcessed { _ in })
    promote(c, clientBuild: cand.clientBuild, host: cand.host, hello: cand.hello, inputAccepted: true)
    guard clients.contains(where: { $0.conn === c }) else { return }
    applyHeld(c, cand)
    refreshRemembered()
  }

  private func sendResult(_ c: NWConnection, code: UInt8, value: UInt16, reason: String) {
    let msg = AuthResultMessage(code: code, flags: 0, value: value, reason: reason)
    c.send(content: wireMessage(.authResult, msg.payload()), completion: .contentProcessed { [weak self, weak c] _ in
      guard let self, let c else { return }
      self.q.async { self.end(c, "auth result \(code)") }
    })
  }

  private func noteAuth(_ id: UUID, name: String, newSecret: Bool) {
    let key = id.uuidString
    var meta = loadMeta()
    var row = meta[key] ?? ClientMeta(name: name, pairedAt: nil, lastSeen: nil)
    if name != "?" { row.name = name }
    if newSecret { row.pairedAt = Date() }
    row.lastSeen = Date()
    meta[key] = row
    saveMeta(meta)
  }

  private func noteLastSeen(_ id: UUID) {
    let key = id.uuidString
    var meta = loadMeta()
    guard var row = meta[key] else { return }
    row.lastSeen = Date()
    meta[key] = row
    saveMeta(meta)
    refreshRemembered()
  }

  private func dropMeta(_ key: String) {
    var meta = loadMeta()
    guard meta.removeValue(forKey: key) != nil else { return }
    saveMeta(meta)
  }

  private func pairDefaults() -> UserDefaults {
    if Bundle.main.bundleIdentifier == ServerSettings.suite { return .standard }
    return UserDefaults(suiteName: ServerSettings.suite) ?? .standard
  }

  private func loadMeta() -> [String: ClientMeta] {
    if !persistPairedClients { return memoryClients }
    let raw = pairDefaults().dictionary(forKey: Pairing.pairedClientsKey) as? [String: [String: Any]] ?? [:]
    var out: [String: ClientMeta] = [:]
    for (k, v) in raw {
      let name = (v["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown Mac"
      let paired = (v["pairedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
      let seen = (v["lastSeen"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
      out[k] = ClientMeta(name: name, pairedAt: paired, lastSeen: seen)
    }
    return out
  }

  private func saveMeta(_ all: [String: ClientMeta]) {
    if !persistPairedClients { memoryClients = all; return }
    var raw: [String: [String: Any]] = [:]
    for (k, m) in all {
      var row: [String: Any] = ["name": m.name]
      if let p = m.pairedAt { row["pairedAt"] = p.timeIntervalSince1970 }
      if let s = m.lastSeen { row["lastSeen"] = s.timeIntervalSince1970 }
      raw[k] = row
    }
    pairDefaults().set(raw, forKey: Pairing.pairedClientsKey)
  }

  private func refreshRemembered() {
    let service = pairingService
    keychainQ.async { [weak self] in
      let accounts = PairingKeychain.accounts(service: service)
      self?.q.async {
        guard let self else { return }
        var meta = self.loadMeta()
        let keep = Set(accounts)
        if meta.contains(where: { !keep.contains($0.key) }) {
          meta = meta.filter { keep.contains($0.key) }
          self.saveMeta(meta)
        }
        self.rememberedCache = self.joinRemembered(accounts, meta)
        self.publishSnapshot()
      }
    }
  }

  private func joinRemembered(_ accounts: [String], _ meta: [String: ClientMeta]) -> [RememberedMac] {
    let connected = Set(clients.compactMap { $0.clientId?.uuidString })
    return accounts.map { key in
      let m = meta[key]
      return RememberedMac(id: key, name: m?.name ?? "Unknown Mac", connected: connected.contains(key), pairedAt: m?.pairedAt, lastSeen: m?.lastSeen)
    }.sorted { a, b in
      let ad = a.lastSeen ?? .distantPast
      let bd = b.lastSeen ?? .distantPast
      if ad != bd { return ad > bd }
      return a.name < b.name
    }
  }

  private func currentRemembered() -> [RememberedMac] {
    let connected = Set(clients.compactMap { $0.clientId?.uuidString })
    return rememberedCache.map { var m = $0; m.connected = connected.contains(m.id); return m }
  }

  private func publishSnapshot() {
    let infos = clients.map(\.info)
    let show = requireAuth ? codePending : nil
    let snap = Snapshot(client: infos.first, clients: infos, width: width, height: height, encFps: cEncoded, mbit: Double(cBytes) * 8 / 1e6, encMs: cEncoded > 0 ? encMsSum / Double(cEncoded) : 0, paused: videoPaused && !clients.isEmpty, udpActive: udpTarget != nil, pairingCode: show?.digits, pairingClient: show?.name, pairingNewCode: show?.replaced ?? false, pairingEpoch: pairingEpoch, requirePairingCode: requirePairingCode, remembered: currentRemembered())
    let cb = onSnapshot
    DispatchQueue.main.async { cb?(snap) }
  }

  private func handleDisplaySize(_ payload: Data, _ c: NWConnection) {
    guard let msg = DisplaySizeMessage(payload: payload) else {
      acuLog("display size: bad payload (\(payload.count) bytes)")
      return
    }
    var reason: String?
    if !acceptDisplaySize {
      if !loggedSizeIgnore { loggedSizeIgnore = true; acuLog("display size ignored") }
      reason = "ignored: flag launch"
    } else if clients.count != 1 {
      acuLog("display size ignored (other clients connected)")
      reason = "ignored: more than one client"
    }
    let cb = onDisplaySize
    DispatchQueue.main.async { cb?(msg, reason, c) }
  }

  private func setClientVisible(_ c: NWConnection, _ visible: Bool) {
    guard let i = clients.firstIndex(where: { $0.conn === c }) else { return }
    guard clients[i].visible != visible else { return }
    clients[i].visible = visible
    let why = visible ? "client visible \(clients[i].info.endpoint)" : "client hidden \(clients[i].info.endpoint)"
    refreshVideoPause(why)
    refreshDisplayHold()
  }

  // Pauses when every live client is hidden, resumes when any is visible. True means the resume already called `encodeNext`.
  @discardableResult
  private func refreshVideoPause(_ reason: String) -> Bool {
    guard connReady, !clients.isEmpty else { return false }
    let wantPause = !clients.contains(where: \.visible)
    guard wantPause != videoPaused else { return false }
    videoPaused = wantPause
    if wantPause {
      pending = nil
      acuLog("video paused (\(reason))")
      return false
    }
    acuLog("video resumed (\(reason))")
    if let l = last { pending = (l.0, wallClockNs()) }
    encodeNext()
    return true
  }

  // The idle display sleep counts only forwarded input, so a client that watches without typing let the mini's display sleep under it.
  // Held while any live client is visible, the predicate of `refreshVideoPause`. Called after every change of `clients`, of a client's visibility
  // and from stop/shutdown, so each edge is logged once. `stopped` forces the off edge; `dead` from beginDrain does the same.
  private func refreshDisplayHold(stopped: Bool = false) {
    refreshSystemHold(stopped: stopped)
    let want = !stopped && !dead && clients.contains(where: \.visible)
    guard want != displayHoldWanted else { return }
    displayHoldWanted = want
    if want {
      var id: IOPMAssertionID = 0
      let r = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "acu-lux client watching" as CFString, &id)
      if r != kIOReturnSuccess {
        acuLog("display: keep awake failed \(r)")
      } else {
        displayHold = id
        acuLog("display: keep awake on (client visible)")
      }
      // An asleep display makes no frame, so the client has no window and sends no input; nothing else could wake it.
      // Only this edge wakes: a client already visible when the screen falls asleep is left alone, a hidden one never reaches here.
      if screenState == .asleep { declareClientActivity("client visible", described: false) }
    } else if displayHold != 0 {
      IOPMAssertionRelease(displayHold); displayHold = 0
      acuLog("display: keep awake off (\(stopped || dead ? "server stopped" : clients.isEmpty ? "no clients" : "all clients hidden"))")
    }
  }

  // A hidden client holds no display assertion, so the mini idle-slept with a client connected. System sleep is held while any live client
  // is connected, visible or not; display sleep stays allowed. Driven by the same call sites as `refreshDisplayHold` (it calls this first), on `q`.
  private func refreshSystemHold(stopped: Bool) {
    let want = !stopped && !dead && !clients.isEmpty
    guard want != systemHoldWanted else { return }
    systemHoldWanted = want
    if want {
      guard systemHold == 0 else { return }
      var id: IOPMAssertionID = 0
      let r = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "acu-lux client connected" as CFString, &id)
      if r != kIOReturnSuccess { acuLog("power: keep system awake on failed IOReturn 0x\(String(UInt32(bitPattern: r), radix: 16)) (\(clients.count) clients connected)"); return }
      systemHold = id
      acuLog("power: keep system awake on (\(clients.count) clients connected)")
    } else if systemHold != 0 {
      let r = IOPMAssertionRelease(systemHold); systemHold = 0
      let why = stopped || dead ? "server stopping" : "no clients"
      if r != kIOReturnSuccess { acuLog("power: keep system awake off failed IOReturn 0x\(String(UInt32(bitPattern: r), radix: 16)) (\(why))"); return }
      acuLog("power: keep system awake off (\(why))")
    }
  }

  // One line per system sleep / wake with the assertion state at that moment. Any thread; reads on `q`.
  func logSystemPower(sleeping: Bool) {
    q.async {
      if sleeping { acuLog("power: will sleep (system-awake assertion held: \(self.systemHold != 0 ? "yes" : "no"), clients \(self.clients.count))") }
      else { acuLog("power: did wake (clients \(self.clients.count))") }
    }
  }

  // MARK: power assertion

  func setKeepAwake(_ on: Bool, source: String) {
    q.async {
      self.keepAwake = on
      acuLog("keep-awake: \(on ? "on" : "off") (\(source))")
      self.updateAssertion()
    }
  }

  // One assertion, re-created when its reason changes so `pmset -g assertions` shows why it is held.
  private func updateAssertion() {
    let want = keepAwake ? "keep-awake" : ""
    guard want != assertionReason else { return }
    if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0; assertionReason = "" }
    if want.isEmpty { acuLog("power assertion: released"); return }
    let r = IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "acu-lux \(want)" as CFString, &assertion)
    if r != kIOReturnSuccess { acuLog("power assertion failed: \(r)"); assertion = 0; return }
    assertionReason = want
    acuLog("power assertion: held (\(want))")
  }

  // MARK: stats

  private func adaptDepth(vtAvg: Double, frames: Int) {
    if boostLeft > 0 {
      boostLeft -= 1
      if boostLeft == 0 { maxInFlight = baseInFlight; acuLog("encoder: in-flight depth back to \(baseInFlight)") }
    } else if frames >= 5 && vtAvg > slowVtMs {
      maxInFlight = boostInFlight; boostLeft = boostSeconds
      acuLog(String(format: "encoder: slow state (vt %.0f ms), in-flight depth %d for %d s", vtAvg, boostInFlight, boostSeconds))
    }
  }

  private func warmTick() {
    guard !codec.isProRes, !videoPaused, clients.contains(where: { $0.gotKey }), pending == nil, inFlight < maxInFlight, let l = last, !needKey else { return }
    guard DispatchTime.now().uptimeNanoseconds - lastSubmitNs >= UInt64(warmIntervalMs - 2) * 1_000_000 else { return }
    cWarm += 1
    encode(l.0, wallClockNs(), key: false)
  }

  // A candidate never reaches here. A flag server promotes without auth and logs the drop once.
  // Inject only for proof kind 1. No keyCode, characters or pointer coordinate in the log.
  // Button down/up edges log button name, named modifiers, click count and hold time; a drag with no matching down logs once.
  // A locked login session does not drop key, pointer or scroll. The plate is separate.
  private func noteInput(_ type: MessageType, _ payload: Data, _ c: NWConnection) {
    guard let i = clients.firstIndex(where: { $0.conn === c }) else { return }
    if !clients[i].inputAccepted {
      if !requireAuth, !clients[i].inputDropLogged {
        clients[i].inputDropLogged = true
        acuLog("input: dropped, auth required")
      }
      return
    }
    guard clients[i].proofKind == 1 else {
      if !clients[i].inputSecretLogged {
        clients[i].inputSecretLogged = true
        acuLog("input: dropped, control needs a stored secret")
      }
      return
    }
    guard injectionOpen(i) else { return }
    let injectStart = DispatchTime.now().uptimeNanoseconds
    defer {
      if type == .keyEvent || type == .pointerEvent || type == .scrollEvent {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - injectStart) / 1e6
        injectN += 1; injectMsSum += ms; injectMsMax = max(injectMsMax, ms)
      }
    }
    switch type {
    case .keyEvent: declareClientActivity("keys")
    case .pointerEvent: declareClientActivity("pointer")
    case .scrollEvent: declareClientActivity("scroll")
    default: break
    }
    switch type {
    case .keyEvent:
      guard let msg = KeyEventMessage(payload: payload) else { logInputBad(i, \.inputBadKey, "key"); return }
      if msg.phase != KeyEventMessage.flags, msg.keyCode == 57 || msg.keyCode == 63 {
        logInputBad(i, \.inputBadKey, "key")
        return
      }
      let isDown = msg.phase == KeyEventMessage.down
      let secure = isDown && InputInject.secureInputEnabled()  // read once per key-down
      if isDown, !secure { flushSecureKeys() }
      guard InputInject.postKey(msg, secure: secure) else { logInjectFail(i, "event"); return }
      clients[i].held.notePosted(msg)
      noteInputAccepted(i)
      inputKeys += 1
      if isDown, keyPendingNs == nil { keyPendingNs = DispatchTime.now().uptimeNanoseconds }
      if secure {
        secureKeys += 1
        if !msg.text.unicodeScalars.allSatisfy(\.isASCII) { secureNonASCIIKeys += 1 }  // counts only, never the characters
      }
      if isDown, screenState == .locked {
        if lockedKeys == 0 { acuLog("server input: keys while locked, secure input \(secure ? "on" : "off")") }
        lockedKeys += 1
      }
    case .pointerEvent:
      guard let msg = PointerEventMessage(payload: payload) else { logInputBad(i, \.inputBadPointer, "pointer"); return }
      guard InputInject.postPointer(msg, streamW: width, streamH: height, display: inputDisplayID) else {
        logInjectFail(i, inputDisplayID == 0 || width <= 0 || height <= 0 ? "no display" : "event")
        return
      }
      for line in clients[i].held.notePosted(msg) { acuLog(line) }
      inputButtons.note(msg)
      noteInputAccepted(i)
      inputPointer += 1
    case .scrollEvent:
      guard let msg = ScrollEventMessage(payload: payload) else { logInputBad(i, \.inputBadScroll, "scroll"); return }
      let posted = InputInject.postScroll(msg)
      if posted.phaseDropped, !clients[i].inputScrollPhaseLogged {
        clients[i].inputScrollPhaseLogged = true
        acuLog("input: scroll phase dropped")
      }
      guard posted.posted else { logInjectFail(i, "event"); return }
      noteInputAccepted(i)
      inputScroll += 1
    case .systemAction:
      // Same gates as the other input: stored secret, Accessibility (a hotkey combo is posted). One line per action: what ran and by which route.
      guard SystemActionMessage(payload: payload) != nil else { logInputBad(i, \.inputBadAction, "system action"); return }
      declareClientActivity("action")
      SpotlightAction.perform { line in acuLog(line) }
      noteInputAccepted(i)
    case .textPaste:
      guard textPasteAllowed else { acuLog("input: dictation rejected, session locked, asleep or secure"); return }
      guard let focus = TextPasteFocus.current() else { acuLog("input: dictation rejected, focus unavailable"); return }
      guard let msg = TextPasteMessage(payload: payload) else { acuLog("input: dictation rejected, malformed or oversized wire text"); return }
      let result = DictationDelivery.production(msg.text, to: focus, allowsDelivery: { [self] in textPasteAllowed })
      switch result {
      case .inserted(let route):
        noteInputAccepted(i)
        if route == "accessibility" {
          acuLog("input: dictation accessibility replacement accepted; insertion unconfirmed")
        } else {
          acuLog("input: dictation Unicode events posted to PID; insertion unconfirmed")
        }
      case .rejected(let reason):
        acuLog("input: dictation rejected, \(reason)")
      case .partial:
        acuLog("input: dictation partially posted before focus or event failure; not retried")
      }
    case .inputSource:
      guard let msg = InputSourceMessage(payload: payload) else { logInputBad(i, \.inputBadSource, "source"); return }
      noteInputAccepted(i)
      guard clients[i].inputSourceID != msg.id else { return }
      clients[i].inputSourceID = msg.id
      acuLog("input: source \(msg.id)")
      let sourceID = msg.id
      let conn = c
      InputInject.selectSourceOnMain(sourceID) { [weak self] ok in
        self?.q.async { [weak self] in
          guard let self, let i = self.clients.firstIndex(where: { $0.conn === conn }) else { return }
          if !ok, self.clients[i].inputSourceFailedID != sourceID {
            self.clients[i].inputSourceFailedID = sourceID
            acuLog("input: source failed \(sourceID)")
          }
        }
      }
    default: break
    }
  }

  // Prompt once, on the first event, and only after the proof gate. Later events recheck without prompting.
  private func injectionOpen(_ i: Int) -> Bool {
    if InputInject.trusted(prompt: false) {
      clients[i].inputHold = false
      return true
    }
    if clients[i].inputHold { return false }
    if !clients[i].inputPrompted {
      clients[i].inputPrompted = true
      _ = InputInject.trusted(prompt: true)
      if InputInject.trusted(prompt: false) { return true }
    }
    clients[i].inputHold = true
    logInjectFail(i, "not trusted")
    return false
  }

  // Posted CGEvents do not wake a sleeping display, so input declares user activity first, like `caffeinate -u`.
  // At most once a second; it also resets the idle timer, as local input would. While the display is asleep the request
  // is logged once and its result once (awake, or still asleep after 5 s); a later input starts a new episode (awake means
  // `screenState` left `.asleep` (the screensDidWake edge) and the main display reads awake; the lines carry the display flags).
  // `screenState` is written on `q` (`noteScreenLock`) and this runs on `q`.
  // `described` is true for input kinds (`keys`, shown in parentheses after "client input"); false when `kind` is itself the trigger
  // name (`client visible`), which then also labels the result line.
  private func declareClientActivity(_ kind: String, described: Bool = true) {
    let now = Date()
    let asleep = screenState == .asleep || CGDisplayIsAsleep(CGMainDisplayID()) != 0
    let startsEpisode = asleep && wakeEpisode == nil
    if startsEpisode { wakeEpisode = now; wakeEpisodeTrigger = described ? "client input" : kind }
    if now.timeIntervalSince(lastActivity) >= 1 {
      lastActivity = now
      let activityStart = DispatchTime.now().uptimeNanoseconds
      let r = IOPMAssertionDeclareUserActivity("acu-lux client input" as CFString, kIOPMUserActiveLocal, &activityAssertion)
      activityMsMax = max(activityMsMax, Double(DispatchTime.now().uptimeNanoseconds - activityStart) / 1e6)
      activityRC = r
      if r != kIOReturnSuccess {
        acuLog("display: user activity failed (\(r))")
        activityAssertion = 0
      }
    }
    if startsEpisode {
      wakeEpisodeRC = activityRC.map { String(format: "0x%x", UInt32(bitPattern: $0)) } ?? "none"
      acuLog("display: wake requested by \(described ? "client input (\(kind))" : kind) \(wakeFields())")
      watchWake(started: now)
    }
  }

  private func wakeFields() -> String {
    "screen=\(screenState.logName) \(displaySummary()) activity=\(wakeEpisodeRC)"
  }

  private func watchWake(started: Date) {
    q.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self, self.wakeEpisode == started else { return }
      let ms = Int(Date().timeIntervalSince(started) * 1000)
      if self.screenState != .asleep, CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
        self.wakeEpisode = nil
        acuLog("display: awake after \(ms) ms \(self.wakeFields())")
      } else if ms >= 5000 {
        self.wakeEpisode = nil
        acuLog("display: still asleep \(ms) ms after \(self.wakeEpisodeTrigger) \(self.wakeFields())")
      } else {
        self.watchWake(started: started)
      }
    }
  }

  private func logInjectFail(_ i: Int, _ reason: String) {
    guard !clients[i].inputInjectFailed else { return }
    clients[i].inputInjectFailed = true
    acuLog("input: injection failed (\(reason))")
  }

  private func noteInputAccepted(_ i: Int) {
    guard !clients[i].inputCaptureLogged else { return }
    clients[i].inputCaptureLogged = true
    acuLog("input: capture accepted")
  }

  private func logInputBad(_ i: Int, _ field: WritableKeyPath<LiveClient, Bool>, _ what: String) {
    guard !clients[i][keyPath: field] else { return }
    clients[i][keyPath: field] = true
    acuLog("input: bad \(what)")
  }

  func startStats() {
    let w = DispatchSource.makeTimerSource(queue: q)
    w.schedule(deadline: .now() + 1, repeating: .milliseconds(warmIntervalMs))
    w.setEventHandler { [self] in warmTick() }
    w.resume()
    warmTimer = w
    refreshRemembered()
    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now() + 1, repeating: 1)
    t.setEventHandler { [self] in
      if !clients.isEmpty {
        let avg = cEncoded > 0 ? encMsSum / Double(cEncoded) : 0
        let sAvg = cSent > 0 ? sendMsSum / Double(cSent) : 0
        let ud = udp?.takeDgrams() ?? 0
        let lastSeq = udpSeq == 0 ? "-" : "\(udpSeq &- 1)"
        let udpPart = udpTarget != nil ? ", udp \(ud) dgrams/s, last seq \(lastSeq)" + (cUdpFail > 0 ? ", sendto errors \(cUdpFail) (last errno \(udp?.lastErrno ?? 0))" : "") : ""
        let skipParts = clients.compactMap { cl -> String? in cl.skippedSec > 0 ? "\(cl.info.endpoint)=\(cl.skippedSec)" : nil }
        let clientSkip = skipParts.isEmpty ? "" : ", client-skipped " + skipParts.joined(separator: " ")
        if udpTarget != nil, udpSeq > 0, connReady, let c = clients.first(where: { $0.offeredUdp })?.conn {  // The UDP client compares it with the frames it completed
          let s = udpSeq &- 1
          c.send(content: wireMessage(.udpProgress, Data([UInt8(s >> 24), UInt8(s >> 16 & 0xff), UInt8(s >> 8 & 0xff), UInt8(s & 0xff)])), completion: .contentProcessed { _ in })
        }
        acuLog(String(format: "stats: captured %d fps, encoded %d fps, skipped %d, %.1f Mbit/s, vt %.1f/%.1f ms avg/max, send %.1f/%.1f ms avg/max, biggest %d KB, in-flight max %d of %d, keep-warm %d",
                      cCaptured, cEncoded, cSkipped, Double(cBytes) * 8 / 1e6, avg, encMsMax, sAvg, sendMsMax, cBiggest / 1024, cInFlightMax, maxInFlight, cWarm) + udpPart + clientSkip)
        cUdpFail = 0
        adaptDepth(vtAvg: avg, frames: cEncoded)
      }
      sweepPairing()
      publishSnapshot()
      cInFlightMax = inFlight
      cCaptured = 0; cEncoded = 0; cSkipped = 0; cBytes = 0; cBiggest = 0; encMsSum = 0; encMsMax = 0
      sendMsSum = 0; sendMsMax = 0; cSent = 0; cWarm = 0
      if inputKeys > 0 || inputPointer > 0 || inputScroll > 0 {
        acuLog(String(format: "input: keys %d pointer %d scroll %d, inject avg/max %.1f/%.1f ms, activity max %.1f ms", inputKeys, inputPointer, inputScroll,
                      injectN > 0 ? injectMsSum / Double(injectN) : 0, injectMsMax, activityMsMax)
               + inputButtons.suffix
               + (k2fN > 0 ? String(format: ", key to frame avg/max %.1f/%.1f ms (n %d)", k2fSum / Double(k2fN), k2fMax, k2fN) : ""))
      }
      inputKeys = 0; inputPointer = 0; inputScroll = 0; inputButtons = ButtonTally()
      injectN = 0; injectMsSum = 0; injectMsMax = 0; activityMsMax = 0
      k2fN = 0; k2fSum = 0; k2fMax = 0
      for i in clients.indices { clients[i].skippedSec = 0 }
    }
    t.resume()
    statsTimer = t
    let idle = DispatchSource.makeTimerSource(queue: q)
    idle.schedule(deadline: .now() + 600, repeating: 600)
    idle.setEventHandler { [self] in
      if clients.isEmpty { acuLog("idle: no client, keep-awake \(keepAwake ? "on" : "off"), captured \(cIdleCaptured) frames in the last 10 min") }
      cIdleCaptured = 0
    }
    idle.resume()
    idleTimer = idle
    startScreenLockPoll()
  }

  // Main queue. Reads one key and releases the dictionary. A still picture is not a lock.
  private func sessionScreenIsLocked() -> Bool {
    guard let dict = CGSSessionCopyCurrentSessionProperties()?.takeRetainedValue() else { return false }
    return (dict as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool ?? false
  }

  // On q. A paste needs a fresh session check as well as an unlocked sample from the screen poll.
  private var textPasteAllowed: Bool {
    guard !dead, screenLockKnown, screenState == .unlocked,
          CGDisplayIsAsleep(CGMainDisplayID()) == 0, !InputInject.secureInputEnabled(),
          let session = CGSSessionCopyCurrentSessionProperties()?.takeRetainedValue() else { return false }
    return (session as NSDictionary)["CGSSessionScreenIsLocked"] as? Bool != true
  }

  // Main queue. Asleep wins: loginwindow sets CGSSessionScreenIsLocked on display sleep even inside the password grace period.
  private func derivedScreenState() -> ScreenState {
    if displayAsleep { return .asleep }
    return sessionScreenIsLocked() ? .locked : .unlocked
  }

  private func startScreenLockPoll() {
    displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
    let nc = NSWorkspace.shared.notificationCenter
    screenSleepObservers = [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)].map { (name, asleep) in
      nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.displayAsleep = asleep
        self?.pollScreenLock()
      }
    }
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now(), repeating: 1)
    t.setEventHandler { [weak self] in self?.pollScreenLock() }
    t.resume()
    screenLockTimer = t
  }

  private func pollScreenLock() {
    let state = derivedScreenState()
    if screenLockSeen == state { return }
    let first = screenLockSeen == nil
    screenLockSeen = state
    q.async { [weak self] in self?.noteScreenLock(state, first: first) }
  }

  // On `q`. The first unlocked sample is not an edge. A later edge is one log line and one send to each live client.
  private func noteScreenLock(_ state: ScreenState, first: Bool) {
    if dead { return }
    screenLockKnown = true
    if first && state == .unlocked {
      screenState = .unlocked
      return
    }
    if !first && state == screenState { return }
    screenState = state
    if state == .unlocked, lockedKeys > 0 {
      acuLog("screen: unlocked, \(lockedKeys) keys injected while locked")
    } else {
      acuLog("screen: \(state.logName)")
    }
    if state == .unlocked { lockedKeys = 0 }
    if state == .unlocked { flushSecureKeys() }
    sendScreenLock(state, to: nil)
  }

  // On `q`. One line per secure stretch, at its end (the next key-down with secure input off) or at `screen: unlocked`.
  // The input source is read on the main queue. Counts only: the characters are a password.
  private func flushSecureKeys() {
    guard secureKeys > 0 else { return }
    let posted = secureKeys, nonASCII = secureNonASCIIKeys
    secureKeys = 0
    secureNonASCIIKeys = 0
    DispatchQueue.main.async {
      let source = InputInject.currentSourceID() ?? "unknown"
      acuLog("server input: secure input, \(posted) key-downs posted without unicode, \(nonASCII) had non-ASCII MacBook text, mini input source \(source)")
    }
  }

  private func tellScreenLock(_ c: NWConnection) {
    guard screenLockKnown, screenState != .unlocked else { return }
    sendScreenLock(screenState, to: c)
    acuLog("screen: \(screenState.logName), telling \(c.endpoint)")
  }

  private func sendScreenLock(_ state: ScreenState, to conn: NWConnection?) {
    guard connReady else { return }
    let wire = wireMessage(.screenLock, Data([state.rawValue]))
    let targets: [NWConnection]
    if let conn {
      guard clients.contains(where: { $0.conn === conn }) else { return }
      targets = [conn]
    } else {
      targets = clients.map(\.conn)
    }
    for c in targets { c.send(content: wire, completion: .contentProcessed { _ in }) }
  }
}
