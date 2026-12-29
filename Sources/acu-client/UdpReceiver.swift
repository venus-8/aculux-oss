import AcuShared
import Foundation

// Client side of video over UDP. A connected UDP socket to the server's address: hello datagrams (token) every 200 ms until the first video
// datagram, at most 2 s; then reassembled frame payloads feed the decoder exactly like a TCP `.frame`.
final class UdpReceiver {
  private let q = DispatchQueue(label: "acu.udp.recv", qos: .userInitiated)
  private let asm = UdpFrameAssembler()
  private var fd: Int32 = -1
  private var source: DispatchSourceRead?
  private var timer: DispatchSourceTimer?
  private var statTimer: DispatchSourceTimer?
  private var stopped = false, gotVideo = false
  private var rcvbuf = 0
  private let token: Data, target: sockaddr_storage, family: Int32, stats: Stats, decoder: Decoder
  // Called (on this receiver's queue) when the receiver gave up before any video arrived (hello timeout); the owner tells the server.
  var onGiveUp: (() -> Void)?
  // Called once per tick (on this receiver's queue) when an incomplete frame was evicted. The owner hops; this does not stop UDP.
  var onEvicted: (() -> Void)?
  var onSilent: ((Int) -> Void)?  // Seconds of zero datagrams, once per episode (on q)
  private var silentRun = 0
  private static let silentLogAfter = 2

  // Read from other threads: frames completed since start, and whether the receiver is running (set in start(), cleared by teardown).
  private let lock = NSLock()
  private var okTotal = 0, aliveFlag = false
  var completed: Int { lock.lock(); defer { lock.unlock() }; return okTotal }
  var alive: Bool { lock.lock(); defer { lock.unlock() }; return aliveFlag }
  private func setAlive(_ v: Bool) { lock.lock(); aliveFlag = v; lock.unlock() }

  // Per-second counters (on q).
  private var dgrams = 0, bytes = 0, recvErrs = 0, lastErrno: Int32 = 0
  private var blackholeAt: DispatchTime?
  // Completed frames that arrive before the decoder can use them (`Decoder.udpGate`). HEVC also waits for a keyframe decoded since this receiver
  // started: a gap breaks the chain. `keyWanted`: the next tick asks the server for a keyframe (dropped hold, or this receiver started on a decoder that
  // already had a chain: only a keyframe over UDP releases it).
  private var held: [FrameMessage] = []
  private var keyWanted = false
  private let holdCap = 256
  private let baseKeys: Int
  private var kernelPrev: [String: UInt64] = [:]

  init?(host: String, port: UInt16, ifName: String?, token: Data, stats: Stats, decoder: Decoder) {
    guard let (ss, fam) = resolveNumeric(host: host, port: port, ifName: ifName) else { return nil }
    target = ss; family = fam; self.token = token; self.stats = stats; self.decoder = decoder
    baseKeys = decoder.keyframesDecoded
    keyWanted = baseKeys > 0 && decoder.udpGate(since: baseKeys) == .needKeyframe
  }

  func start() {
    setAlive(true)
    q.async { [self] in
      let s = socket(family, SOCK_DGRAM, 0)
      var ss = target
      let c = withUnsafePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { s >= 0 ? connect(s, $0, socklen_t(target.ss_len)) : -1 } }
      guard s >= 0, c == 0 else {
        let e = errno
        if s >= 0 { close(s) }
        acuLog("transport: tcp (udp socket failed, errno \(e))")
        stopped = true
        setAlive(false)
        onGiveUp?()
        return
      }
      fd = s
      _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
      rcvbuf = setBuffer(s, SO_RCVBUF, want: 16 << 20)
      if let v = ProcessInfo.processInfo.environment["ACU_TEST_UDP_BLACKHOLE_AFTER"], let sec = Double(v) {
        blackholeAt = .now() + sec
        acuLog("test: udp blackhole after \(sec) s")
      }
      logTunables()
      let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: q)
      src.setEventHandler { [self] in drain() }
      src.resume()
      source = src
      var hello = Data([UdpVideo.helloMagic]); hello.append(token)
      let started = DispatchTime.now()
      let t = DispatchSource.makeTimerSource(queue: q)
      t.schedule(deadline: .now(), repeating: UdpVideo.helloInterval)
      t.setEventHandler { [self] in
        if gotVideo || stopped { t.cancel(); return }
        if Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9 > UdpVideo.helloTimeout {
          t.cancel()
          acuLog("transport: tcp (server did not answer the udp hello within \(Int(UdpVideo.helloTimeout)) s)")
          teardown()
          onGiveUp?()
          return
        }
        hello.withUnsafeBytes { _ = send(s, $0.baseAddress!, hello.count, 0) }
      }
      t.resume()
      timer = t
      kernelPrev = kernelCounters()
      let st = DispatchSource.makeTimerSource(queue: q)
      st.schedule(deadline: .now() + 1, repeating: 1)
      st.setEventHandler { [self] in tick() }
      st.resume()
      statTimer = st
    }
  }

  func stop() { setAlive(false); q.async { [self] in stopped = true; teardown() } }

  private func teardown() {
    setAlive(false)
    timer?.cancel(); timer = nil
    statTimer?.cancel(); statTimer = nil
    source?.cancel(); source = nil
    if fd >= 0 { close(fd); fd = -1 }
    stats.setUdp(active: false)
    stats.setUdpLine("")
  }

  // Once at start: the socket buffer and the kernel limits that decide whether an 8 KB datagram (6 IP fragments at MTU 1500) survives.
  private func logTunables() {
    var parts = ["rcvbuf \(rcvbuf)"]
    for name in ["net.inet.udp.maxdgram", "net.inet6.ip6.maxfragpackets", "net.inet6.ip6.maxfrags", "net.inet.ip.maxfragpackets"] {
      if let v = sysctlInt(name) { parts.append("\(name) \(v)") }
    }
    for (n, v) in ipfmValues() { parts.append("ipfm \(n) \(v)") }
    let ip6 = sysctlU64("net.inet6.ip6.stats")
    parts.append(ip6.map { "ip6 stats \($0.count) fields" } ?? "ip6 stats unreadable")
    if let v = sysctlInt("net.inet6.ip6.fragpackets") { parts.append("ip6 fragpackets \(v)") }
    acuLog("udp: " + parts.joined(separator: ", "))
  }

  private func drain() {
    var buf = [UInt8](repeating: 0, count: 65536)
    for _ in 0..<4096 {
      let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress!, $0.count, 0) }
      if n < 0 {
        let e = errno
        if e == EAGAIN || e == EWOULDBLOCK { return }  // drained
        recvErrs += 1; lastErrno = e  // e.g. ECONNREFUSED from an ICMP port-unreachable; keep reading, the next recv reports the next state
        continue
      }
      if n == 0 { return }
      dgrams += 1; bytes += n
      if let b = blackholeAt, DispatchTime.now() >= b { continue }  // test hook: the datagram is read and thrown away
      if !gotVideo, buf[0] == UdpVideo.magic {
        gotVideo = true
        stats.setUdp(active: true)
        acuLog("transport: udp from \(describeSockaddr(target)), rcvbuf \(rcvbuf)")
      }
      buf.withUnsafeBytes { ingest(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
    }
  }

  // One video datagram, on q. Also the entry of `--udp-check`. The assembler runs while holding, so the receiver sees keyframes and gaps either way.
  func ingest(_ raw: UnsafeRawBufferPointer) {
    guard let payload = asm.add(raw), let f = FrameMessage(payload: payload) else { return }
    lock.lock(); okTotal += 1; lock.unlock()
    stats.received(bytes: payload.count + 5, key: f.isKeyframe)
    switch decoder.udpGate(since: baseKeys) {
    case .ready:
      flushHeld()
      deliver(f)
    case .needKeyframe:
      // A keyframe over UDP restarts the chain: older held frames are useless, and waiting for a TCP keyframe that never comes would freeze the picture
      // (a tcp -> udp re-offer on a live connection sends none).
      if f.isKeyframe { held.removeAll(); deliver(f) } else { hold(f) }
    case .noFormat:
      if f.isKeyframe { held.removeAll() }
      hold(f)
    }
  }
  var heldCount: Int { held.count }

  // Overflow drops the whole hold (a hold without its oldest frames is a broken chain) and asks for a keyframe at the next tick.
  private func hold(_ f: FrameMessage) {
    if held.count >= holdCap {
      held.removeAll()
      keyWanted = true
      acuLog("udp: \(holdCap) frames held without a decoded keyframe, hold dropped, requesting a keyframe")
      return
    }
    held.append(f)
  }

  private func flushHeld() {
    guard !held.isEmpty else { return }
    let batch = held
    held.removeAll(keepingCapacity: true)
    for f in batch { deliver(f) }
  }

  private func deliver(_ f: FrameMessage) { decoder.queue.async { self.decoder.frame(f) } }

  // Per-second counters out of the assembler. A frame lost whole (gap), a partial given up (evicted) or a dropped hold asks for a keyframe, once per
  // tick. Held frames are also released here, so a still screen does not leave them waiting for the next datagram. Also the second entry of `--udp-check`.
  func lossTick() -> (ok: Int, evicted: Int, gaps: Int, ignored: Int) {
    let c = asm.takeCounts()
    if c.evicted > 0 || c.gaps > 0 || keyWanted { keyWanted = false; onEvicted?() }
    if !held.isEmpty, decoder.udpGate(since: baseKeys) == .ready { flushHeld() }
    return c
  }

  // 1 Hz on q: the udp part of the stats line, plus kernel drop counters as deltas when any is non-zero.
  private func tick() {
    let c = lossTick()
    let line = String(format: ", udp frames ok %d, evicted %d, gaps %d, ignored %d, reassembling %d, dgrams %d/s, %.0f Mbit/s, recv errors %d%@",
                      c.ok, c.evicted, c.gaps, c.ignored, asm.reassembling, dgrams, Double(bytes) * 8 / 1e6, recvErrs, recvErrs > 0 ? " (last errno \(lastErrno))" : "")
    stats.setUdpLine(line)
    // Once per episode, when video had arrived and a whole 2 s brought no datagram. Log only; the switch is `Link.handleProgress`.
    if gotVideo && dgrams == 0 {
      silentRun += 1
      if silentRun == Self.silentLogAfter { onSilent?(silentRun) }
    } else { silentRun = 0 }
    // A second that lost frames or datagrams (or got none) logs every counter, zeros included, so a missing counter is never read as "nothing moved".
    let bad = gotVideo && (dgrams == 0 || c.ok == 0 || c.evicted > 0 || c.gaps > 0)
    let head = "dgrams \(dgrams), frames ok \(c.ok), evicted \(c.evicted), gaps \(c.gaps)"
    dgrams = 0; bytes = 0; recvErrs = 0
    let now = kernelCounters()
    var d: [String] = []
    for (k, v) in now.sorted(by: { $0.key < $1.key }) {
      let delta = v &- (kernelPrev[k] ?? v)
      guard delta < (1 << 40) else { continue }
      // Volume counters move every healthy second (320k fragments/s at 5K60): shown on a bad second only; per-interface packet counts only when large.
      let volume = Self.volumeKeys.contains(k) || k.hasSuffix(" ipackets")
      let floor: UInt64 = k.hasSuffix(" ipackets") ? 1000 : 1
      let show = delta >= floor ? (bad || !volume) : (bad && !k.hasPrefix("if "))
      if show { d.append("\(k) +\(delta)") }
    }
    kernelPrev = now
    if bad {
      if let v = sysctlInt("net.inet6.ip6.fragpackets") { d.append("ip6 fragqueue \(v)/\(sysctlInt("net.inet6.ip6.maxfragpackets") ?? 0)") }
      for (n, v) in ipfmValues() { d.append("ipfm \(n) \(v)") }
    } else {
      for (n, v) in ipfmValues() where v.hasPrefix("frags") && !v.hasPrefix("frags 0/") { d.append("ipfm \(n) \(v)") }
    }
    if bad { acuLog("udp kernel (bad second: \(head)): " + (d.isEmpty ? "no counter readable" : d.joined(separator: ", "))) }
    else if !d.isEmpty { acuLog("udp kernel: " + d.joined(separator: ", ")) }
  }

  private static let volumeKeys: Set<String> = ["udp ipackets", "ip6 frags", "ip6 reassembled"]

  // Layouts from the SDK headers (netinet/udp_var.h struct udpstat, u32: ipackets #0, badlen #3, noport #4, fullsock #6; netinet/ip_var.h struct ipstat, u32:
  // ips_fragments #6, ips_fragdropped #7, ips_fragtimeout #8). Read as arrays so no private header is needed.
  // IPv6 (the stream's family on a link-local bridge address): `net.inet6.ip6.stats` is struct ip6stat, 3600 bytes of u64, not in the SDK headers; the
  // leading fields come from XNU ip6_var.h (from memory): total #0, fragments #3, fragdropped #4, fragtimeout #5, fragoverflow #6, reassembled #13.
  // Checked on the mini against `netstat -s -p ip6`: #0 total, #7 forward, #8 cantforward, #10 delivered, #11 localout, #15 fragmented, #16 ofragments.
  // #3..#6 and #13 are zero there, so their positions rest on the order alone until a run shows them move.
  private func kernelCounters() -> [String: UInt64] {
    var r: [String: UInt64] = [:]
    if let u = sysctlU32("net.inet.udp.stats"), u.count > 6 { r["udp ipackets"] = UInt64(u[0]); r["udp fullsock"] = UInt64(u[6]) }
    if let i = sysctlU32("net.inet.ip.stats"), i.count > 8 { r["ip fragdropped"] = UInt64(i[7]); r["ip fragtimeout"] = UInt64(i[8]) }
    if let s = sysctlU64("net.inet6.ip6.stats"), s.count > 13 {
      r["ip6 frags"] = s[3]; r["ip6 fragdropped"] = s[4]; r["ip6 fragtimeout"] = s[5]; r["ip6 fragoverflow"] = s[6]; r["ip6 reassembled"] = s[13]
    }
    // Interface input counters (struct if_data, u32): where datagrams die below IP. Bridge members and the bridge itself both show.
    var head: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&head) == 0 {
      var p = head
      while let a = p {
        if let sa = a.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_LINK, let data = a.pointee.ifa_data {
          let n = String(cString: a.pointee.ifa_name), s = data.assumingMemoryBound(to: if_data.self).pointee
          r["if \(n) ipackets"] = UInt64(s.ifi_ipackets); r["if \(n) ierrors"] = UInt64(s.ifi_ierrors); r["if \(n) iqdrops"] = UInt64(s.ifi_iqdrops)
        }
        p = a.pointee.ifa_next
      }
      freeifaddrs(head)
    }
    return r
  }

  // Skywalk flowswitch IP fragment manager per interface (`kern.skywalk.flowswitch.<if>.ipfm.*`): reassembly of fragments below the BSD stack, with a small
  // per-interface limit (448 on en5..en7 here) and a 60 s fragment TTL. Interfaces without the nodes are skipped.
  private func ipfmValues() -> [(String, String)] {
    var out: [(String, String)] = []
    guard let list = if_nameindex() else { return out }
    defer { if_freenameindex(list) }
    var p = list
    while p.pointee.if_index != 0 {
      let n = String(cString: p.pointee.if_name)
      p += 1
      guard let count = sysctlInt("kern.skywalk.flowswitch.\(n).ipfm.frag_count"), let limit = sysctlInt("kern.skywalk.flowswitch.\(n).ipfm.frag_limit") else { continue }
      let qc = sysctlInt("kern.skywalk.flowswitch.\(n).ipfm.queue_count") ?? 0
      out.append((n, "frags \(count)/\(limit), queued \(qc)"))
    }
    return out
  }
}

private func sysctlInt(_ name: String) -> Int? {
  var v: Int64 = 0, len = MemoryLayout<Int64>.size
  var small: Int32 = 0, slen = MemoryLayout<Int32>.size
  if sysctlbyname(name, &small, &slen, nil, 0) == 0, slen == 4 { return Int(small) }
  if sysctlbyname(name, &v, &len, nil, 0) == 0 { return Int(v) }
  return nil
}

private func sysctlU64(_ name: String) -> [UInt64]? {
  var len = 0
  guard sysctlbyname(name, nil, &len, nil, 0) == 0, len >= 8 else { return nil }
  var raw = [UInt8](repeating: 0, count: len)
  guard sysctlbyname(name, &raw, &len, nil, 0) == 0 else { return nil }
  return (0..<(len / 8)).map { i in raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self) } }
}

private func sysctlU32(_ name: String) -> [UInt32]? {
  var len = 0
  guard sysctlbyname(name, nil, &len, nil, 0) == 0, len >= 4 else { return nil }
  var raw = [UInt8](repeating: 0, count: len)
  guard sysctlbyname(name, &raw, &len, nil, 0) == 0 else { return nil }
  return (0..<(len / 4)).map { i in raw.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) } }
}
