import CryptoKit
import Foundation
import Security

// Pairing protocol v1. The 32-byte secret is a login-keychain generic password.
// It is never logged, never stored in UserDefaults and never put on the wire. A MAC is checked
// only with HMAC<SHA256>.isValidAuthenticationCode. Every random byte comes from SecRandomCopyBytes
// or from CryptoKit key generation, and a failed status is logged.

public enum Pairing {
  public static let version: UInt8 = 1
  public static let serverService = "dev.acu-lux.server.pairing"
  public static let clientService = "dev.acu-lux.client.pairing"
  public static let serverIdKey = "serverId"
  public static let clientIdKey = "clientId"
  public static let maxAttempts = 3
  public static let waitTimeout: TimeInterval = 10
  public static let maxCandidates = 8
  public static let notReadyCap = 32
  public static let preAuthMessages = 64
  public static let preAuthBytes = 256 * 1024
  public static let logBacklogCap = 64 * 1024
  public static let maxMessageLength = 1 << 20
  public static let maxNameBytes = 64
  public static let serverServiceTest = "dev.acu-lux.server.pairing.test"
  public static let clientServiceTest = "dev.acu-lux.client.pairing.test"
  public static let pairedServersKey = "pairedServers"
  public static let pairedClientsKey = "pairedClients"

  // First 8 hex digits, uppercase, `XXXX-XXXX`. Not a secret.
  public static func fingerprint(_ id: UUID) -> String {
    let hex = String(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
    guard hex.count == 8 else { return hex }
    let i = hex.index(hex.startIndex, offsetBy: 4)
    return "\(hex[..<i])-\(hex[i...])"
  }

  // Exactly six ASCII digits, or nil. Callers log; the digits are not logged here.
  public static func sixDigits(_ raw: String) -> String? {
    let bytes = [UInt8](raw.utf8)
    guard bytes.count == 6, bytes.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    return raw
  }

  public static func bundleUnderApplications() -> Bool {
    Bundle.main.bundlePath.hasPrefix("/Applications/")
  }

  // "123456" -> "123 456". The server UI is the only place a code is shown.
  public static func grouped(_ digits: String) -> String {
    guard digits.count == 6 else { return digits }
    let i = digits.index(digits.startIndex, offsetBy: 3)
    return "\(digits[..<i]) \(digits[i...])"
  }

  // UTF-8, at most 64 bytes, cut on a scalar boundary. Display text only.
  public static func displayName(_ raw: String) -> String {
    var d = Data(raw.utf8)
    if d.count > maxNameBytes { d = d.prefix(maxNameBytes) }
    while !d.isEmpty, String(data: d, encoding: .utf8) == nil { d.removeLast() }
    return String(data: d, encoding: .utf8) ?? ""
  }

  public static func randomBytes(_ n: Int) -> Data? {
    var d = Data(count: n)
    let st: OSStatus = d.withUnsafeMutableBytes { raw in
      guard let p = raw.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, n, p)
    }
    guard st == errSecSuccess else { acuLog("pairing: SecRandomCopyBytes status \(st)"); return nil }
    return d
  }

  // UUID version 4. The id itself is not a secret (UserDefaults `serverId` / `clientId`).
  public static func randomUUID() -> UUID? {
    guard var b = randomBytes(16).map({ [UInt8]($0) }), b.count == 16 else { return nil }
    b[6] = (b[6] & 0x0f) | 0x40
    b[8] = (b[8] & 0x3f) | 0x80
    return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
  }

  // Six uniform decimal digits. A byte >= 250 is rejected so `byte % 10` is not biased.
  public static func generateCode() -> String? {
    var digits = [UInt8]()
    digits.reserveCapacity(6)
    for _ in 0..<8 {
      guard let buf = randomBytes(32) else { return nil }
      for x in buf where x < 250 {
        digits.append(UInt8(ascii: "0") + x % 10)
        if digits.count == 6 { return String(bytes: digits, encoding: .ascii) }
      }
    }
    acuLog("pairing: code rejection exhausted")
    return nil
  }

  public static func uuidBytes(_ id: UUID) -> Data {
    let u = id.uuid
    return Data([u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15])
  }

  public static func uuid(from d: Data) -> UUID? {
    guard d.count == 16 else { return nil }
    let b = [UInt8](d)
    return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
  }

  public static func ensureIdentity(defaults: UserDefaults, key: String) -> UUID? {
    if let s = defaults.string(forKey: key), let u = UUID(uuidString: s) { return u }
    guard let u = randomUUID() else { return nil }
    defaults.set(u.uuidString, forKey: key)
    return u
  }

  // T = "acu-lux v1" || serverId || clientId || nonce || serverEphemeral || clientEphemeral.
  public static func transcript(serverId: UUID, clientId: UUID, nonce: Data, serverEphemeral: Data, clientEphemeral: Data) -> Data {
    var t = Data("acu-lux v1".utf8)
    t.append(uuidBytes(serverId))
    t.append(uuidBytes(clientId))
    t.append(nonce)
    t.append(serverEphemeral)
    t.append(clientEphemeral)
    return t
  }

  public static func mac(key: SymmetricKey, transcript: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: transcript, using: key))
  }

  public static func verify(mac: Data, key: SymmetricKey, transcript: Data) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: transcript, using: key)
  }

  public static func verify(mac: Data, key: Data, transcript: Data) -> Bool {
    verify(mac: mac, key: SymmetricKey(data: key), transcript: transcript)
  }

  // HMAC key for a code proof: SHA256("acu-lux code v1" || ASCII digits).
  public static func codeKey(_ digits: String) -> SymmetricKey {
    var material = Data("acu-lux code v1".utf8)
    material.append(Data(digits.utf8))
    return SymmetricKey(data: Data(SHA256.hash(data: material)))
  }

  // HKDF-SHA256 of the X25519 shared secret. Both ends pass their own private key and the peer public key.
  public static func derive(own: Curve25519.KeyAgreement.PrivateKey, peerPublic: Data, nonce: Data, serverId: UUID, clientId: UUID) -> Data? {
    guard peerPublic.count == 32, let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic),
          let shared = try? own.sharedSecretFromKeyAgreement(with: peer) else { return nil }
    var info = Data("acu-lux pairing v1".utf8)
    info.append(uuidBytes(serverId))
    info.append(uuidBytes(clientId))
    let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: nonce, sharedInfo: info, outputByteCount: 32)
    return key.withUnsafeBytes { Data($0) }
  }
}

public enum PairingKeychain {
  // `missing` is `errSecItemNotFound` only. Any other status is `failed` and must not be treated as an unknown peer.
  public enum Read {
    case value(Data)
    case missing
    case failed(OSStatus)
  }

  public static func read(service: String, account: String) -> Read {
    let q: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
      kSecReturnData: true,
      kSecMatchLimit: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let st = SecItemCopyMatching(q as CFDictionary, &item)
    if st == errSecItemNotFound { return .missing }
    guard st == errSecSuccess, let data = item as? Data else { return .failed(st) }
    guard data.count == 32 else { return .failed(errSecDecode) }
    return .value(data)
  }

  public static func get(service: String, account: String) -> Data? {
    if case .value(let data) = read(service: service, account: account) { return data }
    return nil
  }

  // Attributes only. The secret is never copied out. `errSecItemNotFound` is an empty list.
  public static func accounts(service: String) -> [String] {
    let q: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecReturnAttributes: true,
      kSecMatchLimit: kSecMatchLimitAll,
    ]
    var item: CFTypeRef?
    let st = SecItemCopyMatching(q as CFDictionary, &item)
    if st == errSecItemNotFound { return [] }
    guard st == errSecSuccess, let rows = item as? [[CFString: Any]] else {
      acuLog("pairing: keychain list status \(st)")
      return []
    }
    return rows.compactMap { $0[kSecAttrAccount] as? String }
  }

  @discardableResult
  public static func delete(service: String, account: String) -> Bool {
    let q: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
    ]
    let st = SecItemDelete(q as CFDictionary)
    if st == errSecSuccess || st == errSecItemNotFound { return true }
    acuLog("pairing: keychain delete status \(st)")
    return false
  }

  // Login keychain, `kSecAttrAccessibleAfterFirstUnlock`: a paired reconnect still works after the screen locks.
  // An existing item is replaced (`SecItemUpdate`), including its label.
  @discardableResult
  public static func set(service: String, account: String, secret: Data, label: String) -> Bool {
    guard secret.count == 32 else { acuLog("pairing: keychain write refused"); return false }
    let base: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
    ]
    var add = base
    add[kSecValueData] = secret
    add[kSecAttrLabel] = label
    add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
    var st = SecItemAdd(add as CFDictionary, nil)
    if st == errSecDuplicateItem {
      let upd: [CFString: Any] = [kSecValueData: secret, kSecAttrLabel: label]
      st = SecItemUpdate(base as CFDictionary, upd as CFDictionary)
    }
    guard st == errSecSuccess else { acuLog("pairing: keychain write status \(st)"); return false }
    return true
  }
}

public struct AuthHelloMessage {
  public var version: UInt8
  public var clientId: UUID
  public var clientEphemeral: Data
  public var name: String
  public init(version: UInt8, clientId: UUID, clientEphemeral: Data, name: String) {
    self.version = version; self.clientId = clientId; self.clientEphemeral = clientEphemeral; self.name = name
  }
  public func payload() -> Data {
    let nameData = Data(Pairing.displayName(name).utf8)
    var d = Data(capacity: 50 + nameData.count)
    d.append(version)
    d.append(Pairing.uuidBytes(clientId))
    d.append(clientEphemeral)
    d.append(UInt8(nameData.count))
    d.append(nameData)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let version = r.u8(), version == Pairing.version else { return nil }
    guard let idb = r.bytes(16), let id = Pairing.uuid(from: idb), let pub = r.bytes(32), pub.count == 32 else { return nil }
    guard let n = r.u8(), Int(n) <= Pairing.maxNameBytes, let nameData = r.bytes(Int(n)), r.rest().isEmpty else { return nil }
    guard let name = String(data: nameData, encoding: .utf8) else { return nil }
    self.init(version: version, clientId: id, clientEphemeral: pub, name: name)
  }
}

public struct AuthChallengeMessage {
  public var serverId: UUID
  public var nonce: Data
  public var serverEphemeral: Data
  public var trustedLink: Bool
  public init(serverId: UUID, nonce: Data, serverEphemeral: Data, trustedLink: Bool) {
    self.serverId = serverId; self.nonce = nonce; self.serverEphemeral = serverEphemeral; self.trustedLink = trustedLink
  }
  public func payload() -> Data {
    var d = Data(capacity: 81)
    d.append(Pairing.uuidBytes(serverId))
    d.append(nonce)
    d.append(serverEphemeral)
    d.append(trustedLink ? 1 : 0)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let idb = r.bytes(16), let id = Pairing.uuid(from: idb), let nonce = r.bytes(32), let pub = r.bytes(32), let flag = r.u8() else { return nil }
    guard r.rest().isEmpty, nonce.count == 32, pub.count == 32, flag <= 1 else { return nil }
    self.init(serverId: id, nonce: nonce, serverEphemeral: pub, trustedLink: flag == 1)
  }
}

public struct AuthProofMessage {
  public var kind: UInt8  // 0 none, 1 secret, 2 trusted link, 3 code
  public var mac: Data    // 32 bytes for kinds 1 and 3; empty otherwise
  public init(kind: UInt8, mac: Data) { self.kind = kind; self.mac = mac }
  public func payload() -> Data {
    var d = Data(capacity: 1 + mac.count)
    d.append(kind)
    d.append(mac)
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let kind = r.u8(), kind <= 3 else { return nil }
    if kind == 1 || kind == 3 {
      guard let mac = r.bytes(32), mac.count == 32, r.rest().isEmpty else { return nil }
      self.init(kind: kind, mac: mac)
    } else {
      guard r.rest().isEmpty else { return nil }
      self.init(kind: kind, mac: Data())
    }
  }
}

public struct AuthResultMessage {
  public static let ok: UInt8 = 0
  public static let required: UInt8 = 1
  public static let wrongCode: UInt8 = 2
  public static let locked: UInt8 = 3
  public static let rejected: UInt8 = 4
  public static let flagPaired: UInt8 = 1
  public static let flagTextPaste: UInt8 = 2
  public var code: UInt8
  public var flags: UInt8
  public var value: UInt16
  public var reason: String
  public var pairedNow: Bool { flags & Self.flagPaired != 0 }
  public var supportsTextPaste: Bool { code == Self.ok && flags & Self.flagTextPaste != 0 }
  public init(code: UInt8, flags: UInt8, value: UInt16, reason: String) {
    self.code = code; self.flags = flags; self.value = value; self.reason = reason
  }
  public func payload() -> Data {
    var d = Data(capacity: 4 + reason.utf8.count)
    d.append(code)
    d.append(flags)
    d.appendBE(value)
    d.append(Data(reason.utf8))
    return d
  }
  public init?(payload p: Data) {
    var r = Reader(p)
    guard let code = r.u8(), let flags = r.u8(), let value = r.u16() else { return nil }
    guard let reason = String(data: r.rest(), encoding: .utf8) else { return nil }
    self.init(code: code, flags: flags, value: value, reason: reason)
  }
}
