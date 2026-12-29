import Foundation

// UDP video. Control stays on TCP. Datagrams carry a `.frame` payload for whichever codec is in use. Datagram: magic(1) seq(4 BE) index(2 BE) count(2 BE) + a chunk of the exact `.frame` message payload.
// Client hello datagram: helloMagic + the 8-byte token from `udpOffer`.
public enum UdpVideo {
  public static let magic: UInt8 = 0xA1, helloMagic: UInt8 = 0xA0
  public static let headerSize = 9, tokenSize = 8
  // macOS caps a datagram at net.inet.udp.maxdgram (9216 here, root to raise); a larger sendto fails with EMSGSIZE.
  public static let defaultPayload = 8192, maxPayload = 9216 - 9
  public static let helloInterval = 0.2, helloTimeout = 2.0
}

public struct UdpOfferMessage {
  public var port: UInt16, token: Data
  public init(port: UInt16, token: Data) { self.port = port; self.token = token }
  public func payload() -> Data { var d = Data(); d.appendBE(port); d.append(token); return d }
  public init?(payload p: Data) {
    guard p.count == 2 + UdpVideo.tokenSize else { return nil }
    self.init(port: UInt16(p[p.startIndex]) << 8 | UInt16(p[p.startIndex + 1]), token: p.subdata(in: p.startIndex + 2..<p.endIndex))
  }
}

public func randomToken() -> Data { Data((0..<UdpVideo.tokenSize).map { _ in UInt8.random(in: 0...255) }) }

// Numeric host (IPv6 scope "%en5" kept) + port -> sockaddr; `ifName` supplies the scope of a link-local IPv6 address that has none.
public func resolveNumeric(host: String, port: UInt16, ifName: String?) -> (sockaddr_storage, Int32)? {
  var hints = addrinfo(); hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV; hints.ai_socktype = SOCK_DGRAM
  let h = host.contains(":") ? host : String(host.split(separator: "%").first ?? Substring(host))
  var res: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo(h, String(port), &hints, &res) == 0, let ai = res else { return nil }
  defer { freeaddrinfo(res) }
  var ss = sockaddr_storage()
  memcpy(&ss, ai.pointee.ai_addr, Int(ai.pointee.ai_addrlen))
  if ai.pointee.ai_family == AF_INET6, let ifName {
    withUnsafeMutablePointer(to: &ss) {
      $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
        if p.pointee.sin6_scope_id == 0, p.pointee.sin6_addr.__u6_addr.__u6_addr8.0 == 0xfe { p.pointee.sin6_scope_id = if_nametoindex(ifName) }
      }
    }
  }
  return (ss, ai.pointee.ai_family)
}

public func describeSockaddr(_ ss: sockaddr_storage) -> String {
  var ss = ss
  var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), serv = [CChar](repeating: 0, count: 16)
  let len = socklen_t(ss.ss_len)
  let r = withUnsafePointer(to: &ss) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, len, &host, socklen_t(host.count), &serv, 16, NI_NUMERICHOST | NI_NUMERICSERV) }
  }
  return r == 0 ? "\(String(cString: host)):\(String(cString: serv))" : "?"
}

// Largest SO_RCVBUF/SO_SNDBUF the kernel accepts, starting at `want` and halving; returns the value read back.
@discardableResult public func setBuffer(_ fd: Int32, _ opt: Int32, want: Int) -> Int {
  var v = want
  while v >= 64 * 1024 {
    var x = Int32(v)
    if setsockopt(fd, SOL_SOCKET, opt, &x, socklen_t(MemoryLayout<Int32>.size)) == 0 { break }
    v /= 2
  }
  var got: Int32 = 0
  var len = socklen_t(MemoryLayout<Int32>.size)
  getsockopt(fd, SOL_SOCKET, opt, &got, &len)
  return Int(got)
}

public func writeUdpHeader(_ p: UnsafeMutablePointer<UInt8>, seq: UInt32, index: UInt16, count: UInt16) {
  p[0] = UdpVideo.magic
  p[1] = UInt8(seq >> 24); p[2] = UInt8(seq >> 16 & 0xff); p[3] = UInt8(seq >> 8 & 0xff); p[4] = UInt8(seq & 0xff)
  p[5] = UInt8(index >> 8); p[6] = UInt8(index & 0xff); p[7] = UInt8(count >> 8); p[8] = UInt8(count & 0xff)
}

// Reassembles frame payloads; at most 2 frames in progress. A completed frame drops every older incomplete one, and anything not newer than
// the last delivered frame is ignored. Not thread-safe: one queue owns it.
// Each frame is one flat buffer filled at index * chunkSize (chunkSize = the size of any non-last fragment); per-fragment arrays made
// reassembly quadratic (measured: ~50 % of 10 MB frames dropped on loopback at 40k datagrams/s).
public final class UdpFrameAssembler {
  private final class Partial {
    let count: Int
    var chunkSize = 0, have = 0, lastLen = -1
    var buf = Data()
    var lastChunk: Data?  // the last fragment, when it arrives before chunkSize is known
    var seen: [Bool]
    init(count: Int) { self.count = count; seen = [Bool](repeating: false, count: count) }
  }
  private var partial: [UInt32: Partial] = [:]
  private var lastDelivered: UInt32?
  private var ok = 0, evicted = 0, gaps = 0, ignored = 0
  public init() {}
  private func older(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }
  public func reset() { partial = [:]; lastDelivered = nil }
  // Per-interval counters: `evicted` = incomplete frames given up; `gaps` = frames skipped between two deliveries that were not partials dropped by the same delivery
  // (a frame of which no datagram arrived, or a partial already evicted for a free slot, which `evicted` counted too); `ignored` = datagrams not used (late/duplicate frame, duplicate fragment, no free slot, malformed).
  public func takeCounts() -> (ok: Int, evicted: Int, gaps: Int, ignored: Int) {
    defer { ok = 0; evicted = 0; gaps = 0; ignored = 0 }
    return (ok, evicted, gaps, ignored)
  }
  public var reassembling: Int { partial.count }
  public var lastSeq: UInt32? { lastDelivered }

  // `d` is one whole datagram. Returns the frame payload when it completes.
  public func add(_ d: UnsafeRawBufferPointer) -> Data? {
    guard d.count > UdpVideo.headerSize, d[0] == UdpVideo.magic else { return nil }
    let seq = UInt32(d[1]) << 24 | UInt32(d[2]) << 16 | UInt32(d[3]) << 8 | UInt32(d[4])
    let idx = Int(d[5]) << 8 | Int(d[6]), cnt = Int(d[7]) << 8 | Int(d[8])
    guard cnt > 0, idx < cnt else { return nil }
    if let l = lastDelivered, !older(l, seq) { ignored += 1; return nil }  // late or duplicate
    let body = UnsafeRawBufferPointer(rebasing: d[UdpVideo.headerSize...])
    if cnt == 1 { return finish(seq, Data(body)) }
    let p: Partial
    if let e = partial[seq] { p = e } else {
      if partial.count >= 2 {
        let oldest = partial.keys.min(by: { older($0, $1) })!
        if older(oldest, seq) { partial[oldest] = nil; evicted += 1 } else { ignored += 1; return nil }  // both slots hold newer frames
      }
      p = Partial(count: cnt)
      partial[seq] = p
    }
    guard p.count == cnt, !p.seen[idx] else { ignored += 1; return nil }
    if idx == cnt - 1 {
      p.lastLen = body.count
      if p.chunkSize == 0 { p.lastChunk = Data(body) } else { place(p, idx, body) }
    } else {
      if p.chunkSize == 0 {
        p.chunkSize = body.count
        p.buf = Data(count: cnt * p.chunkSize)
        if let l = p.lastChunk { l.withUnsafeBytes { place(p, cnt - 1, $0) }; p.lastChunk = nil }
      }
      guard body.count == p.chunkSize else { ignored += 1; return nil }
      place(p, idx, body)
    }
    p.seen[idx] = true; p.have += 1
    if p.have == cnt {
      partial[seq] = nil
      p.buf.count = (cnt - 1) * p.chunkSize + p.lastLen
      return finish(seq, p.buf)
    }
    return nil
  }

  private func place(_ p: Partial, _ idx: Int, _ body: UnsafeRawBufferPointer) {
    let o = idx * p.chunkSize
    let n = min(body.count, p.buf.count - o)
    guard n > 0 else { return }
    p.buf.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + o, body.baseAddress!, n) }
  }

  private func finish(_ seq: UInt32, _ frame: Data) -> Data {
    var dropped = 0
    for k in Array(partial.keys) where older(k, seq) { partial[k] = nil; dropped += 1 }
    evicted += dropped
    if let l = lastDelivered { gaps += max(0, Int(seq &- l &- 1) - dropped) }  // seq is newer than l here (add() ignored the rest)
    lastDelivered = seq; ok += 1
    return frame
  }
}
