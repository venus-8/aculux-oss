import AcuShared
import AppKit
import CoreGraphics
import Foundation

// Opens Spotlight on the mini for the client's `systemAction` message. The client names the action; this file decides how, from the
// mini's own settings: the Spotlight symbolic hotkey (`com.apple.symbolichotkeys`, `AppleSymbolicHotKeys`, id 64) is posted as a key combo through
// `InputInject.postKey` when it is enabled; when it is disabled or unreadable (read on the measured mini: id 64 stored as Cmd-Space with enabled = 0)
// the Apps launcher (Apps.app, com.apple.apps.launcher, what the MacBook pinch itself opens) is opened instead. Called from `Streamer.noteInput` on `q`.
struct SpotlightHotkey: Equatable {
  var keyCode: UInt16
  var flags: UInt64
}

enum SpotlightAction {
  static let hotkeyID = "64"
  // Spotlight.app is not launchable via LaunchServices ("miscellaneous error", seen 2026-11-26), so the fallback opens Apps.app.
  static let appPath = "/System/Applications/Apps.app"
  static var appName: String { URL(fileURLWithPath: appPath).lastPathComponent }
  // Cmd-Space, what macOS ships. Used when the preference has no entry for id 64 (macOS writes only the entries a user changed; from memory, not checked).
  static let defaultHotkey = SpotlightHotkey(keyCode: 49, flags: CGEventFlags.maskCommand.rawValue)
  // NSEvent modifier masks as stored in `parameters[2]`; the bit values equal `CGEventFlags` (Shift, Control, Option, Command, fn).
  private static let modifierMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000 | 0x800000

  enum Route: Equatable {
    case hotkey(SpotlightHotkey, source: String)  // source: "preference" or "default"
    case openApp(reason: String)
  }

  // Pure. `hotkeys` is the `AppleSymbolicHotKeys` dictionary (nil when the preference is absent).
  static func route(from hotkeys: [String: Any]?) -> Route {
    guard let entry = hotkeys?[hotkeyID] as? [String: Any] else { return .hotkey(defaultHotkey, source: "default") }
    guard let enabled = (entry["enabled"] as? NSNumber)?.boolValue else { return .openApp(reason: "hotkey entry has no enabled flag") }
    guard enabled else { return .openApp(reason: "hotkey disabled") }
    guard let value = entry["value"] as? [String: Any], let params = value["parameters"] as? [Any], params.count >= 3,
          let code = (params[1] as? NSNumber)?.int64Value, let mods = (params[2] as? NSNumber)?.int64Value,
          code >= 0, code < 0xFFFF, mods >= 0 else { return .openApp(reason: "hotkey parameters unreadable") }
    // Key code 65535 means "no key"; a combo of modifiers alone is not a Spotlight trigger this file can post.
    return .hotkey(SpotlightHotkey(keyCode: UInt16(code), flags: UInt64(mods) & modifierMask), source: "preference")
  }

  static func readHotkeys() -> [String: Any]? {
    CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any]
  }

  // Posts or opens, then reports through `log`: one line for the route, one for the result of an app open (asynchronous, on main).
  static func perform(log: @escaping (String) -> Void) {
    let route = route(from: readHotkeys())
    switch route {
    case .hotkey(let hk, let source):
      let down = KeyEventMessage(phase: KeyEventMessage.down, keyCode: hk.keyCode, modifierFlags: hk.flags)
      let up = KeyEventMessage(phase: KeyEventMessage.up, keyCode: hk.keyCode, modifierFlags: hk.flags)
      let ok = InputInject.postKey(down) && InputInject.postKey(up)
      log("action: spotlight via hotkey keyCode \(hk.keyCode) flags 0x\(String(hk.flags, radix: 16)) (\(source)), \(ok ? "posted" : "post failed")")
    case .openApp(let reason):
      log("action: spotlight by opening \(appName) (\(reason))")
      DispatchQueue.main.async {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: NSWorkspace.OpenConfiguration()) { _, error in
          log("action: spotlight open \(error.map { "failed: \($0.localizedDescription)" } ?? "ok")")
        }
      }
    }
  }

  // Pure; no preference read, nothing posted. Run by `--input-wire-check`.
  static func selfCheck() -> String? {
    var bad: [String] = []
    func entry(_ enabled: Bool, _ params: [Int]) -> [String: Any] {
      ["enabled": enabled, "value": ["parameters": params, "type": "standard"] as [String: Any]]
    }
    func expect(_ name: String, _ got: Route, _ want: Route) { if got != want { bad.append("Spotlight \(name): \(got), want \(want)") } }
    let cmdSpace = SpotlightHotkey(keyCode: 49, flags: 0x100000)
    expect("nil preference", route(from: nil), .hotkey(defaultHotkey, source: "default"))
    expect("no entry", route(from: ["60": entry(true, [32, 49, 262144])]), .hotkey(defaultHotkey, source: "default"))
    expect("enabled cmd-space", route(from: ["64": entry(true, [32, 49, 1048576])]), .hotkey(cmdSpace, source: "preference"))
    expect("disabled (the mini's state)", route(from: ["64": entry(false, [32, 49, 1048576])]), .openApp(reason: "hotkey disabled"))
    expect("enabled ctrl-opt-space", route(from: ["64": entry(true, [32, 49, 786432])]), .hotkey(SpotlightHotkey(keyCode: 49, flags: 0xC0000), source: "preference"))
    expect("no key", route(from: ["64": entry(true, [65535, 65535, 1048576])]), .openApp(reason: "hotkey parameters unreadable"))
    expect("short parameters", route(from: ["64": entry(true, [32, 49])]), .openApp(reason: "hotkey parameters unreadable"))
    expect("no value", route(from: ["64": ["enabled": true]]), .openApp(reason: "hotkey parameters unreadable"))
    expect("no enabled flag", route(from: ["64": ["value": [String: Any]()]]), .openApp(reason: "hotkey entry has no enabled flag"))
    expect("unknown modifier bits dropped", route(from: ["64": entry(true, [32, 49, 0x100000 | 0x10])]), .hotkey(cmdSpace, source: "preference"))
    let msg = SystemActionMessage(action: SystemActionMessage.spotlight)
    if SystemActionMessage(payload: msg.payload()) != msg { bad.append("Spotlight action wire round trip") }
    if SystemActionMessage(payload: Data([2])) != nil { bad.append("Spotlight unknown action accepted") }
    if SystemActionMessage(payload: Data([1, 0])) != nil { bad.append("Spotlight long action accepted") }
    if SystemActionMessage(payload: Data()) != nil { bad.append("Spotlight empty action accepted") }
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}
