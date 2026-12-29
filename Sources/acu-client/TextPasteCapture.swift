// InputCapture claims an explicit paste, then Link reads the pasteboard off the event tap.
import AcuShared
import AppKit
import Carbon

struct TextPasteKey {
  static let hexVoiceMarker: Int64 = 0x0056_4f49_4345
  static let v = UInt16(kVK_ANSI_V)
  private static let modifiers: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function]
  private var taken: UInt16?

  enum Decision { case pass, swallow, paste }

  private static func matches(code: UInt16, characters: String?, physicalKey: UInt16, letter: String) -> Bool {
    let text = characters ?? ""
    // Non-Latin layouts retain the standard positional shortcut. On Latin layouts use the event's Command-layer character.
    let positional = text.isEmpty || text.unicodeScalars.contains { !$0.isASCII && $0.properties.isAlphabetic }
    return positional ? code == physicalKey : text.lowercased() == letter
  }

  mutating func down(code: UInt16, flags: NSEvent.ModifierFlags, repeat isRepeat: Bool, eligible: Bool, available: Bool, marked: Bool, characters: () -> String?) -> Decision {
    if isRepeat { return taken == code ? .swallow : .pass }
    if taken == code { taken = nil }
    guard flags.intersection(Self.modifiers) == .command else { return .pass }
    guard Self.matches(code: code, characters: characters(), physicalKey: Self.v, letter: "v") else { return .pass }
    guard eligible, marked else { return .pass }
    taken = code
    return available ? .paste : .swallow
  }

  mutating func up(code: UInt16) -> Bool {
    guard taken == code else { return false }
    taken = nil
    return true
  }

  static func selfCheck() -> String? {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: v, keyDown: true) else { return "make synthetic Hex VOICE event" }
    event.setIntegerValueField(.eventSourceUserData, value: hexVoiceMarker)
    guard let markedEvent = NSEvent(cgEvent: event), InputCapture.isHexVoice(markedEvent) else { return "read synthetic Hex VOICE marker through AppKit" }
    guard let plain = CGEvent(keyboardEventSource: nil, virtualKey: v, keyDown: true),
          let plainEvent = NSEvent(cgEvent: plain), !InputCapture.isHexVoice(plainEvent) else { return "recognize unmarked synthetic key" }
    var key = Self()
    guard key.down(code: v, flags: .command, repeat: false, eligible: true, available: true, marked: false, characters: { "v" }) == .pass,
          key.down(code: v, flags: .command, repeat: false, eligible: true, available: false, marked: true, characters: { "v" }) == .swallow,
          // `eligible` is capture on. Capture on with the option off is `available: false` above.
          key.down(code: v, flags: .command, repeat: false, eligible: false, available: false, marked: true, characters: { "v" }) == .pass else { return "manual and unavailable Hex VOICE routing" }
    _ = key.up(code: v)
    guard key.down(code: v, flags: .command, repeat: false, eligible: true, available: false, marked: false, characters: { "v" }) == .pass,
          key.down(code: v, flags: [.command, .shift], repeat: false, eligible: true, available: true, marked: true, characters: { "V" }) == .pass,
          key.down(code: v, flags: [.command, .option], repeat: false, eligible: true, available: true, marked: true, characters: { "√" }) == .pass,
          key.down(code: v, flags: .command, repeat: true, eligible: true, available: true, marked: true, characters: { "v" }) == .pass,
          key.down(code: v, flags: [.command, .capsLock], repeat: false, eligible: true, available: true, marked: true, characters: { "V" }) == .paste,
          key.down(code: v, flags: [], repeat: true, eligible: true, available: false, marked: true, characters: { nil }) == .swallow,
          key.up(code: v), !key.up(code: v),
          key.down(code: v, flags: .command, repeat: false, eligible: true, available: true, marked: true, characters: { "м" }) == .paste,
          key.down(code: v, flags: [], repeat: false, eligible: true, available: true, marked: true, characters: { "v" }) == .pass,
          !key.up(code: v),
          key.down(code: v, flags: .command, repeat: false, eligible: true, available: true, marked: true, characters: { "k" }) == .pass,
          key.down(code: 47, flags: .command, repeat: false, eligible: true, available: true, marked: true, characters: { "v" }) == .paste,
          key.up(code: 47) else { return "paste key routing" }
    return nil
  }
}

enum TextPasteCapture {
  private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
  private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
  enum Result { case text(TextPasteMessage, transient: Bool), drop(String) }

  static func read(from pasteboard: NSPasteboard = .general) -> Result {
    let change = pasteboard.changeCount
    let types = pasteboard.types ?? []
    guard pasteboard.changeCount == change else { return .drop("clipboard changed before read") }
    guard !types.contains(concealed) else { return .drop("concealed clipboard") }
    guard !types.contains(.fileURL) else { return .drop("file URL clipboard") }
    guard types.contains(.string) else { return .drop("no plain text") }
    let text = pasteboard.string(forType: .string)
    guard pasteboard.changeCount == change, let text else { return .drop("clipboard changed or text unavailable") }
    guard let message = TextPasteMessage(text: text) else { return .drop("empty or oversized text") }
    return .text(message, transient: types.contains(transient))
  }

  static func selfCheck() -> String? {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    let dictation = NSPasteboardItem()
    guard dictation.setString("first line\nsecond line", forType: .string),
          dictation.setData(Data(), forType: transient) else { return "make transient pasteboard item" }
    board.clearContents()
    guard board.writeObjects([dictation]),
          case .text(let paste, transient: true) = read(from: board),
          paste.text == "first line\nsecond line" else { return "new transient clipboard after mini copy" }
    board.clearContents()
    guard board.setString("new MacBook copy", forType: .string),
          case .text(let copy, transient: false) = read(from: board),
          copy.text == "new MacBook copy" else { return "new ordinary clipboard" }
    let fileAndText = NSPasteboardItem()
    guard fileAndText.setString("not a file path", forType: .string), fileAndText.setString("file:///tmp/item", forType: .fileURL) else { return "make mixed file pasteboard item" }
    board.clearContents()
    guard board.writeObjects([fileAndText]), case .drop("file URL clipboard") = read(from: board) else { return "mixed file and text clipboard was accepted" }
    return nil
  }
}
