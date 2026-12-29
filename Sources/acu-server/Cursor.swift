import AcuShared
import CoreGraphics
import Foundation

// Cursor as metadata. Polls the system pointer at 120 Hz on its own queue and sends small messages through `send`
// (Streamer.sendControl, which only hops onto the streamer queue to hand the bytes to the NWConnection; the video path and the
// in-flight counter are untouched).
final class CursorSender {
  private let q = DispatchQueue(label: "acu.cursor")
  private let vid: CGDirectDisplayID
  private let send: (Data) -> Void
  private var timer: DispatchSourceTimer?
  private var connected = false
  private var shape: (id: UInt32, wire: Data)?
  private var shapeKey = ""
  private var nextShapeId: UInt32 = 1
  private var sentShapeId: UInt32 = 0
  private var last: CursorMessage?
  private var lastSendNs: UInt64 = 0, lastShapeCheckNs: UInt64 = 0
  private var loggedFallback = false

  init(display: CGDirectDisplayID, send: @escaping (Data) -> Void) { vid = display; self.send = send }

  func start() {
    let t = DispatchSource.makeTimerSource(queue: q)
    t.schedule(deadline: .now(), repeating: .microseconds(8333), leeway: .milliseconds(1))
    t.setEventHandler { [weak self] in self?.tick() }
    t.resume()
    timer = t
  }

  func stop() { timer?.cancel(); timer = nil }

  // Called by the streamer when a client's connection becomes ready or goes away; the new client gets shape then position.
  func clientConnected() { q.async { self.connected = true; self.sentShapeId = 0; self.last = nil } }
  func clientGone() { q.async { self.connected = false } }

  private func tick() {
    let now = DispatchTime.now().uptimeNanoseconds
    if now - lastShapeCheckNs >= 50_000_000 || shape == nil { lastShapeCheckNs = now; refreshShape() }
    guard connected, let shape, let p = CGEvent(source: nil)?.location else { return }
    let b = CGDisplayBounds(vid)
    let m = CursorMessage(x: Float(p.x - b.origin.x), y: Float(p.y - b.origin.y), dispW: Float(b.width), dispH: Float(b.height),
                          visible: b.contains(p), shapeId: shape.id)
    if sentShapeId != shape.id { send(shape.wire); sentShapeId = shape.id }
    if m == last && now - lastSendNs < 1_000_000_000 { return }
    last = m; lastSendNs = now
    send(wireMessage(.cursor, m.payload()))
  }

  private func refreshShape() {
    guard let (snap, fromSystem) = CursorShape.current() else { return }
    if !fromSystem && !loggedFallback { loggedFallback = true; acuLog("cursor: NSCursor.currentSystem unavailable, using the fallback arrow") }
    if snap.key == shapeKey { return }
    shapeKey = snap.key
    let id = nextShapeId; nextShapeId += 1
    shape = (id, wireMessage(.cursorShape, CursorShapeMessage(id: id, hotX: snap.hotX, hotY: snap.hotY, png: snap.png).payload()))
  }
}
