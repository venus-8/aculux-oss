import AcuShared
import Foundation

// Settings of a no-argument launch. Flag launches never read this.
// size/fps/profile/port/cursor/prores/udpPayload have no UI; they exist as keys so `defaults write dev.acu-lux.server <key>` can change them.
final class ServerSettings {
  static let suite = "dev.acu-lux.server"
  static let keys = ["size", "fps", "profile", "port", "cursor", "codec", "prores", "transport", "udpPayload", "keepAwake", "logFiles", "presence", "showLog", "openAtLogin", "requirePairingCode"]
  private let d: UserDefaults

  init() {
    // UserDefaults(suiteName:) rejects the app's own bundle id; the standard domain of the bundle is the same domain.
    d = Bundle.main.bundleIdentifier == Self.suite ? .standard : (UserDefaults(suiteName: Self.suite) ?? .standard)
    d.register(defaults: [
      "size": "5120x2880", "fps": 60, "profile": "444", "port": Int(Acu.defaultPort), "cursor": "overlay", "codec": "auto", "prores": "4444",
      "transport": "udp", "udpPayload": UdpVideo.defaultPayload, "keepAwake": false, "logFiles": false, "presence": "dock", "showLog": false, "openAtLogin": true, "requirePairingCode": false,
    ])
  }

  // Once, on a real UI launch (not `ACU_UI_RENDER` / `ACU_UI_SELFTEST`, which share this defaults domain with the installed server).
  // Old hostname pairing and the unused auth code are dropped. `serverId` is not a secret.
  func migratePairingV1() {
    d.removeObject(forKey: "pairedHosts")
    d.removeObject(forKey: "pairNext")
    d.removeObject(forKey: "authCode")
  }

  func ensureServerId() -> UUID? { Pairing.ensureIdentity(defaults: d, key: Pairing.serverIdKey) }

  func string(_ k: String) -> String { d.string(forKey: k) ?? "" }
  func int(_ k: String) -> Int { d.integer(forKey: k) }
  func bool(_ k: String) -> Bool { d.bool(forKey: k) }

  func set(_ k: String, _ v: Any) {
    d.set(v, forKey: k)
    acuLog("ui: setting \(k) = \(v)")
  }

  var summary: String { Self.keys.map { "\($0)=\(d.object(forKey: $0).map { "\($0)" } ?? "")" }.joined(separator: " ") }
}
