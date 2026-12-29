import AcuShared
import AppKit

// What the user is told: derived by `Link.userPhase()`; every user-visible client status text comes from here. Log lines stay technical
// (the `ui: status <case>` line carries the technical reason of .noResponse). Pairing copy is built from the result code, its value and the
// server name; the server's reason string is not shown for codes 1–4.
enum UserPhase: Equatable {
  case searching, notFound, denied
  case stopped(reason: String)
  case connecting(server: String, via: String?)
  case connected(server: String, via: String)
  case noResponse(server: String, via: String?, reason: String)
  // `stalled` is false until `lostAt` is at least `tbRetryBlock` old. Retry keeps running.
  case unreachable(server: String, via: String?, cause: String, stalled: Bool)
  // attemptsLeft nil: no result line. > 0: wrong, try again. == 0: the server shows a new code. stale: this Mac's secret was dropped.
  case pairing(server: String, serverID: String, otherID: String?, attemptsLeft: Int?, stale: Bool)
  case waitingToPair(server: String)  // result 4, value other than 1: another Mac is pairing; retry every 3 s
  case rejected(server: String, reason: String)  // a result code this client does not know
  case cancelled(server: String)  // Cancel on the code step, the not-open wait, or rejected: Connect and Quit, session stays live

  // Bonjour service name, or the pinned host when there is no Bonjour name. Never "Mac mini".
  static func serverName(_ server: String) -> String { server.isEmpty ? "this server" : server }

  var title: String {
    switch self {
    case .searching: return "Looking for AcuLux Server…"
    case .notFound: return "AcuLux Server not found"
    case .denied: return "Local Network access is off"
    case .stopped(let reason):
      return reason == byeReplacedBySameClient ? "This Mac connected again" : "AcuLux Server stopped streaming"
    case .noResponse: return "Cannot connect to AcuLux Server"
    case .connecting(let s, _): return s.isEmpty ? "Found AcuLux Server" : "Found AcuLux Server on \(s)"
    case .connected(let s, _): return "Connected to \(s)"
    case .unreachable(let s, _, _, _): return s.isEmpty ? "Reconnecting…" : "Reconnecting to \(s)…"
    case .pairing(let server, _, _, _, _): return "Pair with \(Self.serverName(server))"
    case .waitingToPair(let server): return "\(Self.serverName(server)) is pairing another Mac"
    case .rejected(let server, _): return "\(Self.serverName(server)) refused this connection"
    case .cancelled: return "Connection cancelled"
    }
  }
  var detail: String {
    switch self {
    case .searching: return "AcuLux Server runs on the Mac\u{00A0}mini and shows its screen here. Make sure it is open there."
    case .notFound: return "Open AcuLux Server on the Mac\u{00A0}mini and connect the Macs by Thunderbolt cable or the same Wi-Fi. Then press Connect."
    case .denied: return "Turn on AcuLux Client in Local Network settings, then press Connect."
    case .stopped(let reason): return stoppedDetail(reason)
    case .noResponse(_, let via, _):
      return "The Mac\u{00A0}mini did not answer\(via.map { " over \($0)" } ?? ""). Check that AcuLux Server shows Running there, then press Connect."
    case .connecting(_, let via): return via.map { "Connecting over \($0)…" } ?? "Connecting…"
    case .connected(_, let via): return "Over \(via). Waiting for the first picture…"
    case .unreachable(_, _, let cause, let stalled):
      let lost = "The connection to the Mac\u{00A0}mini was lost (\(cause)). AcuLux Client reconnects on its own."
      if !stalled { return lost }
      return lost + " Press Connect to try now."
    case .pairing:
      return codeStep()?.shown ?? ""
    case .waitingToPair(let server):
      return "This window continues by itself when \(Self.serverName(server)) is done."
    case .rejected(let server, let reason):
      let t = "\(Self.serverName(server)) refused this connection"
      if reason.isEmpty || reason == t { return "No reason was given." }
      return reason
    case .cancelled(let server): return "Press Connect to try \(Self.serverName(server)) again."
    }
  }
  // Searching, connecting, connected-before-the-picture, reconnecting before the 30 s bound, or a server stop other than `byeReplacedBySameClient`: only Quit shows, with a spinner.
  // Stalled `.unreachable` and that same-client stop show Connect. The not-open wait is that spinner with Cancel. Never-connected failures show Connect.
  var busy: Bool {
    switch self {
    case .searching, .connecting, .connected, .waitingToPair: return true
    case .stopped(let reason): return reason != byeReplacedBySameClient
    case .unreachable(_, _, _, let stalled): return !stalled
    default: return false
    }
  }
  // One line for the menu bar item and the HUD.
  var short: String {
    switch self {
    case .searching: return "Looking for AcuLux Server…"
    case .notFound: return "AcuLux Server not found. Open it on the Mac\u{00A0}mini."
    case .denied: return "Local Network access is off for AcuLux Client"
    case .stopped(let reason):
      return reason == byeReplacedBySameClient ? "This Mac connected again" : "AcuLux Server stopped streaming"
    case .noResponse: return "The Mac\u{00A0}mini did not answer"
    case .connecting(let s, _): return s.isEmpty ? "Connecting…" : "Connecting to \(s)…"
    case .connected(let s, _): return "Connected to \(s)"
    case .unreachable(let s, _, _, _): return s.isEmpty ? "Reconnecting…" : "Reconnecting to \(s)…"
    case .pairing(let server, _, _, _, _): return "Pair with \(Self.serverName(server))"
    case .waitingToPair(let server): return "\(Self.serverName(server)) is pairing another Mac"
    case .rejected(let server, _): return "\(Self.serverName(server)) refused this connection"
    case .cancelled: return "Connection cancelled"
    }
  }

  // Nil when this phase does not mark a shown frame. `StalePlate.label` and `renderStaleMarkers` both read this.
  // The four connect-phase cases are what a manual Connect (`Link.retry()`) leaves while the frozen frame stays.
  var staleLabel: String? {
    switch self {
    case .searching, .connecting, .noResponse, .notFound: return "Reconnecting…"
    case .unreachable(_, _, let cause, let stalled):
      if stalled, !cause.isEmpty { return "Reconnecting… \(cause)" }
      return "Reconnecting…"
    case .stopped(let reason):
      return reason == byeReplacedBySameClient ? "This Mac connected again" : "AcuLux Server stopped streaming"
    case .pairing: return "Enter the pairing code in the AcuLux Client window"
    case .waitingToPair(let server): return "\(Self.serverName(server)) is pairing another Mac"
    case .rejected(let server, _): return "\(Self.serverName(server)) refused this connection"
    default: return nil
    }
  }

  // Shown text, and the body plus the longer wrong-code line for layout, so `pairing`, `pairing-wrong`
  // and `pairing-new-code` share a code-field y. `pairing-stale` and `pairing-other` are taller.
  func codeStep() -> (shown: String, measure: String)? {
    guard case .pairing(let server, let id, let other, let attempts, let stale) = self else { return nil }
    let name = Self.serverName(server)
    var lines: [String] = []
    if stale { lines.append("\(name) no longer knows this Mac.") }
    lines.append("Enter the code shown on \(name).")
    if let other {
      lines.append("Paired with another Mac named \(name) (ID \(other)). This one is \(id). Pair only if you replaced it.")
    }
    let body = lines.joined(separator: "\n")
    let again = "Wrong code, try again."
    let fresh = "Wrong code. \(name) now shows a new code."
    let reserved = again.count >= fresh.count ? again : fresh
    let result: String? = attempts.map { $0 > 0 ? again : fresh }
    let shown = result.map { body + "\n" + $0 } ?? (body + "\n\u{00A0}")
    let measure = body + "\n" + reserved
    return (shown, measure)
  }

  // `bye` payload: `server stopped: …` (Stop, or settings apply), `server quitting`, and `byeReplacedBySameClient`.
  private func stoppedDetail(_ reason: String) -> String {
    if reason == byeReplacedBySameClient { return "Press Connect to take the screen back." }
    let r = reason.lowercased()
    if r.contains("quit") { return "AcuLux Server is quitting. AcuLux Client reconnects on its own when the server is back." }
    if r.contains("settings") { return "AcuLux Server stopped to apply its settings. AcuLux Client reconnects on its own." }
    if r.contains("stop") { return "Stop was pressed in AcuLux Server. Press Start there. AcuLux Client reconnects on its own." }
    if reason.isEmpty { return "AcuLux Server stopped streaming. AcuLux Client reconnects on its own." }
    return "AcuLux Server stopped streaming (\(reason)). AcuLux Client reconnects on its own."
  }
}

// Clickable footer: pointing hand, click handler.
private final class VersionsLabel: NSTextField {
  var onClick: (() -> Void)?
  init() { super.init(frame: .zero); isEditable = false; isSelectable = false; isBordered = false; drawsBackground = false; maximumNumberOfLines = 2; usesSingleLineMode = false; cell?.wraps = true }
  required init?(coder: NSCoder) { fatalError() }
  override func mouseDown(with e: NSEvent) { onClick?() }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

private final class StatusContent: NSView {
  override func draw(_ r: NSRect) { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
}

// Shown from launch until the first frame; the stream window takes over (`dismiss`), closing it quits the client (App.windowWillClose).
// Fixed geometry: the text block has a fixed height, so the buttons stay where they are in every state.
final class StatusWindow {
  static let localNetworkSettings = "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
  let window: NSWindow
  var onConnect: (() -> Void)?, onQuit: (() -> Void)?, onCancel: (() -> Void)?
  var onPair: ((String) -> Void)?
  var onCopyVersions: (() -> Void)?
  private let build = VersionsLabel()
  private var spinnerTop: NSLayoutConstraint!
  private var titleHeight: NSLayoutConstraint!
  private var detailTop: NSLayoutConstraint!
  private var detailHeight: NSLayoutConstraint!
  private var codeTop: NSLayoutConstraint!
  private var buttonsTop: NSLayoutConstraint!
  private var versionsText = ""
  private let icon = NSImageView(), titleLabel = NSTextField(labelWithString: ""), detailLabel = NSTextField(wrappingLabelWithString: ""), spinner = NSProgressIndicator()
  private let codeField = NSTextField(string: "")
  private let connectButton = NSButton(title: "Connect", target: nil, action: nil), quitButton = NSButton(title: "Quit", target: nil, action: nil)
  private let pairButton = NSButton(title: "Pair", target: nil, action: nil)
  private let settingsButton = NSButton(title: "Open System Settings", target: nil, action: nil)
  private(set) var phase: UserPhase?

  init(screen: NSScreen) {
    let size = NSSize(width: 460, height: 304)
    window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
    window.title = "AcuLux Client"
    window.isReleasedWhenClosed = false
    let content = StatusContent(frame: NSRect(origin: .zero, size: size))
    icon.image = NSApp.applicationIconImage
    icon.imageScaling = .scaleProportionallyUpOrDown
    titleLabel.alignment = .center
    titleLabel.lineBreakMode = .byTruncatingMiddle
    detailLabel.font = .systemFont(ofSize: 13)
    detailLabel.textColor = .secondaryLabelColor
    detailLabel.alignment = .center
    detailLabel.preferredMaxLayoutWidth = 380
    detailLabel.maximumNumberOfLines = 4
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isIndeterminate = true
    codeField.font = .monospacedDigitSystemFont(ofSize: 18, weight: .regular)
    codeField.alignment = .center
    codeField.placeholderString = "6 digits"
    codeField.isHidden = true
    connectButton.bezelStyle = .push
    connectButton.keyEquivalent = "\r"
    connectButton.bezelColor = .controlAccentColor
    connectButton.target = self; connectButton.action = #selector(connectPressed)
    quitButton.bezelStyle = .push
    quitButton.target = self; quitButton.action = #selector(quitPressed)
    pairButton.bezelStyle = .push
    pairButton.target = self; pairButton.action = #selector(pairPressed)
    pairButton.isHidden = true
    settingsButton.bezelStyle = .push
    settingsButton.target = self; settingsButton.action = #selector(settingsPressed)
    let buttons = NSStackView(views: [quitButton, settingsButton, pairButton, connectButton])
    buttons.orientation = .horizontal
    buttons.spacing = 12
    buttons.detachesHiddenViews = true  // a hidden Pair or Settings button does not leave a gap
    build.font = .systemFont(ofSize: 10)
    build.textColor = .tertiaryLabelColor
    build.alignment = .center
    build.lineBreakMode = .byTruncatingTail
    build.toolTip = "Click to copy"
    build.onClick = { [weak self] in self?.onCopyVersions?() }
    setVersions(server: nil)
    let all: [NSView] = [icon, titleLabel, detailLabel, codeField, spinner, buttons, build]
    for v in all { v.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(v) }
    spinnerTop = spinner.topAnchor.constraint(equalTo: content.topAnchor, constant: 200)
    func top(_ v: NSView, _ y: CGFloat, _ h: CGFloat) -> [NSLayoutConstraint] {
      [v.topAnchor.constraint(equalTo: content.topAnchor, constant: y), v.heightAnchor.constraint(equalToConstant: h), v.centerXAnchor.constraint(equalTo: content.centerXAnchor)]
    }
    // y from the top: icon 24-80, title 92-118, detail 126-194 (4 lines), spinner 200-216, buttons 224-254, build 262-292 (one or two lines, click copies).
    var cs: [NSLayoutConstraint] = []
    titleHeight = titleLabel.heightAnchor.constraint(equalToConstant: 26)
    detailTop = detailLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 126)
    detailHeight = detailLabel.heightAnchor.constraint(equalToConstant: 68)
    codeTop = codeField.topAnchor.constraint(equalTo: content.topAnchor, constant: 196)
    buttonsTop = buttons.topAnchor.constraint(equalTo: content.topAnchor, constant: 224)
    cs += top(icon, 24, 56)
    cs += [titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 92), titleHeight, titleLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor)]
    cs += [detailTop, detailHeight, detailLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor)]
    cs += [codeTop, codeField.heightAnchor.constraint(equalToConstant: 24), codeField.centerXAnchor.constraint(equalTo: content.centerXAnchor)]
    cs += [buttonsTop, buttons.heightAnchor.constraint(equalToConstant: 30), buttons.centerXAnchor.constraint(equalTo: content.centerXAnchor)]
    cs += [spinner.heightAnchor.constraint(equalToConstant: 16), spinner.centerXAnchor.constraint(equalTo: content.centerXAnchor), spinnerTop]
    cs += [
      icon.widthAnchor.constraint(equalToConstant: 56),
      titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
      detailLabel.widthAnchor.constraint(equalToConstant: 380),
      codeField.widthAnchor.constraint(equalToConstant: 140),
      spinner.widthAnchor.constraint(equalToConstant: 16),
      connectButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
      pairButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
      quitButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
      build.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      build.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
      build.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
    ]
    NSLayoutConstraint.activate(cs)
    window.contentView = content
    let f = screen.visibleFrame
    window.setFrameOrigin(NSPoint(x: f.midX - window.frame.width / 2, y: f.midY - window.frame.height / 2))
  }

  // Footer: the client line, plus the server line once the server sent its serverInfo. A click copies exactly these lines (App.copyVersions).
  func setVersions(server: String?) {
    versionsText = ClientStatusItem.buildText + (server.map { "\n\($0)" } ?? "")
    build.stringValue = versionsText
  }
  // "Copied" for ~1 s, then the versions again.
  func flashCopied() {
    build.stringValue = "Copied"
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in if let self { self.build.stringValue = self.versionsText } }
  }

  @objc private func connectPressed() { onConnect?() }
  @objc private func pairPressed() {
    let digits = String(codeField.stringValue.filter(\.isNumber).prefix(6))
    guard digits.count == 6 else { return }
    onPair?(digits)
  }
  @objc private func quitPressed() { onQuit?() }
  @objc private func cancelPressed() { onCancel?() }
  @objc private func settingsPressed() {
    acuLog("ui: open System Settings, Local Network")
    if let u = URL(string: Self.localNetworkSettings) { NSWorkspace.shared.open(u) }
  }

  private func titleWidth(_ s: String, _ size: CGFloat) -> CGFloat {
    (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width
  }

  // A long Mac name shrinks the title (20 pt down to 16 pt); if it still does not fit, the name moves into the wrapping detail text. Never cut.
  // A pairing title that still does not fit wraps to two lines and keeps the server name (no "Mac mini" stand-in).
  func update(_ p: UserPhase) {
    guard p != phase else { return }
    phase = p
    var title = p.title, detail = p.detail
    var size: CGFloat = 20
    var titleLines = 1
    while size > 16, titleWidth(title, size) > 400 { size -= 1 }
    if titleWidth(title, size) > 400 {
      switch p {
      case .connecting(let s, _): title = "Found AcuLux Server"; detail = "On \(s)\n" + detail
      case .connected(let s, let via): title = "Connected"; detail = "To \(s) over \(via). Waiting for the first picture…"
      case .unreachable(let s, _, _, _): title = "Reconnecting…"; detail = "To \(s).\n" + detail
      case .pairing, .waitingToPair, .rejected: titleLines = 2; size = 16
      default: break
      }
      if titleLines == 1 { size = 20 }
    }
    titleLabel.font = .systemFont(ofSize: size, weight: .semibold)
    titleLabel.maximumNumberOfLines = titleLines
    titleLabel.lineBreakMode = titleLines == 2 ? .byWordWrapping : .byTruncatingMiddle
    titleLabel.cell?.wraps = titleLines == 2
    titleLabel.stringValue = title
    detailLabel.stringValue = detail
    let pairingOther: Bool? = if case .pairing(_, _, let other, _, _) = p { other != nil } else { nil }
    let isPairing = pairingOther != nil
    let isWaiting = if case .waitingToPair = p { true } else { false }
    let isRejected = if case .rejected = p { true } else { false }
    let cancels = isPairing || isWaiting || isRejected
    let roomy = isPairing || isWaiting || isRejected
    let titleH: CGFloat = titleLines == 2 ? 44 : 26
    titleHeight.constant = titleH
    let titleExtra = titleH - 26
    detailTop.constant = 126 + titleExtra
    detailLabel.maximumNumberOfLines = roomy ? 0 : 4
    // Code step: measure with the reserved result line, then show `detail` (that line is a blank when there is no result).
    if let step = p.codeStep() { detailLabel.stringValue = step.measure }
    let measured = ceil(detailLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 380, height: 2000)).height ?? 34)
    if p.codeStep() != nil { detailLabel.stringValue = detail }
    let detailH = roomy ? max(68, min(200, measured + 2)) : 68
    detailHeight.constant = detailH
    let codeY = isPairing ? detailTop.constant + detailH + 8 : 196 + titleExtra
    codeTop.constant = codeY
    let textBottom = detailTop.constant + (roomy ? detailH : min(measured, 68))
    var buttonsY = 224 + titleExtra
    if isPairing { buttonsY = codeY + 24 + 10 }
    else if textBottom + 34 > buttonsY { buttonsY = textBottom + 34 }
    buttonsTop.constant = buttonsY
    let contentH = max(304 + titleExtra, buttonsY + 76)
    let currentH = window.contentView?.bounds.height ?? 0
    if abs(currentH - contentH) > 0.5 { window.setContentSize(NSSize(width: 460, height: contentH)) }
    spinner.isHidden = !p.busy
    if p.busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    codeField.isHidden = !isPairing  // the typed digits stay; a countdown update must not clear them
    pairButton.isHidden = !isPairing
    pairButton.title = pairingOther == true ? "Pair anyway" : "Pair"
    pairButton.isEnabled = isPairing
    connectButton.isHidden = p.busy || isPairing
    connectButton.title = "Connect"
    connectButton.isEnabled = true
    quitButton.title = cancels ? "Cancel" : "Quit"
    quitButton.action = cancels ? #selector(cancelPressed) : #selector(quitPressed)
    settingsButton.isHidden = p != .denied
    // Default button (blue, Return): Settings when denied, Pair on the code step, Connect on a generic refusal. None while busy or waiting.
    let primary: NSButton? = p.busy ? nil : (p == .denied ? settingsButton : (isPairing ? pairButton : connectButton))
    for b in [connectButton, settingsButton, pairButton] { b.keyEquivalent = b === primary ? "\r" : ""; b.bezelColor = b === primary ? .controlAccentColor : nil }
    window.defaultButtonCell = primary?.cell as? NSButtonCell
    // The spinner sits right under the text. Non-pairing buttons stay put unless the text would run into them.
    spinnerTop.constant = textBottom + 10
  }

  func show(focus: Bool) {
    if focus { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) } else { window.orderFrontRegardless() }
  }
  func dismiss() { window.delegate = nil; window.close() }

  // Offscreen (ACU_UI_RENDER): the whole window frame, never ordered front.
  func codeFieldY() -> Int {
    guard let content = window.contentView else { return -1 }
    content.layoutSubtreeIfNeeded()
    let r = codeField.convert(codeField.bounds, to: content)
    return Int(r.origin.y.rounded())
  }

  func renderPNG(_ path: String, dark: Bool) -> Bool {
    guard let content = window.contentView, let frame = content.superview else { return false }
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    content.layoutSubtreeIfNeeded()
    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return false }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
  }
}

// ACU_UI_RENDER=<dir>: every status window state to <dir>/client-<state>-<light|dark>.png, plus the Cmd-W check.
func renderStatusStates(dir: String) {
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  let w = StatusWindow(screen: targetScreen())
  let states: [(String, UserPhase)] = [
    ("searching", .searching),
    ("connecting-thunderbolt", .connecting(server: "Mac\u{00A0}mini", via: "Thunderbolt")),
    ("connecting-wifi", .connecting(server: "Mac\u{00A0}mini", via: "Wi-Fi")),
    ("connected", .connected(server: "Mac\u{00A0}mini", via: "Thunderbolt")),
    ("connecting-long-name", .connecting(server: "Denis Longname's Mac\u{00A0}mini (2) in the studio", via: "Thunderbolt")),
    ("connected-long-name", .connected(server: "Denis Longname's Mac\u{00A0}mini (2) in the studio", via: "Wi-Fi")),
    ("not-found", .notFound),
    ("no-response-thunderbolt", .noResponse(server: "Mac\u{00A0}mini", via: "Thunderbolt", reason: "the connection was refused")),
    ("no-response-wifi", .noResponse(server: "Mac\u{00A0}mini", via: "Wi-Fi", reason: "no answer within 5 seconds")),
    ("unreachable", .unreachable(server: "Mac\u{00A0}mini", via: "Thunderbolt", cause: "the Thunderbolt link dropped", stalled: false)),
    ("unreachable-long-name", .unreachable(server: "Denis Longname's Mac\u{00A0}mini (2) in the studio", via: "Wi-Fi", cause: "it timed out", stalled: false)),
    ("stopped-stop", .stopped(reason: "server stopped: stop requested (window)")),
    ("stopped-quit", .stopped(reason: "server quitting")),
    ("denied", .denied),
    ("pairing", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: nil, stale: false)),
    ("pairing-stale", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: nil, stale: true)),
    ("pairing-other", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: "FFFF-0000", attemptsLeft: nil, stale: false)),
    ("pairing-wrong", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: 2, stale: false)),
    ("pairing-new-code", .pairing(server: "studio-mini", serverID: "1A2B-3C4D", otherID: nil, attemptsLeft: 0, stale: false)),
    ("rejected", .rejected(server: "studio-mini", reason: "")),
    ("rejected-declined", .rejected(server: "studio-mini", reason: "Pairing was cancelled on studio-mini.")),
    ("waiting-busy", .waitingToPair(server: "studio-mini")),
    ("cancelled", .cancelled(server: "studio-mini")),
  ]
  for (name, p) in states {
    w.update(p)
    if name == "pairing" || name == "pairing-wrong" || name == "pairing-new-code" {
      print("code field \(name) y=\(w.codeFieldY())")
    }
    for dark in [false, true] {
      let path = "\(dir)/client-\(name)-\(dark ? "dark" : "light").png"
      print("\(w.renderPNG(path, dark: dark) ? "wrote" : "FAILED") \(path)")
    }
  }
  // Footer variants: one version, both versions, the Copied confirmation.
  w.update(.searching)
  for (name, server, copied) in [("footer-one-version", nil, false), ("footer-both-versions", "AcuLux Server 0.2.0 (build 127) · 1a2b3c4", false), ("footer-copied", "AcuLux Server 0.2.0 (build 127) · 1a2b3c4", true)] as [(String, String?, Bool)] {
    w.setVersions(server: server)
    if copied { w.flashCopied() }
    for dark in [false, true] {
      let path = "\(dir)/client-\(name)-\(dark ? "dark" : "light").png"
      print("\(w.renderPNG(path, dark: dark) ? "wrote" : "FAILED") \(path)")
    }
  }
  // Cmd-W: the Window menu's Close item is performClose: with key equivalent w, and the window validates it (closable).
  let close = NSApp.mainMenu?.items.compactMap { $0.submenu }.flatMap { $0.items }.first { $0.keyEquivalent == "w" }
  let ok = close?.action == #selector(NSWindow.performClose(_:)) && close.map { w.window.validateMenuItem($0) } == true
  print("menu check: Cmd-W Close -> performClose, validates on the status window: \(ok ? "PASS" : "FAIL")")
}
