// When a decoded frame orders the stream window front. Pure: no window, no clock.
// Only the first frame of a live session reveals a hidden window (Start after Stop, 7b9d6c2); a window hidden later (user, test hook,
// occlusion) stays hidden while frames keep arriving, otherwise the view never reports hidden and the server never pauses video.
enum StreamReveal {
  static func onFrame(sessionLive: Bool, firstFrame: Bool, menuBarOnly: Bool, windowVisible: Bool) -> Bool {
    sessionLive && firstFrame && !menuBarOnly && !windowVisible
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: Bool, _ want: Bool) { if got != want { bad.append("stream-reveal \(name): got \(got), want \(want)") } }
    expect("first frame, window hidden", onFrame(sessionLive: true, firstFrame: true, menuBarOnly: false, windowVisible: false), true)
    expect("later frame, window hidden", onFrame(sessionLive: true, firstFrame: false, menuBarOnly: false, windowVisible: false), false)
    expect("first frame, window visible", onFrame(sessionLive: true, firstFrame: true, menuBarOnly: false, windowVisible: true), false)
    expect("first frame, menu bar only", onFrame(sessionLive: true, firstFrame: true, menuBarOnly: true, windowVisible: false), false)
    expect("first frame, session stopped", onFrame(sessionLive: false, firstFrame: true, menuBarOnly: false, windowVisible: false), false)
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}

// When a decoded frame may close the status window. Decoder skips onFormat for an equal reused format, so Stop→Start
// with an existing stream window never reaches noteFormat/makeWindow; the frame path must dismiss. Pairing and Cancel keep it.
enum StatusDismiss {
  static func keepsStatus(_ phase: UserPhase?) -> Bool {
    switch phase {
    case .pairing?, .waitingToPair?, .rejected?, .cancelled?, .denied?: return true
    default: return false
    }
  }

  static func onFrame(statusOpen: Bool, sessionLive: Bool, hasStreamWindow: Bool, phase: UserPhase?) -> Bool {
    statusOpen && sessionLive && hasStreamWindow && !keepsStatus(phase)
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: Bool, _ want: Bool) { if got != want { bad.append("status-dismiss \(name): got \(got), want \(want)") } }
    let connecting = UserPhase.connecting(server: "mini", via: "Thunderbolt")
    let connected = UserPhase.connected(server: "mini", via: "Thunderbolt")
    let noResponse = UserPhase.noResponse(server: "mini", via: "Thunderbolt", reason: "refused")
    let pairing = UserPhase.pairing(server: "mini", serverID: "id", otherID: nil, attemptsLeft: nil, stale: false)
    expect("frame, existing window, connecting", onFrame(statusOpen: true, sessionLive: true, hasStreamWindow: true, phase: connecting), true)
    expect("frame, existing window, connected", onFrame(statusOpen: true, sessionLive: true, hasStreamWindow: true, phase: connected), true)
    expect("frame, existing window, noResponse", onFrame(statusOpen: true, sessionLive: true, hasStreamWindow: true, phase: noResponse), true)
    expect("frame, pairing keeps status", onFrame(statusOpen: true, sessionLive: true, hasStreamWindow: true, phase: pairing), false)
    expect("no status open", onFrame(statusOpen: false, sessionLive: true, hasStreamWindow: true, phase: connected), false)
    expect("no stream window yet", onFrame(statusOpen: true, sessionLive: true, hasStreamWindow: false, phase: connected), false)
    expect("session stopped", onFrame(statusOpen: true, sessionLive: false, hasStreamWindow: true, phase: connected), false)
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}
