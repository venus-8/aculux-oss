import Foundation

// System Universal Control for this user on this Mac. Suite `com.apple.universalcontrol`, current host.
// `Disable` true is off; absent or false is on. Not `UserDefaults`: that domain is not ByHost.
// The system value is the truth: the overlay, the window title, the Settings checkbox and capture all read it fresh. `write` runs only on the user's checkbox toggle; a non-bool is left in place. No notification: the log line is the record.
enum UniversalControl {
  private static let suite = "com.apple.universalcontrol" as CFString
  private static let key = "Disable" as CFString

  // Capture runs only while the system feature is off (Disable true). Absent or false is on: capture stays inactive.
  static func captureActive(liveDisable: Bool?) -> Bool { !enabled(disable: liveDisable) }

  // Fresh read of the system state for the capture decision. Does not write.
  static func liveCaptureActive() -> Bool { captureActive(liveDisable: readDisable()) }

  // Fresh read of the system state for the checkbox. Does not write.
  static func liveEnabled() -> Bool { enabled(disable: readDisable()) }

  // "true" means the system feature is on.
  static func enabled(disable: Bool?) -> Bool { disable != true }

  // The `Disable` value to write. Use on → false, use off → true.
  static func disableValue(use: Bool) -> Bool { !use }

  // Absent is nil. A CFBoolean is that bool. A present non-bool is also nil and is not a value to write over: `sync` reads the type.
  static func readDisable() -> Bool? {
    switch stored() {
    case .absent, .other: return nil
    case .bool(let v): return v
    }
  }

  // Fresh read. Does not write.
  static func statusText() -> String {
    switch stored() {
    case .other: return "unreadable"
    case .absent: return enabled(disable: nil) ? "on" : "off"
    case .bool(let v): return enabled(disable: v) ? "on" : "off"
    }
  }

  // The user's explicit toggle in Settings is the only caller. No launch, flag or test path writes.
  // Read first. A non-bool is left in place. An equal bool is not written again.
  static func write(use: Bool) -> String {
    let want = disableValue(use: use)
    switch stored() {
    case .other:
      return "uc: Disable is not a bool"
    case .bool(let live) where live == want:
      return use ? "uc: on" : "uc: off"
    case .absent, .bool:
      CFPreferencesSetValue(key, want ? kCFBooleanTrue : kCFBooleanFalse, suite, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
      CFPreferencesSynchronize(suite, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
      return use ? "uc: on (wrote)" : "uc: off (wrote)"
    }
  }

  // Mapping only. No preference read or write.
  static func selfCheck() -> String? {
    if enabled(disable: nil) != true { return "enabled(nil)" }
    if enabled(disable: false) != true { return "enabled(false)" }
    if enabled(disable: true) != false { return "enabled(true)" }
    if disableValue(use: false) != true { return "disableValue(use: false)" }
    if disableValue(use: true) != false { return "disableValue(use: true)" }
    if captureActive(liveDisable: nil) { return "captureActive(nil)" }
    if captureActive(liveDisable: false) { return "captureActive(false)" }
    if !captureActive(liveDisable: true) { return "captureActive(true)" }
    return nil
  }

  private enum Stored { case absent, bool(Bool), other }

  // `as? Bool` would coerce a number. A Swift Bool is already a bool; anything else must be a CFBoolean.
  private static func stored() -> Stored {
    guard let raw = CFPreferencesCopyValue(key, suite, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) else { return .absent }
    if type(of: raw) == Bool.self { return .bool(raw as! Bool) }
    let obj = raw as AnyObject
    guard CFGetTypeID(obj) == CFBooleanGetTypeID() else { return .other }
    let flag = obj as! CFBoolean
    return .bool(CFBooleanGetValue(flag))
  }
}
