// Server-side delivery for transient dictated text. Direct routes never read the pasteboard.
import AppKit
import CoreGraphics
import AcuShared

struct TextPasteFocus: Equatable {
  let pid: pid_t
  let element: AXUIElement?
  let bundleIdentifier: String?

  static func current() -> Self? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    let pid = app.processIdentifier
    let application = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(application, 0.1)
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value)
    switch status {
    case .noValue, .attributeUnsupported:
      return Self(pid: pid, element: nil, bundleIdentifier: app.bundleIdentifier)
    case .success:
      guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
      return Self(pid: pid, element: (value as! AXUIElement), bundleIdentifier: app.bundleIdentifier)
    default:
      return nil
    }
  }
}

struct DictationDelivery {
  enum AXRoute { case writable, unavailable }
  enum Result { case inserted(route: String), rejected(String), partial }
  static let maxUnicodeUnits = 16_384
  static let eventUnicodeUnits = 20
  static let unicodeKeyCode: CGKeyCode = 0
  static let terminalBundleID = "com.googlecode.iterm2"

  static func deliver(
    _ text: String,
    focus: Int,
    isTerminal: Bool = false,
    currentFocus: () -> Int?,
    axRoute: (Int) -> AXRoute,
    replaceAX: (Int, String) -> Bool,
    allowsDelivery: () -> Bool,
    postChunk: (Int, [UInt16]) -> Bool
  ) -> Result {
    guard !text.isEmpty, text.utf8.count <= TextPasteMessage.maxBytes else { return .rejected("wire size limit") }
    guard !text.unicodeScalars.contains(where: { scalar in
      scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t" || scalar.value == 0x7f || (0x80...0x9f).contains(scalar.value)
    }) else { return .rejected("unsafe control") }
    guard allowsDelivery(), currentFocus() == focus else { return .rejected("focus or session changed") }

    if !isTerminal && axRoute(focus) == .writable {
      guard allowsDelivery(), currentFocus() == focus else { return .rejected("focus or session changed before accessibility replacement") }
      guard replaceAX(focus, text) else { return .rejected("accessibility replacement failed; not retried") }
      return .inserted(route: "accessibility")
    }

    let flattened = flattenLineBreaks(text)
    let units = Array(flattened.utf16)
    guard units.count <= maxUnicodeUnits else { return .rejected("Unicode event size limit") }
    let chunks = unicodeChunks(units)
    var postedChunks = 0
    for chunk in chunks {
      guard allowsDelivery(), currentFocus() == focus else {
        return postedChunks == 0 ? .rejected("focus or session changed before typing") : .partial
      }
      guard postChunk(focus, chunk) else {
        return postedChunks == 0 ? .rejected("Unicode event creation failed; not retried") : .partial
      }
      postedChunks += 1
    }
    return .inserted(route: "pid Unicode events")
  }

  static func flattenLineBreaks(_ text: String) -> String {
    var result = ""
    var previousWasCR = false
    for scalar in text.unicodeScalars {
      if scalar == "\r" {
        result.append(" ")
        previousWasCR = true
      } else if scalar == "\n" {
        if !previousWasCR { result.append(" ") }
        previousWasCR = false
      } else {
        previousWasCR = false
        if scalar == "\t" || scalar == "\u{2028}" || scalar == "\u{2029}" { result.append(" ") }
        else { result.unicodeScalars.append(scalar) }
      }
    }
    return result
  }

  static func unicodeChunks(_ units: [UInt16]) -> [[UInt16]] {
    var result: [[UInt16]] = []
    var chunk: [UInt16] = []
    var index = 0
    while index < units.count {
      let first = units[index]
      let pair = (0xD800...0xDBFF).contains(first) && index + 1 < units.count && (0xDC00...0xDFFF).contains(units[index + 1])
      let count = pair ? 2 : 1
      if chunk.count + count > eventUnicodeUnits {
        result.append(chunk)
        chunk = []
      }
      chunk.append(first)
      if pair { chunk.append(units[index + 1]) }
      index += count
    }
    if !chunk.isEmpty { result.append(chunk) }
    return result
  }

  static func makeUnicodeEvents(_ units: [UInt16]) -> (CGEvent, CGEvent)? {
    guard !units.isEmpty, units.count <= eventUnicodeUnits,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: unicodeKeyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: unicodeKeyCode, keyDown: false) else { return nil }
    InputInject.attachUnicode(down, String(decoding: units, as: UTF16.self))
    down.flags = []
    up.flags = []
    return (down, up)
  }

  static func production(_ text: String, to focus: TextPasteFocus, allowsDelivery: () -> Bool) -> Result {
    let id = focus.pid
    let terminal = focus.bundleIdentifier == terminalBundleID
    return deliver(text, focus: Int(id), isTerminal: terminal, currentFocus: {
      guard let now = TextPasteFocus.current(), now.pid == id, now.element == focus.element,
            now.bundleIdentifier == focus.bundleIdentifier else { return nil }
      return Int(now.pid)
    }, axRoute: { _ in
      guard let element = focus.element else { return .unavailable }
      var settable = DarwinBoolean(false)
      guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
            settable.boolValue else { return .unavailable }
      return .writable
    }, replaceAX: { _, text in
      guard let element = focus.element else { return false }
      return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }, allowsDelivery: allowsDelivery, postChunk: { pid, units in
      guard let (down, up) = makeUnicodeEvents(units) else { return false }
      down.postToPid(pid_t(pid))
      up.postToPid(pid_t(pid))
      return true
    })
  }

  static func selfCheck() -> String? {
    var axWrites = 0
    var posted: [[UInt16]] = []
    var focused: Int? = 7
    var allows = true
    func run(_ text: String, _ ax: AXRoute, terminal: Bool = false) -> Result {
      deliver(text, focus: 7, isTerminal: terminal, currentFocus: { focused }, axRoute: { _ in ax }, replaceAX: { _, value in
        axWrites += 1
        return value == text
      }, allowsDelivery: { allows }, postChunk: { _, units in posted.append(units); return true })
    }

    let phrase = "Русский 🙂\nsecond\tcolumn é"
    guard case .inserted(route: "accessibility") = run(phrase, .writable), axWrites == 1, posted.isEmpty else { return "AX multiline-preserving route failed" }
    let long = String(repeating: "Ж🙂", count: 250)
    guard case .inserted(route: "pid Unicode events") = run(long, .unavailable), posted.count > 1 else { return "Unicode route failed" }
    let chunksAreValid = posted.allSatisfy { chunk in
      chunk.count <= eventUnicodeUnits && !(0xDC00...0xDFFF).contains(chunk.first ?? 0) &&
        !(0xD800...0xDBFF).contains(chunk.last ?? 0)
    }
    guard posted.flatMap({ $0 }) == Array(long.utf16), chunksAreValid else { return "Unicode chunk fidelity or surrogate boundary" }
    for chunk in posted {
      guard let (down, up) = makeUnicodeEvents(chunk) else { return "Unicode event creation" }
      guard down.type == .keyDown, up.type == .keyUp else { return "Unicode event phase" }
      guard down.getIntegerValueField(.keyboardEventKeycode) == 0,
            up.getIntegerValueField(.keyboardEventKeycode) == 0 else { return "Unicode event keycode" }
      guard down.flags.isEmpty, up.flags.isEmpty else { return "Unicode event modifiers" }
      guard InputInject.eventText(down) == String(decoding: chunk, as: UTF16.self) else { return "Unicode key-down read-back" }
      guard let bareUp = CGEvent(keyboardEventSource: nil, virtualKey: unicodeKeyCode, keyDown: false),
            InputInject.eventText(up) == InputInject.eventText(bareUp) else { return "Unicode key-up payload" }
    }
    posted.removeAll()
    let multiline = "a\r\nb\n\n\tc\u{2028}d\u{2029}🙂"
    let flattened = "a b   c d 🙂"
    let axWritesBeforeTerminal = axWrites
    guard flattenLineBreaks(multiline) == flattened,
          case .inserted(route: "pid Unicode events") = run(multiline, .writable, terminal: true),
          posted.flatMap({ $0 }) == Array(flattened.utf16), axWrites == axWritesBeforeTerminal else { return "terminal line-break flattening or AX bypass" }
    let before = posted.count
    guard case .rejected = run("bad\u{001b}", .unavailable), posted.count == before else { return "unsafe control was delivered" }
    let oversized = String(repeating: "a", count: maxUnicodeUnits + 1)
    guard case .rejected = run(oversized, .unavailable), posted.count == before else { return "oversized Unicode draft was not rejected" }
    let axFailure = deliver("not inserted", focus: 7, currentFocus: { focused }, axRoute: { _ in .writable },
                            replaceAX: { _, _ in axWrites += 1; return false }, allowsDelivery: { allows },
                            postChunk: { _, _ in posted.append([]); return true })
    guard case .rejected = axFailure, posted.count == before else { return "AX failure replayed" }

    posted.removeAll()
    let focusLoss = deliver(String(repeating: "many chunks ", count: 10), focus: 7,
                            currentFocus: { focused }, axRoute: { _ in .unavailable }, replaceAX: { _, _ in false },
                            allowsDelivery: { allows }, postChunk: { _, units in
      posted.append(units)
      focused = nil
      return true
    })
    guard case .partial = focusLoss, posted.count == 1 else { return "focus loss replayed or completed delivery" }
    focused = 7; allows = false
    guard case .rejected = run("blocked", .unavailable), posted.count == 1 else { return "session gate bypass" }
    return nil
  }
}
