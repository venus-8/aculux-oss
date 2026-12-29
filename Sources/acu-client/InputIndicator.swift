import AcuShared
import AppKit

// Where the user's input is. Main thread only. `decide` does not read the pointer, so `--input-indicator-check` can call it.
// Universal Control off: keys go to the mini exactly when capture is on (stream window key and pointer over the picture), so the indicator is that condition: mini only with both, otherwise MacBook (orange). A pause inside the window
// does not count. The server's event ages stay stale during capture (injected keys do not reset CGEventSource, and a
// still cursor's move-age climbs), so those ages are not the rule in this mode.
// Universal Control on: capture is never active. The most recent input event wins. Mini age comes from inputState, aged
// again by the time since arrival. MacBook age is the time since this Mac's pointer last moved. Universal Control parks
// that pointer, so the mini wins.
final class InputIndicator {
  enum State { case mini, macbook, unknown }
  struct Sample {
    var connected: Bool
    var haveState: Bool
    var stateAge: TimeInterval
    var miniAge: TimeInterval
    var macAge: TimeInterval
    var pointerOnVirtual: Bool
    var overPicture: Bool
    var windowKey: Bool
    var useUniversalControl: Bool
  }

  private(set) var state = State.unknown
  private(set) var viaCapture = false
  private(set) var pointerOnVirtual = false
  private var last: InputStateMessage?, lastAt = Date.distantPast
  private var macPoint = NSEvent.mouseLocation, macMovedAt = Date()  // launch counts as a move: MacBook until the mini shows newer input

  func receive(_ m: InputStateMessage, now: Date = Date()) { last = m; lastAt = now }

  // Returns a log line when the state changed. `acu` is capture landing on the virtual display. `mini` without that
  // is not acu-lux (Universal Control, or a keyboard on the mini). `macbook` means the next key stays on this Mac.
  @discardableResult
  func tick(connected: Bool, capturing: Bool, overPicture: Bool, windowKey: Bool, useUniversalControl: Bool, now: Date = Date()) -> String? {
    let p = NSEvent.mouseLocation
    if p != macPoint { macPoint = p; macMovedAt = now }
    let fresh = last != nil && now.timeIntervalSince(lastAt) <= 3
    if fresh, let m = last { pointerOnVirtual = m.pointerOnVirtual }
    let miniAge = last.map { Double(min($0.secondsSinceMouse, $0.secondsSinceKey)) + now.timeIntervalSince(lastAt) } ?? 0
    let sample = Sample(connected: connected, haveState: last != nil, stateAge: now.timeIntervalSince(lastAt),
                        miniAge: miniAge, macAge: now.timeIntervalSince(macMovedAt),
                        pointerOnVirtual: fresh ? (last?.pointerOnVirtual ?? false) : pointerOnVirtual,
                        overPicture: overPicture, windowKey: windowKey, useUniversalControl: useUniversalControl)
    let (new, why) = Self.decide(sample)
    let acu = capturing && new == .mini
    guard new != state || acu != viaCapture else { return nil }
    state = new
    viaCapture = acu
    return "input: \(Self.label(new, viaCapture: acu)) (\(why))"
  }

  static func decide(_ s: Sample) -> (State, String) {
    if !s.connected { return (.unknown, "not connected") }
    if !s.useUniversalControl {
      if !s.overPicture { return (.macbook, "pointer outside the window") }
      if !s.windowKey { return (.macbook, "pointer in the window, window not key") }
      return (.mini, "pointer in the window, window key")
    }
    if !s.haveState || s.stateAge > 3 {
      return (.unknown, s.haveState ? "no inputState for 3 s" : "no inputState from the server")
    }
    let wherePtr = s.pointerOnVirtual ? "on" : "off"
    let new: State = s.miniAge < s.macAge ? .mini : .macbook
    return (new, String(format: "mini age %.1f s, macbook age %.1f s, pointer %@ virtual", s.miniAge, s.macAge, wherePtr))
  }

  static func label(_ state: State, viaCapture: Bool) -> String {
    if viaCapture { return "acu" }
    switch state {
    case .mini: return "mini"
    case .macbook: return "macbook"
    case .unknown: return "unknown"
    }
  }

  // Nil when every case matches. No window, no pointer, no HID.
  static func selfCheck() -> String? {
    func s(connected: Bool = true, have: Bool = true, stateAge: TimeInterval = 0, mini: TimeInterval = 0, mac: TimeInterval = 0, on: Bool = true, over: Bool = true, key: Bool = true, uc: Bool = true) -> Sample {
      Sample(connected: connected, haveState: have, stateAge: stateAge, miniAge: mini, macAge: mac, pointerOnVirtual: on, overPicture: over, windowKey: key, useUniversalControl: uc)
    }
    let cases: [(String, Sample, State)] = [
      ("offline", s(connected: false), .unknown),
      ("no state", s(have: false, stateAge: 10), .unknown),
      ("stale", s(stateAge: 3.1), .unknown),
      ("parked", s(mini: 0.2, mac: 5), .mini),
      ("local", s(mini: 5, mac: 0.1), .macbook),
      ("tie", s(mini: 0, mac: 0), .macbook),
      ("uc on window not key", s(mini: 0.2, mac: 5, key: false), .mini),
      ("uc off capture", s(mini: 5, mac: 0, uc: false), .mini),
      ("uc off capture, pointer not on virtual", s(mini: 5, mac: 0, on: false, uc: false), .mini),
      ("uc off outside", s(mini: 0, mac: 0, over: false, uc: false), .macbook),
      ("uc off window not key", s(mini: 0, mac: 0, over: true, key: false, uc: false), .macbook),
    ]
    let bad = cases.compactMap { name, sample, want -> String? in
      let got = decide(sample).0
      return got == want ? nil : "\(name): \(got)"
    }
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }

  var hudRow: String {
    switch state {
    case .mini:
      let name = viaCapture ? "acu" : "mini"
      return name + (pointerOnVirtual ? "" : " (pointer off the virtual display)")
    case .macbook: return "MacBook"
    case .unknown: return "unknown"
    }
  }
  // Orange (MacBook) always; green (mini, including capture) only when the toolbar toggle is on.
  func borderColor(showMini: Bool) -> NSColor? {
    switch state { case .mini: showMini ? HUDStyle.inputMini : nil; case .macbook: HUDStyle.inputMac; case .unknown: nil }
  }
}
