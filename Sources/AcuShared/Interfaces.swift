import Foundation
import Network

// Single place for the interface rule. `bridge0`..`bridge99` is the Thunderbolt Bridge (mini <-> MacBook cable); everything else is labelled by
// NWInterface.type. Server (codec choice) and client (link choice) both use it.
// `bridge100` and up are vmnet bridges (Internet Sharing / VMs; measured 2026-11-04: bridge100 = 192.168.139.x on the mini), never the cable.
public func classifyInterface(name: String, type: NWInterface.InterfaceType? = nil) -> String {
  if name.hasPrefix("bridge"), let n = Int(name.dropFirst(6)), n < 100 { return "thunderbolt" }
  switch type {
  case .wifi: return "wifi"
  case .wiredEthernet: return "ethernet"
  case .loopback: return "loopback"
  default: return name.hasPrefix("lo") ? "loopback" : "other"
  }
}

// Human text for a (label, BSD name) pair, e.g. "Thunderbolt (bridge0)"; shared by the client HUD and the server status menu.
public func linkDisplay(label: String, interface: String) -> String {
  let known = ["thunderbolt": "Thunderbolt", "wifi": "Wi-Fi", "ethernet": "Ethernet", "loopback": "local"][label]
  let bsd = interface == "?" ? nil : interface
  guard let known else { return bsd ?? "unknown" }
  return bsd.map { "\(known) (\($0))" } ?? known
}

public func isThunderboltInterface(_ i: NWInterface) -> Bool { classifyInterface(name: i.name, type: i.type) == "thunderbolt" }

// BSD name of the local interface that owns `addr` (4 or 16 raw bytes, IPv4-mapped IPv6 accepted).
func interfaceName(ownerOf addr: Data) -> String? {
  var b = [UInt8](addr)
  if b.count == 16, b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff { b = Array(b[12..<16]) }
  var head: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&head) == 0, let first = head else { return nil }
  defer { freeifaddrs(head) }
  var p: UnsafeMutablePointer<ifaddrs>? = first
  while let cur = p {
    defer { p = cur.pointee.ifa_next }
    guard let sa = cur.pointee.ifa_addr else { continue }
    var mine: [UInt8]?
    if sa.pointee.sa_family == sa_family_t(AF_INET), b.count == 4 {
      mine = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
    } else if sa.pointee.sa_family == sa_family_t(AF_INET6), b.count == 16 {
      mine = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
    }
    if let mine, mine == b { return String(cString: cur.pointee.ifa_name) }
  }
  return nil
}

// Interface (BSD name, label) of a connection's path: from the local endpoint's address, falling back to the path's interface types.
public func describePath(_ path: NWPath?) -> (name: String, label: String) {
  guard let path else { return ("?", "other") }
  var name: String?
  if case .hostPort(let host, _)? = path.localEndpoint {
    switch host {
    case .ipv4(let a): name = a.interface?.name ?? interfaceName(ownerOf: a.rawValue)
    case .ipv6(let a): name = a.interface?.name ?? interfaceName(ownerOf: a.rawValue)
    default: break
    }
  }
  if let name {
    return (name, classifyInterface(name: name, type: path.availableInterfaces.first { $0.name == name }?.type))
  }
  for t in [NWInterface.InterfaceType.wifi, .wiredEthernet, .loopback] where path.usesInterfaceType(t) { return ("?", classifyInterface(name: "?", type: t)) }
  return ("?", "other")
}

private let thunderboltBridgeLock = NSLock()
private var thunderboltBridgeCache: (at: TimeInterval, name: String?)?

// Cached for 1 s: pairing checks this per connection, and the scan is getifaddrs plus ioctl.
public func activeThunderboltBridge() -> String? {
  let now = Date().timeIntervalSinceReferenceDate
  thunderboltBridgeLock.lock()
  if let c = thunderboltBridgeCache, now - c.at < 1 {
    thunderboltBridgeLock.unlock()
    return c.name
  }
  thunderboltBridgeLock.unlock()
  let name = scanActiveThunderboltBridge()
  thunderboltBridgeLock.lock()
  thunderboltBridgeCache = (now, name)
  thunderboltBridgeLock.unlock()
  return name
}

// Local Thunderbolt Bridge that carries a cable now: a `bridge0`..`bridge99` that is UP|RUNNING, has an IPv4/IPv6 address and whose media status is
// active (`status: active` in ifconfig). NWPathMonitor never lists the bridge (measured 2026-11-05, bridge0 up and active: availableInterfaces = [en1]).
// SIOCGIFMEDIA is a function-like macro Swift cannot import: _IOWR('i', 56, struct ifmediareq), built here; checked against ifconfig on bridge0 and en2.
private func scanActiveThunderboltBridge() -> String? {
  var head: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&head) == 0, let first = head else { return nil }
  defer { freeifaddrs(head) }
  var withAddress = Set<String>(), names: [String] = []
  var p: UnsafeMutablePointer<ifaddrs>? = first
  while let cur = p {
    defer { p = cur.pointee.ifa_next }
    let name = String(cString: cur.pointee.ifa_name)
    guard classifyInterface(name: name) == "thunderbolt" else { continue }
    let flags = Int32(cur.pointee.ifa_flags)
    guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, let sa = cur.pointee.ifa_addr else { continue }
    if !names.contains(name) { names.append(name) }
    if sa.pointee.sa_family == sa_family_t(AF_INET) || sa.pointee.sa_family == sa_family_t(AF_INET6) { withAddress.insert(name) }
  }
  let fd = socket(AF_INET, SOCK_DGRAM, 0)
  guard fd >= 0 else { return nil }
  defer { close(fd) }
  let request: UInt = 0xC000_0000 | (UInt(MemoryLayout<ifmediareq>.size) & 0x1fff) << 16 | UInt(UInt8(ascii: "i")) << 8 | 56
  for name in names.sorted() where withAddress.contains(name) {
    var r = ifmediareq()
    withUnsafeMutableBytes(of: &r.ifm_name) { b in _ = name.utf8CString.withUnsafeBufferPointer { memcpy(b.baseAddress!, $0.baseAddress!, min($0.count, b.count - 1)) } }
    if ioctl(fd, request, &r) == 0, r.ifm_status & Int32(IFM_AVALID) != 0, r.ifm_status & Int32(IFM_ACTIVE) != 0 { return name }
  }
  return nil
}

// MARK: local peers only

// The server's wildcard listener is reachable from every address of the host, GUAs included. A peer is served only when its address is local:
// IPv6 link-local fe80::/10, ULA fc00::/7, ::1; IPv4 169.254/16, 10/8, 172.16/12, 192.168/16, 127/8; the IPv4-mapped forms of the IPv4 ranges.
// Everything else (IPv6 global unicast, public IPv4, CGNAT 100.64/10, wrong length) is not local. `addr` is 4 or 16 raw bytes.
public func isLocalPeerAddress(_ addr: [UInt8]) -> Bool {
  func v4(_ o: ArraySlice<UInt8>) -> Bool {
    let o = Array(o)
    guard o.count == 4 else { return false }
    switch o[0] {
    case 10, 127: return true
    case 169: return o[1] == 254
    case 172: return o[1] & 0xf0 == 16
    case 192: return o[1] == 168
    default: return false
    }
  }
  switch addr.count {
  case 4: return v4(addr[0..<4])
  case 16:
    if addr[0..<10].allSatisfy({ $0 == 0 }), addr[10] == 0xff, addr[11] == 0xff { return v4(addr[12..<16]) }
    if addr[0] == 0xfe, addr[1] & 0xc0 == 0x80 { return true }
    if addr[0] & 0xfe == 0xfc { return true }
    return addr[0..<15].allSatisfy { $0 == 0 } && addr[15] == 1
  default: return false
  }
}

public func isLocalPeer(_ endpoint: NWEndpoint) -> Bool {
  guard case .hostPort(let host, _) = endpoint else { return false }
  switch host {
  case .ipv4(let a): return isLocalPeerAddress([UInt8](a.rawValue))
  case .ipv6(let a): return isLocalPeerAddress([UInt8](a.rawValue))
  default: return false
  }
}

public func isLocalPeer(_ ss: sockaddr_storage) -> Bool {
  var ss = ss
  return withUnsafePointer(to: &ss) { p in
    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
      switch Int32(sa.pointee.sa_family) {
      case AF_INET:
        return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { isLocalPeerAddress(withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }) }
      case AF_INET6:
        return sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { isLocalPeerAddress(withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }) }
      default: return false
      }
    }
  }
}

// Log line for a refused peer, shared by the TCP accept and the UDP read so an Internet scan cannot flood the log: the first refusal of each
// minute is logged in full, the rest are counted and the count is logged with the next minute's first refusal. No timer.
public final class PeerRefusalLog {
  private let lock = NSLock()
  private var windowStart: TimeInterval?
  private var suppressed = 0
  public init() {}

  public func note(_ message: String, now: TimeInterval = Date().timeIntervalSinceReferenceDate, log: (String) -> Void = { acuLog($0) }) {
    lock.lock()
    var lines: [String] = []
    if let start = windowStart, now - start < 60 {
      suppressed += 1
    } else {
      if suppressed > 0 { lines.append("accept: \(suppressed) more non-local peers refused in the last minute") }
      suppressed = 0
      windowStart = now
      lines.append(message)
    }
    lock.unlock()
    lines.forEach(log)
  }
}

public let peerRefusalLog = PeerRefusalLog()
