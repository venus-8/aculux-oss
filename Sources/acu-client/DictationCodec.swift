// Dictation socket v1: request and reply bytes, the guard decision, and the once-only choice between sending and refusing.
import AcuShared
import Foundation
import os

// Every reply the client can give. `status` and `reason` are the wire bytes.
enum DictationOutcome: Equatable, CaseIterable {
  case accepted, local, disabled, noRoute, locked, busy, invalid, version, peer

  var status: UInt8 {
    switch self {
    case .accepted: 0
    case .local: 1
    case .disabled, .noRoute, .locked, .busy, .invalid, .version, .peer: 2
    }
  }

  var reason: UInt8 {
    switch self {
    case .accepted, .local: 0
    case .disabled: 1
    case .noRoute: 2
    case .locked: 3
    case .busy: 4
    case .invalid: 5
    case .version: 6
    case .peer: 7
    }
  }

  // Guards of `takePasteKey`, in its order. nil = send. `locked` is the mini's lock or sleep state.
  // `local` makes Hen press Command-V here, so it needs a field that takes it; without one the phrase would be lost.
  static func refusal(captureActive: Bool, localField: Bool, optionOn: Bool, locked: Bool, routeAvailable: Bool) -> DictationOutcome? {
    if !captureActive { return localField ? .local : .noRoute }
    if !optionOn { return .disabled }
    if locked { return .locked }
    if !routeAvailable { return .noRoute }
    return nil
  }

  // The recheck right before the send, after the text waited its turn. nil = send. A changed capture means the text
  // can no longer go in the input order it was accepted for.
  static func recheckRefusal(captureCurrent: Bool, locked: Bool, routeAvailable: Bool) -> DictationOutcome? {
    if !captureCurrent { return .busy }
    if locked { return .locked }
    if !routeAvailable { return .noRoute }
    return nil
  }
}

// Request: u32 BE N, then version u8, id 16, UTF-8 text (N - 17 bytes). Reply: u32 BE 19, version u8, id 16, status u8, reason u8.
enum DictationCodec {
  static let version: UInt8 = 1
  static let idBytes = 16
  static let headerBytes = 1 + idBytes
  static let lengths = (headerBytes + 1)...(headerBytes + TextPasteMessage.maxBytes)
  // The id of a reply to a request that was not read (peer check).
  static let unreadID = Data(count: idBytes)

  static func length(_ prefix: Data) -> Int? {
    guard prefix.count == 4 else { return nil }
    return prefix.reduce(0) { $0 << 8 | Int($1) }
  }

  // `header` is the first `headerBytes` of the body. nil = read the text. The version is checked before the length:
  // another version may lay the body out differently.
  static func refusal(length: Int, header: Data) -> (id: Data, outcome: DictationOutcome?) {
    let id = Data(header.dropFirst().prefix(idBytes))
    if header.first != version { return (id, .version) }
    return (id, lengths.contains(length) ? nil : .invalid)
  }

  // nil for empty, oversized or malformed UTF-8. The bytes are kept as they are, a leading BOM included.
  static func message(_ bytes: Data) -> TextPasteMessage? {
    String(validating: bytes, as: UTF8.self).flatMap { TextPasteMessage(text: $0) }
  }

  static func reply(id: Data, _ outcome: DictationOutcome) -> Data {
    var d = Data()
    d.appendReplyLength(UInt32(1 + idBytes + 2))
    d.append(version)
    d.append(id)
    d.append(outcome.status)
    d.append(outcome.reason)
    return d
  }

  static func selfCheck() -> String? {
    // Every row of the contract's two tables.
    let table: [(DictationOutcome, UInt8, UInt8)] = [(.accepted, 0, 0), (.local, 1, 0), (.disabled, 2, 1), (.noRoute, 2, 2), (.locked, 2, 3),
                                                     (.busy, 2, 4), (.invalid, 2, 5), (.version, 2, 6), (.peer, 2, 7)]
    guard table.count == DictationOutcome.allCases.count, table.allSatisfy({ $0.0.status == $0.1 && $0.0.reason == $0.2 }) else { return "dictation status and reason bytes" }
    // Guard -> outcome: (capture, local field, option, locked, route).
    let guards: [(Bool, Bool, Bool, Bool, Bool, DictationOutcome?)] = [
      (true, false, true, false, true, nil), (true, true, true, false, true, nil),
      (false, true, true, false, true, .local), (false, true, false, true, false, .local),
      (false, false, true, false, true, .noRoute), (false, false, false, true, false, .noRoute),
      (true, false, false, false, true, .disabled), (true, false, false, true, false, .disabled),
      (true, false, true, true, false, .locked), (true, false, true, false, false, .noRoute),
    ]
    for g in guards where DictationOutcome.refusal(captureActive: g.0, localField: g.1, optionOn: g.2, locked: g.3, routeAvailable: g.4) != g.5 {
      return "dictation guard \(g)"
    }
    let rechecks: [(Bool, Bool, Bool, DictationOutcome?)] = [(true, false, true, nil), (false, false, true, .busy), (true, true, false, .locked), (true, false, false, .noRoute)]
    for r in rechecks where DictationOutcome.recheckRefusal(captureCurrent: r.0, locked: r.1, routeAvailable: r.2) != r.3 {
      return "dictation recheck \(r)"
    }
    let id = Data((1...16).map { UInt8($0) })
    guard reply(id: id, .locked) == Data([0, 0, 0, 19, 1]) + id + Data([2, 3]) else { return "dictation reply bytes" }
    guard length(Data([0, 0x10, 0, 0x10])) == 1_048_592, length(Data([0, 0, 1])) == nil else { return "dictation length prefix" }
    guard lengths == 18...1_048_592 else { return "dictation request length range" }
    let header = Data([1]) + id
    guard refusal(length: 18, header: header) == (id, nil), refusal(length: 1_048_592, header: header) == (id, nil),
          refusal(length: 17, header: header) == (id, .invalid), refusal(length: 1_048_593, header: header) == (id, .invalid),
          refusal(length: 18, header: Data([2]) + id) == (id, .version), refusal(length: 1_048_593, header: Data([2]) + id) == (id, .version) else { return "dictation request header" }
    let text = "\u{FEFF}first line\nвторая 🎙 \u{0}"
    guard message(Data(text.utf8))?.payload() == Data(text.utf8) else { return "dictation text is modified" }
    guard message(Data()) == nil, message(Data([0x61, 0xFF])) == nil else { return "dictation empty or malformed text accepted" }
    return DictationGate.selfCheck()
  }
}

private extension Data {
  mutating func appendReplyLength(_ v: UInt32) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}

// The no-duplicate rule: one request is either sent or answered with something else, whichever is decided first.
// The sender calls `claimSend` immediately before the hand-off and `sent` right after it.
final class DictationGate: @unchecked Sendable {
  static let budget = DispatchTimeInterval.milliseconds(200)
  private enum State { case open, sending, done(DictationOutcome) }
  private let state = OSAllocatedUnfairLock(initialState: State.open)
  private let decided = DispatchSemaphore(value: 0)
  private let deadline: DispatchTime

  init(budget: DispatchTimeInterval = DictationGate.budget) { deadline = .now() + budget }

  // True at most once, and never after a refusal or the deadline.
  func claimSend() -> Bool {
    let claimed = state.withLock { s -> Bool in
      guard case .open = s else { return false }
      if DispatchTime.now() < deadline { s = .sending; return true }
      s = .done(.busy)
      return false
    }
    if !claimed { decided.signal() }
    return claimed
  }

  func sent() {
    state.withLock { s in if case .sending = s { s = .done(.accepted) } }
    decided.signal()
  }

  func refuse(_ outcome: DictationOutcome) {
    state.withLock { s in if case .open = s { s = .done(outcome) } }
    decided.signal()
  }

  // Blocks the caller until the reply is known: at the deadline an open request becomes `busy` and can no longer be claimed.
  // A claimed one is being handed to the route, so it waits for `sent`.
  func wait() -> DictationOutcome {
    var limit = deadline
    while true {
      let timedOut = decided.wait(timeout: limit) == .timedOut
      let outcome = state.withLock { s -> DictationOutcome? in
        switch s {
        case .done(let o): return o
        case .open where timedOut: s = .done(.busy); return .busy
        case .open, .sending: return nil
        }
      }
      if let outcome { return outcome }
      if timedOut { limit = .distantFuture }
    }
  }

  static func selfCheck() -> String? {
    let sent = DictationGate(budget: .seconds(5))
    guard sent.claimSend(), !sent.claimSend() else { return "dictation gate claimed twice" }
    sent.refuse(.busy)
    sent.sent()
    guard sent.wait() == .accepted else { return "dictation gate: a claimed send was answered as not sent" }
    let refused = DictationGate(budget: .seconds(5))
    refused.refuse(.local)
    guard !refused.claimSend(), refused.wait() == .local else { return "dictation gate: a refused text could still be sent" }
    let late = DictationGate(budget: .milliseconds(1))
    Thread.sleep(forTimeInterval: 0.01)
    guard !late.claimSend(), late.wait() == .busy else { return "dictation gate: a send after the deadline" }
    let silent = DictationGate(budget: .milliseconds(20))
    guard silent.wait() == .busy, !silent.claimSend() else { return "dictation gate: a send after a busy reply" }
    return nil
  }
}
