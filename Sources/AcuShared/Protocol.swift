import Foundation

public enum Acu {
  public static let bonjourType = "_acu-lux._tcp"
  public static let defaultPort: UInt16 = 47800
}

// Wire framing: 4-byte big-endian length N, then N bytes = 1-byte type + payload.
public enum MessageType: UInt8 {
  case format = 1  // HEVC parameter sets + frame size, sent before every keyframe
  case log = 3     // client -> server: UTF-8 log lines separated by "\n"
  case inputState = 4  // server -> client: InputStateMessage.
  case cursor = 5      // server -> client: CursorMessage (position, visibility, shape id)
  case cursorShape = 6  // server -> client: CursorShapeMessage (id, hotspot, PNG), sent before the first cursor of a connection
  case formatV2 = 7  // server -> client: codec FourCC + frame size (+ optional parameter sets); sent instead of `format` in ProRes mode.
  case viewState = 8 // client -> server: 1 byte, 1 = stream window visible, 0 = hidden. The server sends no video while hidden; assumed visible at each new connection.
  case serverInfo = 9  // server -> client: UTF-8 BuildInfo display string of the server, sent right after the client is promoted
  case udpOffer = 10  // server -> client: UDP port (u16 BE) + 8-byte token; `.frame` payloads of either codec then travel as UDP datagrams once the client answers with a hello datagram (UdpVideo.swift). Parameter sets stay on TCP. Older clients skip the unknown type and stay on TCP.
  case udpProgress = 11  // server -> client, once per second while frames go over UDP: u32 BE seq of the last frame sent. The client compares it with the frames it completed.
  case transportSwitch = 12  // client -> server, 1 byte: 0 = tcp (client request), 1 = udp (server re-offers: new token, hello rule as at connect), 2 = tcp because udp stalled, 3 = tcp because no udp video arrived within the hello timeout, 4 = stay on UDP and request a keyframe (an evicted frame). 0/2/3 clear the server's UDP target. 4 does not.
  case displaySize = 13  // client -> server: four big-endian UInt16, pixel width, pixel height, point width, point height. A UI server resizes; a flag server ignores it. Unknown types are still skipped.
  case displaySizeResult = 14  // server -> client: requested px, applied px/pt, then a UTF-8 reason (empty when applied). MessageParser drops a type byte it does not know, so an older client skips this.
  case bye = 15  // server -> client: UTF-8 reason, sent to each live client before the connection is cancelled. `server stopped: <reason>` (Stop, settings apply), `server quitting` (process exit), `byeReplacedBySameClient`. MessageParser drops a type byte it does not know, so an older client skips this and sees only the close. Not an auth result.
  case authHello = 16       // client -> server: version u8 = 1, clientId 16, X25519 public 32, nameLen u8 + name UTF-8 (≤ 64). Sent right after the .log hello.
  case authChallenge = 17   // server -> client: serverId 16, nonce 32, X25519 public 32, trustedLink u8. The byte stays on the wire and is always 0; the client ignores it. A flag server never sends it.
  case authProof = 18       // client -> server: kind u8 (0 none, 1 secret MAC, 2 legacy trusted-link, 3 code MAC). Kinds 1 and 3 carry a 32-byte HMAC. A current client never sends kind 2; the server treats kind 2 as kind 0.
  case authResult = 19      // server -> client: code u8, flags u8 (bit 0 paired now), value u16 BE, then a UTF-8 reason. A non-zero code closes the connection after the send. A rejection is this message, never `bye`.
  case keyEvent = 20        // client -> server: phase u8 (1 down, 2 up, 3 flags), keyCode u16 BE, modifierFlags u64 BE, then u16 BE byte count + UTF-8 text (the MacBook's characters; empty on up and flags). An 11-byte body is an older client with no text. Caps Lock is phase 3, never a down/up of keyCode 57.
  case pointerEvent = 21    // client -> server: kind u8 (1 move, 2 down, 3 up, 4 drag), button u8 (0 left, 1 right, 2 other), clickCount u8, x u16 BE, y u16 BE. Stream pixels, origin top-left of the picture, y down.
  case scrollEvent = 22     // client -> server: deltaX f32 BE, deltaY f32 BE, phase u8, momentumPhase u8. Deltas are `scrollingDeltaX/Y` (precise when the event says so).
  case inputSource = 23     // client -> server: UInt32 BE byte count + UTF-8 TIS id, same length prefix as parameter sets. 1...256 bytes. Empty is not sent.
  case screenLock = 24      // server -> client: 1 byte, a `ScreenState` raw value: 0 unlocked, 1 login session locked (display awake, lock screen up), 2 display asleep (a password may or may not be asked on wake). The last frame is not a live desktop in 1 and 2. An unknown type is skipped, so an older client ignores this; an older client also ignores byte 2 and keeps its last state.
  case systemAction = 25    // client -> server: 1 byte, a `SystemActionMessage` action (1 = open Spotlight on the mini). The client does not know the mini's hotkey settings, so it names the action and the server resolves how. An older server skips the unknown type.
  case textPaste = 26       // client -> server: plain UTF-8 only; one bounded user-initiated paste over TCP.
  case frame = 2 // flags(1) + capture wall-clock ns (8, BE) + length-prefixed NAL units as VideoToolbox produced them
}

// Keep paste payloads bounded and reject malformed UTF-8 and empty input before any server-side pasteboard work.
public struct TextPasteMessage: Equatable {
  public static let maxBytes = Pairing.maxMessageLength - 1
  public let text: String
  public init?(text: String) {
    guard !text.isEmpty, text.utf8.count <= Self.maxBytes else { return nil }
    self.text = text
  }
  public init?(payload: Data) {
    guard !payload.isEmpty, payload.count <= Self.maxBytes,
          let text = String(data: payload, encoding: .utf8), !text.isEmpty else { return nil }
    self.text = text
  }
  public func payload() -> Data { Data(text.utf8) }
}

// Exact `bye` payload when promote supersedes another socket with this clientId. Server, client and the menu compare this string.
public let byeReplacedBySameClient = "replaced by same client"

extension Data {
  mutating func appendBE<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}

public func wireMessage(_ type: MessageType, _ payload: Data) -> Data {
  var d = Data(capacity: payload.count + 5)
  d.appendBE(UInt32(payload.count + 1))
  d.append(type.rawValue)
  d.append(payload)
  return d
}

// Codec of the stream. Raw values are the CMVideoCodecType FourCCs ('hvc1', 'ap4h', 'apch'), so both ends can pass them to CoreMedia as they are.
public enum VideoCodec: UInt32 {
  case hevc = 0x6876_6331
  case prores4444 = 0x6170_3468
  case prores422hq = 0x6170_6368
  public var isProRes: Bool { self != .hevc }
  public var label: String { switch self { case .hevc: "hevc"; case .prores4444: "prores 4444"; case .prores422hq: "prores 422hq" } }
  // Measured at 5120x2880: 9.88 MB for 4444, 6.38 MB for 422 HQ; scaled by pixel count.
  public func approxFrameMB(width: Int, height: Int) -> Double {
    let perFull: Double = self == .prores4444 ? 9.88 : self == .prores422hq ? 6.38 : 0
    return perFull * Double(width * height) / Double(5120 * 2880)
  }
}

public struct FormatV2Message {
  public var codec: UInt32, width: Int, height: Int
  public var parameterSets: [Data]  // empty for ProRes
  public init(codec: UInt32, width: Int, height: Int, parameterSets: [Data] = []) {
    self.codec = codec; self.width = width; self.height = height; self.parameterSets = parameterSets
  }
  public func payload() -> Data {
    var d = Data()
    d.appendBE(codec); d.appendBE(UInt32(width)); d.appendBE(UInt32(height)); d.append(UInt8(parameterSets.count))
    for p in parameterSets { d.appendBE(UInt32(p.count)); d.append(p) }
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let k = r.u32(), let w = r.u32(), let h = r.u32(), let c = r.u8() else { return nil }
    var sets: [Data] = []
    for _ in 0..<c { guard let l = r.u32(), let s = r.bytes(Int(l)) else { return nil }; sets.append(s) }
    self.init(codec: k, width: Int(w), height: Int(h), parameterSets: sets)
  }
}

// Client -> server. Points are the HiDPI point size: pixels / 2 keeps the @2x mode the server already uses.
public struct DisplaySizeMessage: Equatable {
  public var pixelWidth: UInt16, pixelHeight: UInt16, pointWidth: UInt16, pointHeight: UInt16
  public init(pixelWidth: UInt16, pixelHeight: UInt16, pointWidth: UInt16, pointHeight: UInt16) {
    self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.pointWidth = pointWidth; self.pointHeight = pointHeight
  }
  public func payload() -> Data {
    var d = Data(capacity: 8)
    d.appendBE(pixelWidth); d.appendBE(pixelHeight); d.appendBE(pointWidth); d.appendBE(pointHeight)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let pw = r.u16(), let ph = r.u16(), let tw = r.u16(), let th = r.u16() else { return nil }
    self.init(pixelWidth: pw, pixelHeight: ph, pointWidth: tw, pointHeight: th)
  }
}

// Server -> client, one per handled displaySize. `reason` is empty when the requested pixels were applied.
// Reasons: "not applied: mode came back WxH", "rejected: out of range", "ignored: flag launch",
// "ignored: more than one client", "apply failed", "encoder setup failed".
public struct DisplaySizeResultMessage: Equatable {
  public var pixelWidth: UInt16, pixelHeight: UInt16
  public var appliedPixelWidth: UInt16, appliedPixelHeight: UInt16
  public var appliedPointWidth: UInt16, appliedPointHeight: UInt16
  public var reason: String
  public init(pixelWidth: UInt16, pixelHeight: UInt16, appliedPixelWidth: UInt16, appliedPixelHeight: UInt16, appliedPointWidth: UInt16, appliedPointHeight: UInt16, reason: String) {
    self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
    self.appliedPixelWidth = appliedPixelWidth; self.appliedPixelHeight = appliedPixelHeight
    self.appliedPointWidth = appliedPointWidth; self.appliedPointHeight = appliedPointHeight
    self.reason = reason
  }
  public func payload() -> Data {
    var d = Data(capacity: 12 + reason.utf8.count)
    d.appendBE(pixelWidth); d.appendBE(pixelHeight)
    d.appendBE(appliedPixelWidth); d.appendBE(appliedPixelHeight)
    d.appendBE(appliedPointWidth); d.appendBE(appliedPointHeight)
    d.append(Data(reason.utf8))
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let pw = r.u16(), let ph = r.u16(), let aw = r.u16(), let ah = r.u16(), let tw = r.u16(), let th = r.u16() else { return nil }
    guard let reason = String(data: r.rest(), encoding: .utf8) else { return nil }
    self.init(pixelWidth: pw, pixelHeight: ph, appliedPixelWidth: aw, appliedPixelHeight: ah, appliedPointWidth: tw, appliedPointHeight: th, reason: reason)
  }
}

public struct FormatMessage {
  public var width: Int, height: Int, nalLengthSize: Int
  public var parameterSets: [Data]  // VPS, SPS, PPS
  public init(width: Int, height: Int, nalLengthSize: Int, parameterSets: [Data]) {
    self.width = width; self.height = height; self.nalLengthSize = nalLengthSize; self.parameterSets = parameterSets
  }
  public func payload() -> Data {
    var d = Data()
    d.appendBE(UInt32(width)); d.appendBE(UInt32(height))
    d.append(UInt8(nalLengthSize)); d.append(UInt8(parameterSets.count))
    for p in parameterSets { d.appendBE(UInt32(p.count)); d.append(p) }
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let w = r.u32(), let h = r.u32(), let n = r.u8(), let c = r.u8() else { return nil }
    var sets: [Data] = []
    for _ in 0..<c { guard let l = r.u32(), let s = r.bytes(Int(l)) else { return nil }; sets.append(s) }
    self.init(width: Int(w), height: Int(h), nalLengthSize: Int(n), parameterSets: sets)
  }
}

public struct FrameMessage {
  public var isKeyframe: Bool
  public var captureNs: UInt64
  public var data: Data
  public init(isKeyframe: Bool, captureNs: UInt64, data: Data) { self.isKeyframe = isKeyframe; self.captureNs = captureNs; self.data = data }
  public func payload() -> Data {
    var d = Data(capacity: data.count + 9)
    d.append(isKeyframe ? 1 : 0); d.appendBE(captureNs); d.append(data)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let f = r.u8(), let ns = r.u64() else { return nil }
    self.init(isKeyframe: f & 1 != 0, captureNs: ns, data: r.rest())
  }
}

// Cursor position in the virtual display's points from its top-left; `dispW/dispH` is that display's size in points, so the client can
// relate points to stream pixels without knowing the HiDPI factor.
public struct CursorMessage: Equatable {
  public var x: Float, y: Float, dispW: Float, dispH: Float
  public var visible: Bool
  public var shapeId: UInt32
  public init(x: Float, y: Float, dispW: Float, dispH: Float, visible: Bool, shapeId: UInt32) {
    self.x = x; self.y = y; self.dispW = dispW; self.dispH = dispH; self.visible = visible; self.shapeId = shapeId
  }
  public func payload() -> Data {
    var d = Data(capacity: 21)
    d.appendBE(x.bitPattern); d.appendBE(y.bitPattern); d.appendBE(dispW.bitPattern); d.appendBE(dispH.bitPattern)
    d.append(visible ? 1 : 0); d.appendBE(shapeId)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let x = r.u32(), let y = r.u32(), let w = r.u32(), let h = r.u32(), let v = r.u8(), let s = r.u32() else { return nil }
    self.init(x: Float(bitPattern: x), y: Float(bitPattern: y), dispW: Float(bitPattern: w), dispH: Float(bitPattern: h), visible: v & 1 != 0, shapeId: s)
  }
}

// The image is PNG at 2x: its size in points is half its pixel size. The hotspot is in points from the image's top-left.
public struct CursorShapeMessage {
  public var id: UInt32
  public var hotX: Float, hotY: Float
  public var png: Data
  public init(id: UInt32, hotX: Float, hotY: Float, png: Data) { self.id = id; self.hotX = hotX; self.hotY = hotY; self.png = png }
  public func payload() -> Data {
    var d = Data(capacity: png.count + 12)
    d.appendBE(id); d.appendBE(hotX.bitPattern); d.appendBE(hotY.bitPattern); d.append(png)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let id = r.u32(), let x = r.u32(), let y = r.u32() else { return nil }
    self.init(id: id, hotX: Float(bitPattern: x), hotY: Float(bitPattern: y), png: r.rest())
  }
}

// Where the mini's input stands. Ages are relative ("seconds since"), so the client needs no clock sync; it ages them by the
// time since arrival. x/y: the mini's pointer in global points; pointerOnVirtual: that point lies on the virtual display.
// The server injects these when the connection's proof is a stored secret. A payload that fails `init?` is dropped, not a broken frame.
public struct KeyEventMessage: Equatable {
  public static let down: UInt8 = 1
  public static let up: UInt8 = 2
  public static let flags: UInt8 = 3
  public static let maxTextBytes = 1024
  public var phase: UInt8
  public var keyCode: UInt16
  public var modifierFlags: UInt64
  public var text: String
  public init(phase: UInt8, keyCode: UInt16, modifierFlags: UInt64, text: String = "") {
    self.phase = phase; self.keyCode = keyCode; self.modifierFlags = modifierFlags; self.text = text
  }
  public func payload() -> Data {
    let b = Data(text.utf8.prefix(Self.maxTextBytes))
    var d = Data(capacity: 13 + b.count)
    d.append(phase); d.appendBE(keyCode); d.appendBE(modifierFlags)
    d.appendBE(UInt16(b.count)); d.append(b)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let phase = r.u8(), let key = r.u16(), let flags = r.u64(), (1...3).contains(phase) else { return nil }
    let rest = r.rest()
    if rest.isEmpty { self.init(phase: phase, keyCode: key, modifierFlags: flags); return }
    var t = Reader(rest)
    guard let n = t.u16(), n <= UInt16(Self.maxTextBytes), let b = t.bytes(Int(n)), t.rest().isEmpty,
          let text = String(data: b, encoding: .utf8), text.utf8.count == Int(n) else { return nil }
    self.init(phase: phase, keyCode: key, modifierFlags: flags, text: text)
  }
}

public struct PointerEventMessage: Equatable {
  public static let move: UInt8 = 1
  public static let down: UInt8 = 2
  public static let up: UInt8 = 3
  public static let drag: UInt8 = 4
  public var kind: UInt8
  public var button: UInt8
  public var clickCount: UInt8
  public var x: UInt16
  public var y: UInt16
  public init(kind: UInt8, button: UInt8, clickCount: UInt8, x: UInt16, y: UInt16) {
    self.kind = kind; self.button = button; self.clickCount = clickCount; self.x = x; self.y = y
  }
  public func payload() -> Data {
    var d = Data(capacity: 7)
    d.append(kind); d.append(button); d.append(clickCount); d.appendBE(x); d.appendBE(y)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let kind = r.u8(), let button = r.u8(), let clicks = r.u8(), let x = r.u16(), let y = r.u16(), r.rest().isEmpty,
          (1...4).contains(kind), button <= 2 else { return nil }
    self.init(kind: kind, button: button, clickCount: clicks, x: x, y: y)
  }
}

public struct ScrollEventMessage: Equatable {
  public var deltaX: Float
  public var deltaY: Float
  public var phase: UInt8
  public var momentumPhase: UInt8
  public init(deltaX: Float, deltaY: Float, phase: UInt8, momentumPhase: UInt8) {
    self.deltaX = deltaX; self.deltaY = deltaY; self.phase = phase; self.momentumPhase = momentumPhase
  }
  public func payload() -> Data {
    var d = Data(capacity: 10)
    d.appendBE(deltaX.bitPattern); d.appendBE(deltaY.bitPattern); d.append(phase); d.append(momentumPhase)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let x = r.u32(), let y = r.u32(), let phase = r.u8(), let momentum = r.u8(), r.rest().isEmpty else { return nil }
    self.init(deltaX: Float(bitPattern: x), deltaY: Float(bitPattern: y), phase: phase, momentumPhase: momentum)
  }
}

// One action per message; `spotlight` is the MacBook trackpad's system pinch, taken by the client's gesture tap.
public struct SystemActionMessage: Equatable {
  public static let spotlight: UInt8 = 1
  public var action: UInt8
  public init(action: UInt8) { self.action = action }
  public func payload() -> Data { Data([action]) }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let a = r.u8(), r.rest().isEmpty, a == Self.spotlight else { return nil }
    self.init(action: a)
  }
}

public struct InputSourceMessage: Equatable {
  public static let maxBytes = 256
  public var id: String
  public init?(id: String) {
    let n = id.utf8.count
    guard n > 0, n <= Self.maxBytes else { return nil }
    self.id = id
  }
  public func payload() -> Data {
    let b = Data(id.utf8)
    var d = Data(capacity: 4 + b.count)
    d.appendBE(UInt32(b.count))
    d.append(b)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let n = r.u32(), n > 0, n <= UInt32(Self.maxBytes), let b = r.bytes(Int(n)), r.rest().isEmpty,
          let id = String(data: b, encoding: .utf8), id.utf8.count == Int(n) else { return nil }
    self.id = id
  }
}

public struct InputStateMessage: Equatable {
  public var pointerOnVirtual: Bool
  public var x: Int32, y: Int32
  public var secondsSinceMouse: Float, secondsSinceKey: Float
  public init(pointerOnVirtual: Bool, x: Int32, y: Int32, secondsSinceMouse: Float, secondsSinceKey: Float) {
    self.pointerOnVirtual = pointerOnVirtual; self.x = x; self.y = y; self.secondsSinceMouse = secondsSinceMouse; self.secondsSinceKey = secondsSinceKey
  }
  public func payload() -> Data {
    var d = Data(capacity: 17)
    d.append(pointerOnVirtual ? 1 : 0); d.appendBE(UInt32(bitPattern: x)); d.appendBE(UInt32(bitPattern: y))
    d.appendBE(secondsSinceMouse.bitPattern); d.appendBE(secondsSinceKey.bitPattern)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let v = r.u8(), let x = r.u32(), let y = r.u32(), let m = r.u32(), let k = r.u32() else { return nil }
    self.init(pointerOnVirtual: v & 1 != 0, x: Int32(bitPattern: x), y: Int32(bitPattern: y), secondsSinceMouse: Float(bitPattern: m), secondsSinceKey: Float(bitPattern: k))
  }
}

struct Reader {
  let d: Data; var o: Int
  init(_ d: Data) { self.d = d; o = d.startIndex }
  mutating func u8() -> UInt8? { guard o < d.endIndex else { return nil }; defer { o += 1 }; return d[o] }
  mutating func u16() -> UInt16? { guard let b = bytes(2) else { return nil }; return b.reduce(0) { $0 << 8 | UInt16($1) } }
  mutating func u32() -> UInt32? { guard let b = bytes(4) else { return nil }; return b.reduce(0) { $0 << 8 | UInt32($1) } }
  mutating func u64() -> UInt64? { guard let b = bytes(8) else { return nil }; return b.reduce(0) { $0 << 8 | UInt64($1) } }
  mutating func bytes(_ n: Int) -> Data? { guard o + n <= d.endIndex else { return nil }; defer { o += n }; return d.subdata(in: o..<o + n) }
  mutating func rest() -> Data { d.subdata(in: o..<d.endIndex) }
}

// Receive buffer with a read offset; compacted when the consumed prefix gets large.
public final class MessageParser {
  // 7680×4320 × (1_375_000/(1920×1080)) B/px ProRes 4444 = 22_000_000 B nominal; 128 MiB ≈ 6×. Too small drops real frames in a reconnect loop; too large only costs memory under attack.
  public static let clientMaxMessageLength = 128 << 20
  private var buf = Data()
  private var off = 0
  private let maxLength: Int?
  // Set when a length header exceeds `maxLength`. The frame is not consumed; the caller ends the connection.
  public private(set) var overflow = false
  public private(set) var overflowLength = 0
  // Set when the length header is 0. The 4-byte header is consumed; the caller ends the connection.
  public private(set) var malformed = false
  public init(maxMessageLength: Int? = nil) { maxLength = maxMessageLength }
  public func append(_ d: Data) { buf.append(d) }
  public func reset() { buf = Data(); off = 0; overflow = false; overflowLength = 0; malformed = false }
  public func next() -> (MessageType, Data)? {
    if overflow || malformed { return nil }
    while true {
      let avail = buf.count - off
      guard avail >= 4 else { return nil }
      let s = buf.startIndex + off
      let n = Int(buf[s]) << 24 | Int(buf[s + 1]) << 16 | Int(buf[s + 2]) << 8 | Int(buf[s + 3])
      if n < 1 { malformed = true; off += 4; return nil }
      if let maxLength, n > maxLength { overflow = true; overflowLength = n; return nil }
      guard avail >= 4 + n else { return nil }
      let t = buf[s + 4]
      let payload = buf.subdata(in: s + 5..<s + 4 + n)
      off += 4 + n
      if off > 1 << 22 { buf = Data(buf.subdata(in: buf.startIndex + off..<buf.endIndex)); off = 0 }
      if let type = MessageType(rawValue: t) { return (type, payload) }
    }
  }
}

private let logLock = NSLock()
private let logFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
public func acuLogSetup() { setvbuf(stdout, nil, _IOLBF, 0) }
// Called with every formatted line, after logLock is released (a sink that logs must not deadlock). Set once at startup.
public var acuLogSink: ((String) -> Void)?
public func acuLog(_ s: String) {
  logLock.lock()
  let line = "\(logFormatter.string(from: Date())) \(s)"
  print(line)
  logLock.unlock()
  acuLogSink?(line)
}
public func wallClockNs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1e9) }

// Screen state the server reports in the `screenLock` byte. Raw values are the wire values.
public enum ScreenState: UInt8 {
  case unlocked = 0
  case locked = 1
  case asleep = 2
  public var logName: String { switch self { case .unlocked: "unlocked"; case .locked: "locked"; case .asleep: "asleep" } }
}
