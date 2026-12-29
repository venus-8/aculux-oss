import AcuShared
import AppKit
import Carbon
import Foundation

// What the guard dropped, by kind: key down/up, modifier flags, button down/up. Moves, drags and scrolls are not a state change and are not here.
struct DropKinds: Equatable {
  var keyDown = 0, keyUp = 0, flags = 0, buttonDown = 0, buttonUp = 0
  var isEmpty: Bool { self == DropKinds() }
  mutating func add(_ o: DropKinds) { keyDown += o.keyDown; keyUp += o.keyUp; flags += o.flags; buttonDown += o.buttonDown; buttonUp += o.buttonUp }
  var text: String { "key down \(keyDown) up \(keyUp), flags \(flags), button down \(buttonDown) up \(buttonUp)" }
  static func of(_ type: MessageType, _ payload: Data) -> DropKinds {
    var k = DropKinds()
    switch type {
    case .keyEvent:
      switch KeyEventMessage(payload: payload)?.phase {
      case KeyEventMessage.down: k.keyDown = 1
      case KeyEventMessage.up: k.keyUp = 1
      case KeyEventMessage.flags: k.flags = 1
      default: break
      }
    case .pointerEvent:
      switch PointerEventMessage(payload: payload)?.kind {
      case PointerEventMessage.down: k.buttonDown = 1
      case PointerEventMessage.up: k.buttonUp = 1
      default: break
      }
    default: break
    }
    return k
  }
}

// Counters for events handed to `Link.sendInput`. Written on the link queue, read once per second on main.
final class InputCounters {
  struct Snapshot { var keys = 0, pointer = 0, scroll = 0, dropped = 0, guardState = "", delayN = 0, delaySum = 0.0, delayMax = 0.0
    var queueN = 0, queueSum = 0.0, queueMax = 0.0
    var drops = DropKinds()
    var buttons = ButtonTally() }  // Button downs/ups handed to the link
  private let lock = NSLock()
  private var s = Snapshot()
  func sent(_ type: MessageType, _ payload: Data) {
    lock.lock(); defer { lock.unlock() }
    switch type {
    case .keyEvent: s.keys += 1
    case .pointerEvent:
      s.pointer += 1
      if let msg = PointerEventMessage(payload: payload) { s.buttons.note(msg) }
    case .scrollEvent: s.scroll += 1
    default: break
    }
  }
  // Seconds from the NSEvent's own timestamp to the hand-off to the link; main thread writes, once per event.
  func delay(_ seconds: TimeInterval) {
    lock.lock(); s.delayN += 1; s.delaySum += seconds; s.delayMax = max(s.delayMax, seconds); lock.unlock()
  }
  // Pointer events only: seconds from the NSEvent's timestamp to the handler receiving it (AppKit-side lateness).
  func pointerQueue(_ seconds: TimeInterval) {
    lock.lock(); s.queueN += 1; s.queueSum += seconds; s.queueMax = max(s.queueMax, seconds); lock.unlock()
  }
  func dropped(guardState: String, kinds: DropKinds = DropKinds()) {
    lock.lock(); s.dropped += 1; s.guardState = guardState; s.drops.add(kinds); lock.unlock()
  }
  // Counts since the last call; `guardState` is the state at the latest drop.
  func take() -> Snapshot {
    lock.lock(); defer { lock.unlock() }
    let out = s
    s.keys = 0; s.pointer = 0; s.scroll = 0; s.dropped = 0; s.delayN = 0; s.delaySum = 0; s.delayMax = 0
    s.queueN = 0; s.queueSum = 0; s.queueMax = 0; s.drops = DropKinds(); s.buttons = ButtonTally()
    return out
  }
}

// Pure decision for the per-second stall markers. Every marker contains `STALL`. Lines come out once at start and once at end, never per tick.
struct StallMachine {
  static let noEventsTicks = 2  // HID active and nothing delivered to the view for this many seconds in a row
  static let cursorStallTicks = 2  // seconds with pointer events sent and no cursor message back, in a row
  // Why a cursor message is the echo (Sources/acu-server/Cursor.swift:5-49): in `--cursor overlay` mode `CursorSender` polls the system
  // pointer at 120 Hz and sends a `.cursor` message on every change AND at least once per second while unchanged (the 1 s heartbeat at
  // Cursor.swift:46). So while the server->client path works, a cursor message arrives every second at the latest, and 2 s of pointer
  // events sent without one means the server stopped sending or the link stalled; it does NOT mean "not injected" (the heartbeat arrives
  // anyway). In `--cursor video` mode no `.cursor` message is ever sent (ServerController.swift:286); `cursorSeen` stays false and the
  // marker is off. Injection is judged from the server's `server input: keys/pointer/scroll` line in the same log.

  struct Sample {
    var keys = 0, pointer = 0, scroll = 0, dropped = 0
    var drops = DropKinds()  // This second's drops by kind
    var buttons = ButtonTally()  // This second's button downs/ups handed to the link
    var held = ""  // What the client believes is down, for the stall edge lines
    var guardState = ""
    var delayN = 0, delayAvgMs = 0.0, delayMaxMs = 0.0  // MacBook main-thread delay of the events handed to the link
    var queueN = 0, queueAvgMs = 0.0, queueMaxMs = 0.0  // AppKit-side lateness of the pointer events sent
    var receivedEvents = 0  // input events the stream view delivered to capture this second
    var hidActive = false  // the MacBook's HID produced an event in the last second (independent of delivery)
    var viewWatched = false  // stream window visible on the active Space, key, app active, pointer over the picture
    var details = ""  // window key, app active, pointer, capture, secure input, UC: appended to a no-events start line
    var connected = false
    var cursorMsgs = 0  // `.cursor` messages from the server this second
    var cursorSeen = false  // at least one `.cursor` message on this connection (false in `--cursor video` mode)
    var cursorAge = ""  // age of the last `.cursor` message, for the start line
  }

  private var droppedSince: Int?
  private var droppedTotal = DropKinds()  // State-changing events dropped in the current episode
  private var noEventsRun = 0
  private var noEventsSince: Int?
  private var cursorRun = 0
  private var cursorSince: Int?
  private var now = 0

  mutating func tick(_ s: Sample) -> [String] {
    now += 1
    var out: [String] = []
    let sent = s.keys + s.pointer + s.scroll
    if sent > 0 || s.dropped > 0 {
      let delay = s.delayN > 0 ? String(format: " delay avg/max %.1f/%.1f ms", s.delayAvgMs, s.delayMaxMs) : ""
      let queue = s.queueN > 0 ? String(format: " pointer queue avg/max %.1f/%.1f ms", s.queueAvgMs, s.queueMaxMs) : ""
      out.append("input sent: keys \(s.keys) pointer \(s.pointer) scroll \(s.scroll) dropped \(s.dropped)" + s.buttons.suffix + delay + queue)
    }
    droppedTotal.add(s.drops)
    if s.dropped > 0 {
      if droppedSince == nil {
        droppedSince = now
        out.append("INPUT STALL (dropped) start: \(s.guardState); dropped so far: \(droppedTotal.text); client believes down: \(s.held)")
      }
    } else if sent > 0, let t = droppedSince {
      droppedSince = nil
      out.append("INPUT STALL (dropped) recovered after \(now - t) s; dropped: \(droppedTotal.text); client believes down: \(s.held)")
      droppedTotal = DropKinds()
    }

    if s.viewWatched && s.hidActive && s.receivedEvents == 0 {
      noEventsRun += 1
      if noEventsSince == nil, noEventsRun >= Self.noEventsTicks {
        noEventsSince = now - noEventsRun
        out.append("INPUT STALL (no events) start: HID active for \(noEventsRun) s, view got none; \(s.details)")
      }
    } else {
      noEventsRun = 0
      if let t = noEventsSince {
        noEventsSince = nil
        out.append(s.receivedEvents > 0
          ? "INPUT STALL (no events) recovered after \(now - t - 1) s"
          : "INPUT STALL (no events) ended after \(now - t - 1) s: conditions no longer hold (\(s.details))")
      }
    }

    if s.connected && s.cursorSeen && s.pointer > 0 && s.cursorMsgs == 0 {
      cursorRun += 1
      if cursorSince == nil, cursorRun >= Self.cursorStallTicks {
        cursorSince = now - cursorRun
        out.append("CURSOR STALL start: pointer sent \(s.pointer)/s, no cursor update from the server for \(cursorRun) s (connected=\(s.connected), last cursor msg age=\(s.cursorAge))")
      }
    } else {
      cursorRun = 0
      if let t = cursorSince {
        cursorSince = nil
        let n = now - t - 1
        if s.cursorMsgs > 0 { out.append("CURSOR STALL recovered after \(n) s") }
        else if !s.connected { out.append("CURSOR STALL ended after \(n) s: not connected") }
        else { out.append("CURSOR STALL ended after \(n) s: no pointer sent") }
      }
    }
    return out
  }

  // Nil when every case matches.
  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ got: [String], _ want: [String]) {
      let ok = got.count == want.count && zip(got, want).allSatisfy { $0.hasPrefix($1) }
      if !ok { bad.append("\(name): \(got)") }
    }
    var m = StallMachine()
    expect("idle", m.tick(Sample()), [])
    expect("sent", m.tick(Sample(keys: 2, pointer: 3)), ["input sent: keys 2 pointer 3 scroll 0 dropped 0"])
    expect("drop start", m.tick(Sample(pointer: 1, dropped: 4, guardState: "ready=false")),
           ["input sent: keys 0 pointer 1 scroll 0 dropped 4", "INPUT STALL (dropped) start: ready=false"])
    expect("drop continues", m.tick(Sample(dropped: 2)), ["input sent: keys 0 pointer 0 scroll 0 dropped 2"])
    expect("drop quiet second", m.tick(Sample()), [])
    expect("drop end", m.tick(Sample(pointer: 5)), ["input sent: keys 0 pointer 5 scroll 0 dropped 0", "INPUT STALL (dropped) recovered after 3 s"])
    m = StallMachine()
    expect("pointer queue", m.tick(Sample(pointer: 2, delayN: 2, delayAvgMs: 3, delayMaxMs: 4, queueN: 2, queueAvgMs: 1.5, queueMaxMs: 2.5)),
           ["input sent: keys 0 pointer 2 scroll 0 dropped 0 delay avg/max 3.0/4.0 ms pointer queue avg/max 1.5/2.5 ms"])
    var tally = ButtonTally()
    tally.note(PointerEventMessage(kind: PointerEventMessage.down, button: 0, clickCount: 1, x: 1, y: 1))
    tally.note(PointerEventMessage(kind: PointerEventMessage.up, button: 0, clickCount: 1, x: 1, y: 1))
    tally.note(PointerEventMessage(kind: PointerEventMessage.down, button: 1, clickCount: 1, x: 1, y: 1))
    m = StallMachine()
    expect("buttons", m.tick(Sample(pointer: 3, buttons: tally)), ["input sent: keys 0 pointer 3 scroll 0 dropped 0, buttons left 1/1 right 1/0"])
    let counters = InputCounters()
    counters.sent(.pointerEvent, PointerEventMessage(kind: PointerEventMessage.down, button: 1, clickCount: 1, x: 1, y: 1).payload())
    counters.sent(.pointerEvent, PointerEventMessage(kind: PointerEventMessage.drag, button: 1, clickCount: 1, x: 1, y: 1).payload())
    counters.sent(.keyEvent, Data())
    if counters.take().buttons.suffix != ", buttons right 1/0" || !counters.take().buttons.isEmpty { bad.append("counters buttons") }
    m = StallMachine()
    let watched = Sample(hidActive: true, viewWatched: true, details: "d")
    expect("no events 1 s", m.tick(watched), [])
    expect("no events start", m.tick(watched), ["INPUT STALL (no events) start"])
    expect("no events once", m.tick(watched), [])
    var got = watched; got.receivedEvents = 3
    expect("no events end", m.tick(got), ["INPUT STALL (no events) recovered after 3 s"])  // quiet seconds 1-3, events in 4
    expect("no events idle hid", m.tick(Sample(hidActive: false, viewWatched: true)), [])
    expect("no events one tick then events", { var x = StallMachine(); _ = x.tick(watched); return x.tick(got) }(), [])
    m = StallMachine()
    _ = m.tick(watched); _ = m.tick(watched)
    expect("no events conditions lost", m.tick(Sample(hidActive: true, viewWatched: false, details: "d")), ["INPUT STALL (no events) ended after 2 s"])
    m = StallMachine()
    let moving = Sample(pointer: 50, connected: true, cursorSeen: true, cursorAge: "2.0")
    expect("cursor 1 s", m.tick(moving), ["input sent"])
    expect("cursor start", m.tick(moving), ["input sent", "CURSOR STALL start: pointer sent 50/s, no cursor update from the server for 2 s (connected=true, last cursor msg age=2.0)"])
    expect("cursor once", m.tick(moving), ["input sent"])
    expect("cursor end", m.tick(Sample(pointer: 50, connected: true, cursorMsgs: 9, cursorSeen: true)), ["input sent", "CURSOR STALL recovered after 3 s"])
    m = StallMachine()
    _ = m.tick(moving); _ = m.tick(moving)
    expect("cursor no pointer", m.tick(Sample(connected: true, cursorSeen: true)), ["CURSOR STALL ended after 2 s: no pointer sent"])
    m = StallMachine()
    _ = m.tick(moving); _ = m.tick(moving)
    expect("cursor disconnected", m.tick(Sample(connected: false, cursorSeen: true)), ["CURSOR STALL ended after 2 s: not connected"])
    m = StallMachine()
    var video = moving; video.cursorSeen = false
    expect("cursor video mode 1", m.tick(video), ["input sent"])
    expect("cursor video mode 2", m.tick(video), ["input sent"])
    expect("cursor video mode 3", m.tick(video), ["input sent"])
    m = StallMachine()
    _ = m.tick(moving)
    expect("cursor one s then msg", m.tick(Sample(pointer: 5, connected: true, cursorMsgs: 1, cursorSeen: true)), ["input sent"])
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}

// One-second sampler. Reads the environment through `environment` so the machine stays pure. Main thread only.
final class InputStallWatch {
  struct Environment {
    var windowVisibleOnActiveSpace: Bool
    var windowKey: Bool
    var appActive: Bool
    var pointerOverPicture: Bool  // live pointer, not the tracking area's cached state
    var captureActive: Bool
    var ucOn: Bool
    var connected: Bool
    var held = ""  // `InputCapture.heldSummary`
  }

  private var machine = StallMachine()
  private let counters: () -> InputCounters?
  private let environment: () -> Environment
  private var received = 0
  private var cursorMsgs = 0
  private var cursorSeen = false
  private var lastCursorAt: Date?
  private var timer: Timer?

  init(counters: @escaping () -> InputCounters?, environment: @escaping () -> Environment) {
    self.counters = counters
    self.environment = environment
  }

  func start() {
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  // Any input event the stream view or capture received, active or not.
  func noteReceived() { received += 1 }

  // A `.cursor` message from the server (main thread).
  func noteCursor() { cursorMsgs += 1; cursorSeen = true; lastCursorAt = Date() }

  // A new connection went live: `cursorSeen` is per connection (a `--cursor video` server never sends one).
  // One line per reconnect with what the client will keep acting on: the new server has seen none of it.
  func connectionLive() {
    cursorSeen = false; lastCursorAt = nil
    acuLog("input: connection live, client believes down: \(environment().held)")
  }

  // CGEventSource reads the system-wide HID state; it does not depend on this process receiving the events.
  // `.hidSystemState` mouseMoved/keyDown answered in the same process that runs capture (no permission prompt; the server uses the same source).
  static let hidTypes: [CGEventType] = [.mouseMoved, .keyDown, .scrollWheel, .leftMouseDown]
  static func hidAge() -> TimeInterval {
    hidTypes.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
  }

  private func tick() {
    let c = counters()?.take() ?? InputCounters.Snapshot()
    let r = received; received = 0
    let cm = cursorMsgs; cursorMsgs = 0
    let e = environment()
    var s = StallMachine.Sample()
    s.keys = c.keys; s.pointer = c.pointer; s.scroll = c.scroll; s.dropped = c.dropped; s.guardState = c.guardState
    s.delayN = c.delayN; s.delayAvgMs = c.delayN > 0 ? c.delaySum / Double(c.delayN) * 1000 : 0; s.delayMaxMs = c.delayMax * 1000
    s.queueN = c.queueN; s.queueAvgMs = c.queueN > 0 ? c.queueSum / Double(c.queueN) * 1000 : 0; s.queueMaxMs = c.queueMax * 1000
    s.receivedEvents = r
    s.drops = c.drops
    s.buttons = c.buttons
    s.held = e.held
    s.hidActive = Self.hidAge() <= 1.0
    // Universal Control on: the pointer is parked and HID events go to the mini, so a quiet view is expected.
    s.viewWatched = e.windowVisibleOnActiveSpace && e.windowKey && e.appActive && e.pointerOverPicture && !e.ucOn
    s.details = "windowKey=\(e.windowKey) appActive=\(e.appActive) pointerOverPicture=\(e.pointerOverPicture) captureActive=\(e.captureActive) secureEventInput=\(IsSecureEventInputEnabled()) uc=\(e.ucOn ? "on" : "off")"
    s.connected = e.connected
    s.cursorMsgs = cm
    s.cursorSeen = cursorSeen
    s.cursorAge = lastCursorAt.map { String(format: "%.1f s", Date().timeIntervalSince($0)) } ?? "none"
    for line in machine.tick(s) { acuLog(line) }
  }
}
