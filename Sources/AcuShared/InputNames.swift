import Foundation

// Mouse button downs/ups per button for one second; `text` is empty when no button event happened.
public struct ButtonTally: Equatable {
  private var downs: [UInt8: Int] = [:]
  private var ups: [UInt8: Int] = [:]
  public init() {}
  public mutating func note(_ msg: PointerEventMessage) {
    if msg.kind == PointerEventMessage.down { downs[msg.button, default: 0] += 1; ups[msg.button, default: 0] += 0 }
    else if msg.kind == PointerEventMessage.up { ups[msg.button, default: 0] += 1; downs[msg.button, default: 0] += 0 }
  }
  public var isEmpty: Bool { downs.isEmpty }
  public var text: String {
    downs.keys.sorted().map { "\(InputNames.button($0)) \(downs[$0]!)/\(ups[$0]!)" }.joined(separator: " ")
  }
  public var suffix: String { isEmpty ? "" : ", buttons " + text }
}

// Names for the input-state log lines. Never key codes, never characters.
public enum InputNames {
  // 0 left, 1 right, anything else "other N" (the wire carries the number, not a name).
  public static func button(_ b: UInt8) -> String { b == 0 ? "left" : b == 1 ? "right" : "other \(b)" }

  public static func buttons<S: Sequence>(_ s: S) -> String where S.Element == UInt8 {
    let names = Set(s).sorted().map(button)
    return names.isEmpty ? "none" : names.joined(separator: "+")
  }

  // NSEvent.ModifierFlags and CGEventFlags share these bits (shift 0x20000, control 0x40000, option 0x80000, command 0x100000).
  public static func modifiers(_ flags: UInt64) -> String {
    var n: [String] = []
    if flags & 0x20000 != 0 { n.append("shift") }
    if flags & 0x40000 != 0 { n.append("control") }
    if flags & 0x80000 != 0 { n.append("option") }
    if flags & 0x100000 != 0 { n.append("command") }
    return n.isEmpty ? "none" : n.joined(separator: "+")
  }

  // One line per button down/up on client and server. Named modifiers only; hold only on up (`nil` → `hold ?`).
  public static func buttonEdge(up: Bool, button: UInt8, clicks: UInt8, modifiers flags: UInt64, hold: TimeInterval?) -> String {
    var s = "input: button \(up ? "up" : "down") \(Self.button(button)) clicks \(clicks) modifiers \(Self.modifiers(flags))"
    if up {
      if let hold, hold >= 0 { s += String(format: " hold %.2f s", hold) }
      else { s += " hold ?" }
    }
    return s
  }
}
