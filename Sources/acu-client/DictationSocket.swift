// The Unix socket a dictation app on this Mac hands a phrase to: contract v1, one request per connection, the peer
// checked by its code signature before anything is read. Bytes and the guard decision: `DictationCodec.swift`.
import AcuShared
import Darwin
import Foundation
import Security

// Whether the socket is up, and if not, why: the "Check Setup" sheet says it. `notStarted`: a test or self-test run.
enum DictationListening: Equatable { case listening, notStarted, noTeamSignature, inUse, failed }

final class DictationSocket {
  static let senderIdentifier = "app.hen.dictation"
  static let maxPathBytes = 103  // `sun_path` without its NUL
  private static let readBudget = DispatchTimeInterval.seconds(1)  // the sender gives up 1 s after connect

  private let path: String
  private var lockFD: Int32 = -1
  private var source: DispatchSourceRead?
  private let accepts: (Int32) -> Bool
  private let handle: (TextPasteMessage, DictationGate) -> Void
  private let connections = DispatchQueue(label: "acu.dictation.connection", qos: .userInitiated, attributes: .concurrent)

  // nil, with a log line and `failed`, when this build has no team to check the peer against or cannot own the socket.
  static func client(handle: @escaping (TextPasteMessage, DictationGate) -> Void, failed: (DictationListening) -> Void) -> DictationSocket? {
    guard let team = DictationPeer.ownTeam() else { acuLog("dictation: not listening, this build has no team signature"); failed(.noTeamSignature); return nil }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return DictationSocket(directory: support.appendingPathComponent("AcuLux", isDirectory: true),
                           accepts: { DictationPeer.matches(socket: $0, identifier: senderIdentifier, team: team) }, handle: handle, failed: failed)
  }

  // `handle` is called on a connection queue and must end in `gate.claimSend` + `gate.sent`, or `gate.refuse`.
  init?(directory: URL, accepts: @escaping (Int32) -> Bool, handle: @escaping (TextPasteMessage, DictationGate) -> Void, failed: (DictationListening) -> Void = { _ in }) {
    path = directory.appendingPathComponent("dictation.sock").path
    self.accepts = accepts
    self.handle = handle
    guard path.utf8.count <= Self.maxPathBytes else { acuLog("dictation: not listening, socket path of \(path.utf8.count) bytes is too long"); failed(.failed); return nil }
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    catch { acuLog("dictation: not listening, no directory (\(error.localizedDescription))"); failed(.failed); return nil }
    guard chmod(directory.path, 0o700) == 0 else { acuLog("dictation: not listening, directory mode (errno \(errno))"); failed(.failed); return nil }
    // The lock before the unlink: a second instance must not take the socket of the first.
    lockFD = open(directory.appendingPathComponent("dictation.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
      let held = lockFD >= 0 && errno == EWOULDBLOCK  // read before the log line can change errno
      acuLog("dictation: not listening, the lock is not available (errno \(errno))")
      if lockFD >= 0 { close(lockFD) }
      lockFD = -1
      failed(held ? .inUse : .failed)
      return nil
    }
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
          Self.withAddress(path, { bind(fd, $0, $1) }) == 0,
          chmod(path, 0o600) == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
      acuLog("dictation: not listening, socket setup failed (errno \(errno))")
      if fd >= 0 { close(fd) }
      close(lockFD)
      lockFD = -1
      failed(.failed)
      return nil
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "acu.dictation"))
    source.setEventHandler { [weak self] in self?.acceptPending(fd) }
    source.setCancelHandler { close(fd) }
    self.source = source
    source.resume()
    acuLog("dictation: listening")
  }

  // Removes the socket, then releases the lock.
  func stop() {
    guard let source else { return }
    self.source = nil
    unlink(path)
    source.cancel()
    close(lockFD)
    lockFD = -1
  }

  private func acceptPending(_ listener: Int32) {
    while true {
      let fd = accept(listener, nil, nil)
      if fd < 0 {
        if errno == EINTR { continue }
        return  // drained; with no descriptors left the source refires at once (known limit)
      }
      // An accepted socket inherits the listener's O_NONBLOCK.
      _ = fcntl(fd, F_SETFL, 0)
      _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
      Self.setOptions(fd)
      connections.async { [self] in
        serve(fd)
        close(fd)
      }
    }
  }

  private func serve(_ fd: Int32) {
    guard accepts(fd) else {
      acuLog("dictation: peer rejected, request not read")
      Self.write(fd, DictationCodec.reply(id: DictationCodec.unreadID, .peer))
      return
    }
    let until = DispatchTime.now() + Self.readBudget
    guard let prefix = Self.read(fd, 4, until: until), let length = DictationCodec.length(prefix), length >= DictationCodec.headerBytes,
          let header = Self.read(fd, DictationCodec.headerBytes, until: until) else {
      acuLog("dictation: closed, no request header")
      return
    }
    let (id, refusal) = DictationCodec.refusal(length: length, header: header)
    if let refusal { return answer(fd, id, refusal) }
    guard let body = Self.read(fd, length - DictationCodec.headerBytes, until: until), let message = DictationCodec.message(body) else {
      return answer(fd, id, .invalid)
    }
    let gate = DictationGate()
    handle(message, gate)
    answer(fd, id, gate.wait())
  }

  private func answer(_ fd: Int32, _ id: Data, _ outcome: DictationOutcome) {
    Self.write(fd, DictationCodec.reply(id: id, outcome))
    acuLog("dictation: reply \(outcome)")
  }

  private static func setOptions(_ fd: Int32) {
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  }

  // Exactly `count` bytes, or nil on end of stream, an error or the deadline.
  private static func read(_ fd: Int32, _ count: Int, until: DispatchTime) -> Data? {
    var data = Data(count: count)
    var done = 0
    while done < count {
      guard DispatchTime.now() < until else { return nil }
      let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + done, count - done) }
      if n < 0, errno == EINTR { continue }
      guard n > 0 else { return nil }
      done += n
    }
    return data
  }

  @discardableResult
  private static func write(_ fd: Int32, _ data: Data) -> Bool {
    var done = 0
    while done < data.count {
      let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + done, data.count - done) }
      if n < 0, errno == EINTR { continue }
      guard n > 0 else { return false }
      done += n
    }
    return true
  }

  // `path` is at most `maxPathBytes`.
  private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var address = sockaddr_un()
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_len = UInt8(size)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { to in path.utf8CString.withUnsafeBytes { to.copyMemory(from: $0) } }
    return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) } }
  }

  // A real listener in a throwaway directory with a stand-in peer check and a stand-in handler: no window, no link,
  // nothing under Application Support.
  static func selfCheck() -> String? {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("acu-dict-\(getpid())", isDirectory: true)
    let socketPath = directory.appendingPathComponent("dictation.sock").path
    defer { try? FileManager.default.removeItem(at: directory) }
    // A directory with a wider mode and a leftover at the socket path, as after a crash.
    guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])) != nil,
          FileManager.default.createFile(atPath: socketPath, contents: Data()) else { return "dictation check: no temporary directory" }
    var peerAccepted = true
    var handled: [TextPasteMessage] = []
    var silentGate: DictationGate?
    let handle: (TextPasteMessage, DictationGate) -> Void = { message, gate in
      handled.append(message)
      switch message.text {
      case "local": gate.refuse(.local)
      case "silent": silentGate = gate
      default: if gate.claimSend() { gate.sent() }
      }
    }
    guard let server = DictationSocket(directory: directory, accepts: { _ in peerAccepted }, handle: handle) else { return "dictation check: no listener over a stale socket" }
    defer { server.stop() }
    func mode(_ p: String) -> mode_t { var s = stat(); return stat(p, &s) == 0 ? s.st_mode & 0o777 : 0 }
    guard mode(directory.path) == 0o700, mode(socketPath) == 0o600 else { return "dictation check: directory or socket mode" }
    var refusal: DictationListening?
    guard DictationSocket(directory: directory, accepts: { _ in true }, handle: handle, failed: { refusal = $0 }) == nil else { return "dictation check: a second listener took the socket" }
    guard refusal == .inUse else { return "dictation check: a held lock is not reported as in use" }

    // nil: could not connect. Empty: closed without a reply.
    func exchange(_ frame: Data) -> Data? {
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
      guard fd >= 0 else { return nil }
      defer { close(fd) }
      setOptions(fd)
      guard withAddress(socketPath, { connect(fd, $0, $1) }) == 0 else { return nil }
      if !frame.isEmpty { write(fd, frame) }
      var reply = Data()
      var chunk = [UInt8](repeating: 0, count: 64)
      while true {
        let n = Darwin.read(fd, &chunk, chunk.count)
        guard n > 0 else { return reply }
        reply.append(contentsOf: chunk[0..<n])
      }
    }
    let id = Data((1...16).map { UInt8($0) })
    func request(_ text: Data, version: UInt8 = 1) -> Data {
      var d = Data([0, 0])
      let length = DictationCodec.headerBytes + text.count
      d.append(UInt8(length >> 8))
      d.append(UInt8(length & 0xFF))
      d.append(version)
      d.append(id)
      d.append(text)
      return d
    }
    func expect(_ outcome: DictationOutcome) -> Data { DictationCodec.reply(id: id, outcome) }

    let long = String(repeating: "ю", count: 20_000)  // many reads: the socket buffer is smaller
    guard exchange(request(Data(long.utf8))) == expect(.accepted), handled.map(\.text) == [long] else { return "dictation check: send" }
    guard exchange(request(Data("local".utf8))) == expect(.local) else { return "dictation check: local" }
    let started = DispatchTime.now()
    guard exchange(request(Data("silent".utf8))) == expect(.busy) else { return "dictation check: no decision is not busy" }
    let waited = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
    guard waited >= 0.2, waited < 1, silentGate?.claimSend() == false else { return "dictation check: busy after \(waited) s, or still sendable" }
    handled = []
    guard exchange(request(Data("x".utf8), version: 2)) == expect(.version),
          exchange(request(Data())) == expect(.invalid),
          exchange(request(Data([0xFF]))) == expect(.invalid),
          exchange(Data([0, 0, 0, 5, 1, 2, 3, 4, 5])) == Data(), handled.isEmpty else { return "dictation check: malformed requests" }
    peerAccepted = false
    // Nothing is written: the reply must not depend on the request.
    guard exchange(Data()) == DictationCodec.reply(id: DictationCodec.unreadID, .peer), handled.isEmpty else { return "dictation check: rejected peer" }
    server.stop()
    guard !FileManager.default.fileExists(atPath: socketPath) else { return "dictation check: socket left after stop" }
    return DictationPeer.selfCheck()
  }
}

// The requirement of contract v1, checked against the running code of the process on the other end of a Unix socket.
enum DictationPeer {
  // nil for an unsigned or ad-hoc build. No team id is written in source.
  static func ownTeam() -> String? {
    var me: SecCode?
    var image: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
          SecCodeCopyStaticCode(me, [], &image) == errSecSuccess, let image,
          SecCodeCopySigningInformation(image, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
    return team
  }

  static func matches(socket fd: Int32, identifier: String, team: String) -> Bool {
    var token = audit_token_t()
    var size = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0, size == socklen_t(MemoryLayout<audit_token_t>.size) else { return false }
    let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
    let text = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    var code: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
  }

  // The real Security calls with this process on both ends of a socket pair. A build with no team has nothing to check.
  static func selfCheck() -> String? {
    guard let team = ownTeam() else { print("dictation peer check: no team signature, signature cases skipped"); return nil }
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return "dictation check: no socket pair" }
    defer { pair.forEach { close($0) } }
    let own = Bundle.main.bundleIdentifier ?? ""
    guard matches(socket: pair[0], identifier: own, team: team) else { return "dictation peer check refuses this signed build" }
    guard !matches(socket: pair[0], identifier: DictationSocket.senderIdentifier, team: team),
          !matches(socket: pair[0], identifier: own, team: "0000000000") else { return "dictation peer check accepts a wrong identifier or team" }
    print("dictation peer check: own signature accepted, wrong identifier and team refused")
    return nil
  }
}
