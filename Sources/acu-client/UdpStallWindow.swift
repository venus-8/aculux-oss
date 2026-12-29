import Foundation

// The decision on one per-second window of the server's `.udpProgress`. Pure: `Link.handleProgress` feeds it the frames the server sent and the
// frames this client completed since the previous progress message.
struct UdpStallWindow {
  // Below this sent count there is nothing to judge (a window with no frame sent is idle, not bad).
  static let minSent = 1
  // A window is bad when fewer than 1 in `completedRatio` of the sent frames completed here (a healthy link completes ~all; 10% leaves room for a trickle that is still a stall).
  static let completedRatio = 10
  // Two consecutive bad windows switch to TCP: a single lossy second at 1-2 fps must not, and 2 s keeps detection within the 3 s bound.
  static let badWindowsToSwitch = 2
  // A window with nothing completed and at least this many frames sent is a certain full stall and switches at once (the earlier rule: no extra wait).
  static let fullStallSent = 10

  enum Verdict: Equatable {
    case good
    case bad(streak: Int)  // bad window number `streak` of `badWindowsToSwitch`, not yet switching
    case stalled           // switch to TCP now
  }

  private(set) var badStreak = 0

  mutating func window(sent: Int, completed: Int) -> Verdict {
    let bad = sent >= Self.minSent && completed * Self.completedRatio < sent
    guard bad else { badStreak = 0; return .good }
    badStreak += 1
    if (completed == 0 && sent >= Self.fullStallSent) || badStreak >= Self.badWindowsToSwitch { return .stalled }
    return .bad(streak: badStreak)
  }

  mutating func reset() { badStreak = 0 }

  // Nil when every case matches.
  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: [Verdict], _ want: [Verdict]) { if got != want { bad.append("\(name): \(got)") } }
    var w = UdpStallWindow()
    expect("full stall 58 sent", [w.window(sent: 58, completed: 0)], [.stalled])
    w = UdpStallWindow()
    expect("full stall 10 sent", [w.window(sent: 10, completed: 0)], [.stalled])
    w = UdpStallWindow()
    expect("full stall 2 fps needs two", [w.window(sent: 2, completed: 0), w.window(sent: 2, completed: 0)], [.bad(streak: 1), .stalled])
    w = UdpStallWindow()
    expect("trickle under 10%", [w.window(sent: 57, completed: 5), w.window(sent: 57, completed: 5)], [.bad(streak: 1), .stalled])
    w = UdpStallWindow()
    expect("exactly 10% is good", [w.window(sent: 50, completed: 5)], [.good])
    w = UdpStallWindow()
    expect("healthy 1 fps", [w.window(sent: 1, completed: 1), w.window(sent: 1, completed: 1), w.window(sent: 2, completed: 2)], [.good, .good, .good])
    w = UdpStallWindow()
    expect("healthy 57 fps", [w.window(sent: 57, completed: 57), w.window(sent: 58, completed: 41)], [.good, .good])
    w = UdpStallWindow()
    expect("idle window", [w.window(sent: 0, completed: 0)], [.good])
    w = UdpStallWindow()
    expect("one bad then good then bad", [w.window(sent: 3, completed: 0), w.window(sent: 3, completed: 3), w.window(sent: 3, completed: 0)], [.bad(streak: 1), .good, .bad(streak: 1)])
    w = UdpStallWindow()
    expect("two bad", [w.window(sent: 3, completed: 0), w.window(sent: 1, completed: 0)], [.bad(streak: 1), .stalled])
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}
