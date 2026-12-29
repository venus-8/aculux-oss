import AcuShared
import AppKit
import ApplicationServices
import Foundation

// The trackpad's system pinch (thumb + three fingers, the former Launchpad gesture) is acted on by the MacBook's Dock before any window
// sees it, so with Universal Control off it opened Spotlight/Apps over the client window on the MacBook. While capture is active a session
// event tap takes that gesture, swallows it, and sends ONE `systemAction` (Spotlight) per gesture to the mini.
//
// What the code stands on (public sources, none proven on this hardware; a live run is the proof and these lines log it):
//   - CGEventTypes.h has no gesture constants: the tap mask uses the raw NSEvent numbers, 29 (NSEventTypeGesture, the companion) and 30
//     (the Dock-control event, NSEventTypeMagnify's slot). A default tap that sees both and returns nil for a real trackpad dock swipe stops
//     the Dock from acting on it: jurplel/InstantSpaceSwitcher does this for horizontal swipes (mask 1<<29 | 1<<30, drops 30 and 29 during tracking).
//   - A Dock-control event carries CGEvent field 110 = IOHID event type (23 = DockSwipe), 123 = swipe motion (1 horizontal, 2 vertical,
//     3 pinch: Mac Mouse Fix `kMFDockSwipeTypePinch`, "Show Desktop & Launchpad") and 132 = phase (1 began, 2 changed, 4 ended, 8 cancelled; the
//     `CGGesturePhase` values). A plain pinch-to-zoom is also type 30 but not DockSwipe, so it passes.
// The direction of the pinch (in = Launchpad, out = Show Desktop) is not decided here: the sign of field 124 is not documented, so both
// directions are taken and the signed progress is logged to decide it from a run.
enum PinchGesture {
  static let gestureType: UInt32 = 29
  static let dockControlType: UInt32 = 30
  static let hidTypeField: UInt32 = 110
  static let motionField: UInt32 = 123
  static let progressField: UInt32 = 124
  static let phaseField: UInt32 = 132
  static let dockSwipeHIDType: Int64 = 23
  static let pinchMotion: Int64 = 3

  enum Phase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }

  struct Sample: Equatable {
    var type: UInt32
    var hidType: Int64
    var motion: Int64
    var phase: Int64
    var isPinch: Bool { type == PinchGesture.dockControlType && hidType == PinchGesture.dockSwipeHIDType && motion == PinchGesture.pinchMotion }
  }

  enum Verdict: Equatable {
    case pass
    case swallow
    case swallowEnd       // the last event of a taken gesture that did not complete: nothing to open
    case swallowAndOpen   // the last event of a taken gesture that completed
  }

  // Pure. One recogniser per tap. A gesture is taken only when its `began` arrives with capture on; every later event of that gesture is
  // swallowed even if capture ends meanwhile (the Dock must never see half a gesture). A gesture whose `began` passed is passed to its end,
  // even if capture turns on meanwhile.
  struct Recognizer {
    private(set) var inFlight = false

    // The tap was disabled (timeout or user input) and re-enabled: events of a taken gesture went past it, so its end may never come.
    // True when a taken gesture was dropped. Without this `inFlight` stays set and every type 29 event is swallowed with capture off.
    mutating func reset() -> Bool {
      defer { inFlight = false }
      return inFlight
    }

    mutating func consume(_ s: Sample, captureActive: Bool) -> Verdict {
      if s.type == PinchGesture.gestureType { return inFlight ? .swallow : .pass }
      guard s.isPinch else { return .pass }
      switch Phase(rawValue: s.phase) {
      case .began:
        inFlight = captureActive
        return inFlight ? .swallow : .pass
      case .changed:
        return inFlight ? .swallow : .pass
      case .ended:
        guard inFlight else { return .pass }
        inFlight = false
        return .swallowAndOpen
      case .cancelled:
        guard inFlight else { return .pass }
        inFlight = false
        return .swallowEnd
      case nil:
        return inFlight ? .swallow : .pass  // mayBegin, none, anything new
      }
    }
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func pinch(_ phase: Phase) -> Sample { Sample(type: 30, hidType: 23, motion: 3, phase: phase.rawValue) }
    let companion = Sample(type: 29, hidType: 0, motion: 0, phase: 0)
    func expect(_ name: String, _ got: Verdict, _ want: Verdict) { if got != want { bad.append("PinchGesture \(name): \(got), want \(want)") } }
    var r = Recognizer()
    // A whole gesture with capture on: one open, at the end.
    expect("began", r.consume(pinch(.began), captureActive: true), .swallow)
    expect("companion in flight", r.consume(companion, captureActive: true), .swallow)
    expect("changed", r.consume(pinch(.changed), captureActive: true), .swallow)
    expect("ended opens", r.consume(pinch(.ended), captureActive: true), .swallowAndOpen)
    expect("companion after the gesture passes", r.consume(companion, captureActive: true), .pass)
    expect("second ended passes", r.consume(pinch(.ended), captureActive: true), .pass)
    // Cancelled: swallowed, nothing to open.
    expect("began 2", r.consume(pinch(.began), captureActive: true), .swallow)
    expect("cancelled", r.consume(pinch(.cancelled), captureActive: true), .swallowEnd)
    expect("changed after cancel passes", r.consume(pinch(.changed), captureActive: true), .pass)
    // Capture off: everything passes, including a gesture whose capture turns on in the middle.
    expect("began capture off", r.consume(pinch(.began), captureActive: false), .pass)
    expect("changed capture on, began passed", r.consume(pinch(.changed), captureActive: true), .pass)
    expect("ended capture on, began passed", r.consume(pinch(.ended), captureActive: true), .pass)
    // Capture turns off in the middle of a taken gesture: the rest is still swallowed (the controller decides whether to send).
    expect("began 3", r.consume(pinch(.began), captureActive: true), .swallow)
    expect("changed capture off", r.consume(pinch(.changed), captureActive: false), .swallow)
    expect("ended capture off", r.consume(pinch(.ended), captureActive: false), .swallowAndOpen)
    // Other gestures are never touched.
    var other = Recognizer()
    expect("other began", other.consume(pinch(.began), captureActive: true), .swallow)
    expect("zoom in flight passes", other.consume(Sample(type: 30, hidType: 8, motion: 0, phase: 2), captureActive: true), .pass)
    expect("horizontal swipe passes", other.consume(Sample(type: 30, hidType: 23, motion: 1, phase: 2), captureActive: true), .pass)
    expect("vertical swipe passes", other.consume(Sample(type: 30, hidType: 23, motion: 2, phase: 2), captureActive: true), .pass)
    expect("swipe type 31 passes", other.consume(Sample(type: 31, hidType: 23, motion: 3, phase: 1), captureActive: true), .pass)
    expect("changed after the others still in flight", other.consume(pinch(.changed), captureActive: true), .swallow)
    var idle = Recognizer()
    expect("mayBegin passes when idle", idle.consume(Sample(type: 30, hidType: 23, motion: 3, phase: 128), captureActive: true), .pass)
    // A began that follows a lost end restarts the gesture.
    expect("began again", other.consume(pinch(.began), captureActive: true), .swallow)
    expect("ended after restart", other.consume(pinch(.ended), captureActive: true), .swallowAndOpen)
    // Tap disabled mid-gesture: the reset drops the taken gesture once and everything passes again, even with capture off.
    var lost = Recognizer()
    expect("lost began", lost.consume(pinch(.began), captureActive: true), .swallow)
    if !lost.reset() { bad.append("PinchGesture reset of a taken gesture reported nothing dropped") }
    if lost.inFlight { bad.append("PinchGesture reset left inFlight set") }
    expect("companion after reset, capture off", lost.consume(companion, captureActive: false), .pass)
    expect("ended after reset passes", lost.consume(pinch(.ended), captureActive: false), .pass)
    if lost.reset() { bad.append("PinchGesture reset of an idle recogniser reported a drop") }
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}

// Owns the tap. Created lazily on the first capture activation where Accessibility is granted (`SystemKeyTapController` asks for the grant;
// this one never prompts); main run loop only. Same disable handling as that controller: without Accessibility a re-enabled
// `.defaultTap` is removed, not re-enabled.
final class PinchGestureTapController {
  private weak var capture: InputCapture?
  private var tap: CFMachPort?
  private var source: CFRunLoopSource?
  private var removing = false
  private var recognizer = PinchGesture.Recognizer()
  private var loggedNoAccess = false

  // The gesture being taken, for the one line at its end.
  private var taken: (events: [UInt32: Int], phases: [Int64], firstProgress: Double, lastProgress: Double, srcPid: Int64)?

  // Passed events while capture is active: the first of each kind is logged at once, the counts once per 10 s while they change.
  private var passedKinds = Set<String>()
  private var passedCounts: [String: Int] = [:]
  private var passedFlushScheduled = false
  private let maxPassedKinds = 16

  init(capture: InputCapture) { self.capture = capture }

  func captureActivated() {
    guard tap == nil else { return }
    guard AXIsProcessTrusted() else {
      guard !loggedNoAccess else { return }
      loggedNoAccess = true
      acuLog("gesture: pinch not taken, Accessibility not granted for AcuLux Client")
      return
    }
    let mask: CGEventMask = (1 << UInt64(PinchGesture.gestureType)) | (1 << UInt64(PinchGesture.dockControlType))
    let callback: CGEventTapCallBack = { _, type, event, refcon in
      guard let refcon else { return Unmanaged.passUnretained(event) }
      return Unmanaged<PinchGestureTapController>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
    }
    guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                       eventsOfInterest: mask, callback: callback,
                                       userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
      acuLog("gesture: pinch tap could not be created")
      return
    }
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    tap = port
    source = src
    acuLog("gesture: pinch tap created (types 29 and 30)")
  }

  private func removeTap() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let tap { CFMachPortInvalidate(tap) }
    tap = nil
    source = nil
    removing = false
    recognizer = PinchGesture.Recognizer()
    taken = nil
    acuLog("gesture: pinch tap removed, Accessibility not granted for AcuLux Client")
  }

  private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    if let action = SystemKeyTap.disableAction(for: type, trusted: AXIsProcessTrusted()) {
      switch action {
      case .reenable:
        if let tap, !removing { CGEvent.tapEnable(tap: tap, enable: true) }
        acuLog("gesture: pinch tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
        if recognizer.reset() {
          taken = nil
          acuLog("gesture: pinch in flight dropped, tap was disabled")
        }
      case .remove:
        guard !removing, let tap else { break }
        removing = true
        CGEvent.tapEnable(tap: tap, enable: false)
        DispatchQueue.main.async { [weak self] in self?.removeTap() }
      }
      return Unmanaged.passUnretained(event)
    }
    guard let capture else { return Unmanaged.passUnretained(event) }
    let active = capture.isActive
    // Nothing to do, and nothing to read, while capture is off and no taken gesture is waiting for its end.
    if !active && !recognizer.inFlight { return Unmanaged.passUnretained(event) }
    let rawType = type.rawValue
    let hid = event.getIntegerValueField(CGEventField(rawValue: PinchGesture.hidTypeField)!)
    let motion = event.getIntegerValueField(CGEventField(rawValue: PinchGesture.motionField)!)
    let phase = event.getIntegerValueField(CGEventField(rawValue: PinchGesture.phaseField)!)
    let progress = event.getDoubleValueField(CGEventField(rawValue: PinchGesture.progressField)!)
    let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
    let sample = PinchGesture.Sample(type: rawType, hidType: hid, motion: motion, phase: phase)
    switch recognizer.consume(sample, captureActive: active) {
    case .pass:
      if active { notePassed(sample, pid: pid) }
      return Unmanaged.passUnretained(event)
    case .swallow:
      noteTaken(sample, progress: progress, pid: pid)
      return nil
    case .swallowEnd:
      noteTaken(sample, progress: progress, pid: pid)
      logTaken(result: "cancelled, nothing opened")
      return nil
    case .swallowAndOpen:
      noteTaken(sample, progress: progress, pid: pid)
      let sent = capture.forwardSystemAction(SystemActionMessage.spotlight)
      logTaken(result: sent ? "Spotlight requested on the mini" : "not sent, capture ended before the gesture did")
      return nil
    }
  }

  private func noteTaken(_ s: PinchGesture.Sample, progress: Double, pid: Int64) {
    var t = taken ?? (events: [:], phases: [], firstProgress: progress, lastProgress: progress, srcPid: pid)
    t.events[s.type, default: 0] += 1
    if s.type == PinchGesture.dockControlType {
      if t.phases.last != s.phase { t.phases.append(s.phase) }
      if t.phases.count == 1 { t.firstProgress = progress }
      t.lastProgress = progress
    }
    taken = t
  }

  // One line per gesture taken: the event types seen and the signed progress, so a run shows what the tap saw and which sign is which direction.
  private func logTaken(result: String) {
    guard let t = taken else { return }
    taken = nil
    let types = t.events.sorted { $0.key < $1.key }.map { "type \($0.key) x\($0.value)" }.joined(separator: ", ")
    let phases = t.phases.map(String.init).joined(separator: ">")
    acuLog(String(format: "gesture: pinch taken (%@; phases %@; progress first %.4f last %.4f; source pid %lld): %@",
                  types, phases, t.firstProgress, t.lastProgress, t.srcPid, result))
  }

  private func notePassed(_ s: PinchGesture.Sample, pid: Int64) {
    let kind = s.type == PinchGesture.gestureType ? "type 29" : "type \(s.type) hidType \(s.hidType) motion \(s.motion)"
    passedCounts[kind, default: 0] += 1
    if passedKinds.count < maxPassedKinds, passedKinds.insert(kind).inserted {
      acuLog("gesture: passed \(kind) phase \(s.phase) source pid \(pid) (first of its kind while capture is on)")
    }
    guard !passedFlushScheduled else { return }
    passedFlushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
      guard let self else { return }
      self.passedFlushScheduled = false
      let counts = self.passedCounts.sorted { $0.key < $1.key }.map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
      self.passedCounts.removeAll()
      acuLog("gesture: passed in 10 s: \(counts)")
    }
  }
}
