import AcuShared
import Foundation

// The stale plate over a shown frame. Pure: no view, no link, no clock. `App.applyStale` and `App.present` apply the answer.
// Words for phases come from `UserPhase.staleLabel`; the lock words are `StaleMarker.screenLockLabel`.

// Last screenLock byte of THIS connection. A byte arrives only on an edge or at promote, so a new live connection starts unlocked and
// waits for its own byte (the server sends it at promote when the screen is locked or asleep).
struct ScreenLockState {
  private(set) var state = ScreenState.unlocked
  mutating func received(_ state: ScreenState) { self.state = state }
  mutating func connectionLive() { state = .unlocked }
}

enum StalePlate {
  // Nil: the plate is hidden. A phase label wins over the lock label; both need a shown frame.
  static func label(phase: UserPhase, shownFrame: Bool, screen: ScreenState) -> String? {
    guard shownFrame else { return nil }
    if let words = phase.staleLabel { return words }
    switch screen {
    case .unlocked: return nil
    case .locked: return StaleMarker.screenLockLabel
    case .asleep: return StaleMarker.screenAsleepLabel
    }
  }

  // `--plate-check`: prints ok and exits 0, or the failing cases to stderr and exits 1.
  static func runAndExit() -> Never {
    if let bad = selfCheck() { fputs("plate-check: \(bad)\n", stderr); exit(1) }
    print("plate-check: ok")
    exit(0)
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: String?, _ want: String?) {
      if got != want { bad.append("\(name): got \(got.map { "\"\($0)\"" } ?? "hidden"), want \(want.map { "\"\($0)\"" } ?? "hidden")") }
    }
    let lockWords = StaleMarker.screenLockLabel
    let live = UserPhase.connected(server: "studio-mini", via: "Thunderbolt")

    // Item 1: the lock marker belongs to one connection.
    var lock = ScreenLockState()
    lock.received(.locked)
    expect("locked, same connection", label(phase: live, shownFrame: true, screen: lock.state), lockWords)
    lock.connectionLive()
    expect("lock plate after reconnect, no byte yet", label(phase: live, shownFrame: true, screen: lock.state), nil)
    lock.received(.locked)
    expect("lock byte of the new connection", label(phase: live, shownFrame: true, screen: lock.state), lockWords)
    lock.received(.unlocked)
    expect("unlocked byte", label(phase: live, shownFrame: true, screen: lock.state), nil)

    // Display asleep has its own words; a phase label still wins; no frame, no plate.
    lock.received(.asleep)
    expect("asleep", label(phase: live, shownFrame: true, screen: lock.state), StaleMarker.screenAsleepLabel)
    expect("asleep, no frame", label(phase: live, shownFrame: false, screen: lock.state), nil)
    expect("asleep, stopped", label(phase: .stopped(reason: ""), shownFrame: true, screen: lock.state), "AcuLux Server stopped streaming")
    lock.received(.locked)
    expect("asleep then locked", label(phase: live, shownFrame: true, screen: lock.state), lockWords)
    lock.received(.unlocked)

    // Item 2: a manual retry keeps a plate over the frozen frame.
    let retryPhases: [(String, UserPhase)] = [
      ("searching", .searching),
      ("notFound", .notFound),
      ("connecting", .connecting(server: "studio-mini", via: nil)),
      ("noResponse", .noResponse(server: "studio-mini", via: "Wi-Fi", reason: "no answer within 5 seconds")),
    ]
    for (name, phase) in retryPhases {
      expect("\(name) after retry, frame shown", label(phase: phase, shownFrame: true, screen: .unlocked), "Reconnecting…")
      expect("\(name), frame shown, locked", label(phase: phase, shownFrame: true, screen: .locked), "Reconnecting…")
      expect("\(name), no frame yet", label(phase: phase, shownFrame: false, screen: .unlocked), nil)
    }

    // Unchanged: other phases, lock, no frame.
    expect("connected, unlocked", label(phase: live, shownFrame: true, screen: .unlocked), nil)
    expect("connected, locked, no frame", label(phase: live, shownFrame: false, screen: .locked), nil)
    expect("denied, unlocked", label(phase: .denied, shownFrame: true, screen: .unlocked), nil)
    expect("denied, locked", label(phase: .denied, shownFrame: true, screen: .locked), lockWords)
    expect("cancelled, locked", label(phase: .cancelled(server: "studio-mini"), shownFrame: true, screen: .locked), lockWords)
    expect("unreachable", label(phase: .unreachable(server: "studio-mini", via: nil, cause: "", stalled: false), shownFrame: true, screen: .unlocked), "Reconnecting…")
    expect("unreachable stalled", label(phase: .unreachable(server: "studio-mini", via: nil, cause: "no answer", stalled: true), shownFrame: true, screen: .locked), "Reconnecting… no answer")
    expect("stopped", label(phase: .stopped(reason: ""), shownFrame: true, screen: .unlocked), "AcuLux Server stopped streaming")
    expect("stopped, locked", label(phase: .stopped(reason: ""), shownFrame: true, screen: .locked), "AcuLux Server stopped streaming")
    expect("replaced by same client", label(phase: .stopped(reason: byeReplacedBySameClient), shownFrame: true, screen: .unlocked), "This Mac connected again")
    expect("pairing", label(phase: .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: nil, stale: false), shownFrame: true, screen: .unlocked), "Enter the pairing code in the AcuLux Client window")
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}
