import AcuShared
import Foundation

// One dual-stack UDP socket on the TCP listener's port number. Blocking socket: a sendto that finds the send buffer full waits, which is the
// only pacing. Reads (client hellos) come from a dispatch source on `readQ`; frames are sent on `sendQ`, one frame at a time.
final class UdpSender {
  private let fd: Int32
  let sndbuf: Int
  private let readQ = DispatchQueue(label: "acu.udp.read")
  private let sendQ = DispatchQueue(label: "acu.udp.send")
  private var source: DispatchSourceRead?
  private let dgramLock = NSLock()
  private var dgrams = 0, lastErrnoValue: Int32 = 0
  private var buf: [UInt8]

  // Called on `readQ` for every valid hello datagram.
  var onHello: ((Data, sockaddr_storage) -> Void)?

  init?(port: UInt16, payload: Int) {
    let s = socket(AF_INET6, SOCK_DGRAM, 0)
    guard s >= 0 else { return nil }
    var off: Int32 = 0
    setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
    var sa = sockaddr_in6()
    sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); sa.sin6_family = sa_family_t(AF_INET6); sa.sin6_port = port.bigEndian; sa.sin6_addr = in6addr_any
    let r = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
    guard r == 0 else { close(s); return nil }
    fd = s
    sndbuf = setBuffer(s, SO_SNDBUF, want: 4 << 20)
    buf = [UInt8](repeating: 0, count: payload + UdpVideo.headerSize)
  }

  func start() {
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQ)
    src.setEventHandler { [self] in
      var tmp = [UInt8](repeating: 0, count: 256)
      var from = sockaddr_storage()
      var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &tmp, tmp.count, 0, $0, &len) } }
      guard n > 0 else { return }
      // Local sources only: a datagram from anywhere else is dropped before it is parsed.
      guard isLocalPeer(from) else {
        peerRefusalLog.note("accept: refused udp datagram from \(describeSockaddr(from)) (not a local address)")
        return
      }
      guard n == 1 + UdpVideo.tokenSize, tmp[0] == UdpVideo.helloMagic else { return }
      onHello?(Data(tmp[1..<n]), from)
    }
    src.resume()
    source = src
  }

  // Stop: the fd closes after the read source is cancelled and the queued sends have run.
  func stop() {
    let fd = fd, sendQ = sendQ
    source?.setCancelHandler { sendQ.async { close(fd) } }
    source?.cancel()
    source = nil
  }

  func takeDgrams() -> Int { dgramLock.lock(); defer { dgramLock.unlock() }; let d = dgrams; dgrams = 0; return d }
  var lastErrno: Int32 { dgramLock.lock(); defer { dgramLock.unlock() }; return lastErrnoValue }

  // Sends `payload` (a `.frame` message payload) in chunks to `to`; `done` runs on sendQ when the loop has finished.
  func send(_ payload: Data, seq: UInt32, to: sockaddr_storage, chunk: Int, done: @escaping (_ sent: Int, _ failed: Int) -> Void) {
    sendQ.async { [self] in
      let count = max(1, (payload.count + chunk - 1) / chunk)
      var sent = 0, failed = 0, lastErr: Int32 = 0
      var dst = to
      let dlen = socklen_t(to.ss_len)
      payload.withUnsafeBytes { raw in
        buf.withUnsafeMutableBufferPointer { b in
          for i in 0..<count {
            let o = i * chunk, n = min(chunk, payload.count - o)
            writeUdpHeader(b.baseAddress!, seq: seq, index: UInt16(i), count: UInt16(count))
            if n > 0 { memcpy(b.baseAddress! + UdpVideo.headerSize, raw.baseAddress! + o, n) }
            var tries = 0
            while true {
              let r = withUnsafePointer(to: &dst) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress!, n + UdpVideo.headerSize, 0, $0, dlen) }
              }
              if r >= 0 { sent += 1; break }
              if (errno == ENOBUFS || errno == EAGAIN) && tries < 200 { tries += 1; usleep(100); continue }
              failed += 1; lastErr = errno; break
            }
          }
        }
      }
      dgramLock.lock(); dgrams += sent; if lastErr != 0 { lastErrnoValue = lastErr }; dgramLock.unlock()
      done(sent, failed)
    }
  }
}
