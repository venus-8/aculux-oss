import AcuShared

// "Check Setup": what the user still has to do on this Mac. `SetupCheck.evaluate` is the whole decision (inputs -> rows
// and verdict) and reads nothing; `App.setupInputs` reads the live states, `SetupSheet` shows the report. A state that cannot
// be read is `.unknown`, never `.ok`. An optional item is never `.missing`.

enum SetupState: Equatable {
  case ok, missing, unknown
  case off  // switched off or not in use, and that is not a problem
}

enum SetupFix: Equatable {
  case openLocalNetwork, connect, enterCode, turnOnPaste, reconnect, retryDictation, allowAccessibility

  var title: String {
    switch self {
    case .openLocalNetwork: return "Open System Settings"
    case .connect: return "Connect"
    case .enterCode: return "Enter Code"
    case .turnOnPaste: return "Turn On"
    case .reconnect: return "Reconnect"
    case .retryDictation: return "Try Again"
    case .allowAccessibility: return "Allow…"
    }
  }
}

struct SetupRow: Equatable {
  var title: String
  var state: SetupState
  var status: String
  var sentence: String
  var fix: SetupFix?
}

struct SetupReport: Equatable {
  var verdict: String
  var state: SetupState  // of the verdict: ok, missing or unknown
  var needed: [SetupRow]
  var optional: [SetupRow]
}

struct SetupInputs: Equatable {
  var session: Bool  // Start until Stop
  var phase: UserPhase?  // nil: no connection state yet
  var pasteOn: Bool
  var pasteAccepted: Bool?  // whether the mini takes pasted text on this connection; nil: it has not said
  var universalControl: Bool
  var dictation: DictationListening
  var accessibility: Bool
}

enum SetupCheck {
  static let localNetworkTitle = "Local Network access"
  static let connectionTitle = "Connection to the mini"
  static let pasteTitle = "Paste Hex dictation on the mini"
  static let dictationTitle = "Dictation from Hen"
  static let accessibilityTitle = "Accessibility"

  static func evaluate(_ i: SetupInputs) -> SetupReport {
    let needed = [localNetwork(i), connection(i), paste(i), dictation(i.dictation)]
    let missing = needed.filter { $0.state == .missing }.count
    let verdict: String, state: SetupState
    if missing > 0 {
      (verdict, state) = (missing == 1 ? "Missing: 1 thing to set up below." : "Missing: \(missing) things to set up below.", .missing)
    } else if needed.contains(where: { $0.state == .unknown }) {
      (verdict, state) = ("Nothing to set up; some items are not checked.", .unknown)
    } else {
      (verdict, state) = ("Nothing is needed from you.", .ok)
    }
    return SetupReport(verdict: verdict, state: state, needed: needed, optional: [accessibility(i.accessibility)])
  }

  private static func localNetwork(_ i: SetupInputs) -> SetupRow {
    let without = "Without it this Mac cannot find or reach the mini"
    switch i.session ? i.phase : nil {
    case .denied?:
      return SetupRow(title: localNetworkTitle, state: .missing, status: "No access",
                      sentence: "The mini cannot be reached. Check that it is on; if it is, turn on AcuLux Client in Local Network settings.", fix: .openLocalNetwork)
    // The mini answered over the network on this connection.
    case .connected?, .pairing?, .waitingToPair?, .rejected?:
      return SetupRow(title: localNetworkTitle, state: .ok, status: "On", sentence: without + ".")
    default:
      return SetupRow(title: localNetworkTitle, state: .unknown, status: "Not checked", sentence: without + "; this is checked once the mini answers.")
    }
  }

  private static func connection(_ i: SetupInputs) -> SetupRow {
    let none = "No picture, typing or dictation"
    func row(_ state: SetupState, _ status: String, _ sentence: String, _ fix: SetupFix? = nil) -> SetupRow {
      SetupRow(title: connectionTitle, state: state, status: status, sentence: sentence, fix: fix)
    }
    func unknown(_ sentence: String) -> SetupRow { row(.unknown, "Not checked", sentence) }
    func missing(_ sentence: String, _ fix: SetupFix = .connect) -> SetupRow { row(.missing, "Not connected", sentence, fix) }
    guard i.session else { return unknown("\(none) without it: close this sheet and press Start to check it.") }
    switch i.phase {
    case nil, .searching?, .connecting?: return unknown("\(none) without it; AcuLux Client is still connecting.")
    case .connected?: return row(.ok, "Connected", "Without it there is no picture, typing or dictation.")
    case .denied?: return unknown("\(none) without it; see Local Network access above.")
    case .waitingToPair?: return unknown("No picture yet: the mini is pairing another Mac, and AcuLux Client continues by itself.")
    case .unreachable(_, _, _, false)?: return unknown("No picture right now: the connection dropped and AcuLux Client is reconnecting.")
    case .unreachable?: return missing("\(none): the connection was lost. Check that the mini is on, then press Connect.")
    case .notFound?: return missing("\(none): open AcuLux Server on the Mac\u{00A0}mini, then press Connect.")
    case .noResponse?: return missing("\(none): check that AcuLux Server shows Running on the mini, then press Connect.")
    case .pairing?: return missing("\(none) until you enter the code shown on the mini.", .enterCode)
    case .rejected?: return missing("\(none): AcuLux Server refused this Mac. Press Connect to try again.")
    case .cancelled?: return missing("\(none): you cancelled the connection. Press Connect to try again.")
    case .stopped(let reason)?:
      if reason == byeReplacedBySameClient { return missing("No picture here: this Mac connected again. Press Connect to take the screen back.") }
      return missing("\(none): AcuLux Server stopped streaming. Make sure it is running on the mini.")
    }
  }

  private static func paste(_ i: SetupInputs) -> SetupRow {
    func row(_ state: SetupState, _ status: String, _ sentence: String, _ fix: SetupFix? = nil) -> SetupRow {
      SetupRow(title: pasteTitle, state: state, status: status, sentence: sentence, fix: fix)
    }
    let without = "Without it, what you dictate on this Mac does not reach the mini."
    // With Universal Control on, capture is off: the setting has no effect either way.
    if i.universalControl { return row(.off, "Not used", "Not used while Use Universal Control is checked: AcuLux Client then sends no dictation.") }
    if !i.pasteOn { return row(.missing, "Off", without, .turnOnPaste) }
    if i.session, case .connected? = i.phase, i.pasteAccepted == false {
      return row(.missing, "Not accepted", "Dictation does not reach the mini on this connection: reconnect, or update AcuLux Server there.", .reconnect)
    }
    return row(.ok, "On", without)
  }

  private static func dictation(_ d: DictationListening) -> SetupRow {
    func row(_ state: SetupState, _ status: String, _ sentence: String, _ fix: SetupFix? = nil) -> SetupRow {
      SetupRow(title: dictationTitle, state: state, status: status, sentence: sentence, fix: fix)
    }
    let cannot = "Hen cannot send dictation"
    switch d {
    case .listening: return row(.ok, "Ready", "Without it, the Hen app on this Mac cannot send dictation to the mini.")
    case .notStarted: return row(.unknown, "Not checked", "Without it \(cannot); this run of AcuLux Client does not open it.")
    case .noTeamSignature: return row(.missing, "Not listening", "\(cannot): this copy of AcuLux Client is unsigned. Install the signed app.")
    case .inUse: return row(.missing, "Not listening", "\(cannot): another copy of AcuLux Client holds it. Quit that copy first.", .retryDictation)
    case .failed: return row(.missing, "Not listening", "\(cannot): its socket could not be created. The log says why.", .retryDictation)
    }
  }

  private static func accessibility(_ granted: Bool) -> SetupRow {
    if granted {
      return SetupRow(title: accessibilityTitle, state: .ok, status: "On", sentence: "Cmd-Tab, other global hotkeys and the pinch gesture reach the mini. Nothing else needs it.")
    }
    return SetupRow(title: accessibilityTitle, state: .off, status: "Off",
                    sentence: "Without it, only Cmd-Tab, other global hotkeys and the pinch gesture do not reach the mini.", fix: .allowAccessibility)
  }

  static func selfCheck() -> String? {
    var bad: [String] = []
    func expect(_ name: String, _ ok: Bool) { if !ok { bad.append("SetupCheck \(name)") } }
    let connected = UserPhase.connected(server: "mini", via: "Thunderbolt")
    let good = SetupInputs(session: true, phase: connected, pasteOn: true, pasteAccepted: true, universalControl: false, dictation: .listening, accessibility: true)
    func report(_ change: (inout SetupInputs) -> Void) -> SetupReport {
      var i = good
      change(&i)
      return evaluate(i)
    }
    func row(_ r: SetupReport, _ title: String) -> SetupRow? { (r.needed + r.optional).first { $0.title == title } }
    // Exactly the named needed row is missing, with that fix, and the verdict says so.
    func oneMissing(_ name: String, _ title: String, _ fix: SetupFix?, _ change: (inout SetupInputs) -> Void) {
      let r = report(change)
      expect("\(name): missing rows", r.needed.filter { $0.state == .missing }.map(\.title) == [title])
      expect("\(name): fix", row(r, title)?.fix == fix)
      expect("\(name): verdict", r.state == .missing && r.verdict == "Missing: 1 thing to set up below.")
    }

    let all = evaluate(good)
    expect("all good", all.state == .ok && all.verdict == "Nothing is needed from you." && (all.needed + all.optional).allSatisfy { $0.state == .ok && $0.fix == nil })
    oneMissing("local network", localNetworkTitle, .openLocalNetwork) { $0.phase = .denied }
    oneMissing("not found", connectionTitle, .connect) { $0.phase = .notFound }
    oneMissing("no answer", connectionTitle, .connect) { $0.phase = .noResponse(server: "mini", via: nil, reason: "") }
    oneMissing("lost", connectionTitle, .connect) { $0.phase = .unreachable(server: "mini", via: nil, cause: "", stalled: true) }
    oneMissing("server stopped", connectionTitle, .connect) { $0.phase = .stopped(reason: "server quitting") }
    oneMissing("cancelled", connectionTitle, .connect) { $0.phase = .cancelled(server: "mini") }
    oneMissing("pairing", connectionTitle, .enterCode) { $0.phase = .pairing(server: "mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: nil, stale: false) }
    oneMissing("paste off", pasteTitle, .turnOnPaste) { $0.pasteOn = false }
    oneMissing("paste not accepted", pasteTitle, .reconnect) { $0.pasteAccepted = false }
    oneMissing("socket in use", dictationTitle, .retryDictation) { $0.dictation = .inUse }
    oneMissing("socket failed", dictationTitle, .retryDictation) { $0.dictation = .failed }
    oneMissing("socket unsigned", dictationTitle, nil) { $0.dictation = .noTeamSignature }

    let optional = report { $0.accessibility = false }
    expect("optional off: verdict", optional.state == .ok && optional.verdict == all.verdict)
    expect("optional off: row", row(optional, accessibilityTitle)?.state == .off && row(optional, accessibilityTitle)?.fix == .allowAccessibility)

    let universal = report { $0.universalControl = true; $0.pasteOn = false }
    expect("universal control", universal.state == .ok && row(universal, pasteTitle)?.state == .off)

    let stopped = report { $0.session = false; $0.phase = nil; $0.pasteAccepted = nil }
    expect("not started: verdict", stopped.state == .unknown)
    expect("not started: rows", row(stopped, localNetworkTitle)?.state == .unknown && row(stopped, connectionTitle)?.state == .unknown)
    let connecting = report { $0.phase = .connecting(server: "mini", via: nil); $0.pasteAccepted = nil }
    expect("connecting", connecting.state == .unknown && row(connecting, connectionTitle)?.state == .unknown)
    let dropped = report { $0.phase = .unreachable(server: "mini", via: nil, cause: "", stalled: false) }
    expect("reconnecting", dropped.state == .unknown && row(dropped, connectionTitle)?.fix == nil)
    expect("socket not started", report { $0.dictation = .notStarted }.state == .unknown)

    let two = report { $0.pasteOn = false; $0.phase = .notFound }
    expect("two missing", two.verdict == "Missing: 2 things to set up below.")
    return bad.isEmpty ? nil : bad.joined(separator: "; ")
  }
}
