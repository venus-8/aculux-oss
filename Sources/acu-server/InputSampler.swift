import AcuShared
import CoreGraphics
import Foundation

// Input state for the client's indicator. Main queue only. "Input event" = the pointer location changed (UC moves the mini's cursor,
// measured 2026-11-04) or a CGEventSource age shrank (no permission needed; whether UC events reset it is not measured).
@MainActor final class InputSampler {
  private let vid: CGDirectDisplayID
  private let send: (Data) -> Void
  private var timer: DispatchSourceTimer?
  private var connected = false, needSend = false
  private var lastPoint = CGPoint(x: -1e9, y: -1e9)
  private var lastMoveNs: UInt64 = 0
  private var lastWhere = ""
  private var lastMouseAge = Float.greatestFiniteMagnitude, lastKeyAge = Float.greatestFiniteMagnitude
  private var lastSendNs: UInt64 = 0
  private static let mouseTypes: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel]
  private static let keyTypes: [CGEventType] = [.keyDown, .flagsChanged]

  init(display: CGDirectDisplayID, send: @escaping (Data) -> Void) { vid = display; self.send = send }

  func start() {
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now() + 0.1, repeating: .milliseconds(100), leeway: .milliseconds(5))
    t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }  // timer queue is .main
    t.resume()
    timer = t
  }
  func stop() { timer?.cancel(); timer = nil; connected = false }
  func clientConnected() { connected = true; needSend = true }
  func clientGone() { connected = false }

  private static func youngest(_ types: [CGEventType]) -> Float {
    var best = Float(3600)
    for t in types { best = min(best, Float(min(3600, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t)))) }
    return best
  }

  private func tick() {
    guard let p = CGEvent(source: nil)?.location else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    var d: CGDirectDisplayID = 0
    var c: UInt32 = 0
    CGGetDisplaysWithPoint(p, 1, &d, &c)
    let whereIs = c == 0 ? "none" : d == vid ? "VIRTUAL" : "display \(d)"
    var why: [String] = []
    if p != lastPoint {
      if lastPoint.x > -1e8 { lastMoveNs = now }
      lastPoint = p
      why.append("move")
    }
    if whereIs != lastWhere { acuLog("input: pointer on \(whereIs)"); lastWhere = whereIs; why.append("where") }
    let sinceMove = lastMoveNs == 0 ? Float(3600) : min(3600, Float(now - lastMoveNs) / 1e9)
    let cgMouse = Self.youngest(Self.mouseTypes), cgKey = Self.youngest(Self.keyTypes)
    let ma = min(sinceMove, cgMouse), ka = cgKey
    if ma < lastMouseAge || ka < lastKeyAge { why.append("age") }
    lastMouseAge = ma; lastKeyAge = ka
    let heartbeat = now - lastSendNs >= 1_000_000_000
    guard connected, !why.isEmpty || needSend || heartbeat else { return }
    if needSend { why.append("connect") }
    if why.isEmpty { why.append("heartbeat") }
    needSend = false; lastSendNs = now
    send(wireMessage(.inputState, InputStateMessage(pointerOnVirtual: whereIs == "VIRTUAL", x: Int32(p.x.rounded()), y: Int32(p.y.rounded()),
                                                    secondsSinceMouse: ma, secondsSinceKey: ka).payload()))
  }
}
