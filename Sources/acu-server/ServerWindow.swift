import AcuShared
import AppKit

// Server window of a no-argument launch. Main thread only. Closing keeps the app (and the server) running.
struct ServerWindowActions {
  var toggleServer: () -> Void  // Start when stopped, Stop when running
  var setCodec: (String) -> Void  // auto | hevc | prores
  var setTransport: (String) -> Void  // udp | tcp
  var setPresence: (String) -> Void  // dock | menubar
  var setKeepAwake: (Bool) -> Void
  var setOpenAtLogin: (Bool) -> Void
  var setLogFiles: (Bool) -> Void
  var setShowLog: (Bool) -> Void
  var openScreenRecordingSettings: () -> Void
  var relaunch: () -> Void
  var quit: () -> Void
  var restartToApply: () -> Void  // codec or transport changed while running
  var setRequirePairingCode: (Bool) -> Void
  var forgetClient: (UUID) -> Void
  var cancelPairing: () -> Void  // declines that client; closing the window does not
}

private func label(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, secondary: Bool = false, wraps: Bool = true) -> NSTextField {
  let t = wraps ? NSTextField(wrappingLabelWithString: s) : NSTextField(labelWithString: s)
  t.font = .systemFont(ofSize: size, weight: weight)
  if secondary { t.textColor = .secondaryLabelColor }
  t.isSelectable = wraps
  return t
}

private func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
  let s = NSStackView(views: views); s.orientation = .horizontal; s.alignment = .centerY; s.spacing = spacing; return s
}

private func vstack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
  let s = NSStackView(views: views); s.orientation = .vertical; s.alignment = .leading; s.spacing = spacing; return s
}

// Leading views left, trailing views right, across the full width it is given.
private func edges(_ leading: [NSView], _ trailing: [NSView]) -> NSStackView {
  let s = NSStackView(); s.orientation = .horizontal; s.alignment = .centerY; s.spacing = 8
  s.setViews(leading, in: .leading); s.setViews(trailing, in: .trailing)
  return s
}

// Server version, then (while a client is connected) the client's: the two lines the user pastes into a report.
func versionsText(client: String?) -> String {
  [acuBuildInfo(app: "AcuLux Server").displayString, client].compactMap { $0 }.joined(separator: "\n")
}

// Small secondary label that copies on click: pointing hand, tooltip.
final class ClickLabel: NSTextField {
  var onClick: (() -> Void)?
  convenience init(size: CGFloat) {
    self.init(labelWithString: "")
    font = .systemFont(ofSize: size); textColor = .secondaryLabelColor
    toolTip = "Click to copy"
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
  override func mouseDown(with e: NSEvent) { onClick?() }
}

// Drawn views (no layer contents), so the offscreen render (renderWindowStates) shows them exactly as on screen.
private final class FillView: NSView {
  override func draw(_ r: NSRect) { NSColor.windowBackgroundColor.setFill(); r.fill() }
}

private final class StatusDot: NSView {
  var color = NSColor.systemGray { didSet { needsDisplay = true } }
  override var intrinsicContentSize: NSSize { NSSize(width: 10, height: 10) }
  override func draw(_ r: NSRect) { color.setFill(); NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).fill() }
}

private final class CardView: NSView {
  private let fill: NSColor
  init(_ content: NSView, fill: NSColor) {
    self.fill = fill
    super.init(frame: .zero)
    addSubview(content)
    content.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      content.topAnchor.constraint(equalTo: topAnchor, constant: 10), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ r: NSRect) { fill.setFill(); NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }
}

final class ServerWindow: NSObject, NSWindowDelegate {
  private static let width: CGFloat = 480, inset: CGFloat = 20
  private var window: NSWindow?
  private let actions: ServerWindowActions
  private let primary = NSButton(title: "Start", target: nil, action: nil)
  private let dot = StatusDot()
  private let stateLabel = label("Stopped", size: 15, weight: .semibold, wraps: false)
  private let detailLabel = label("", size: 12, secondary: true)
  private let statsLabel = label("", size: 11, secondary: true, wraps: false)
  private let buildLabel = ClickLabel(size: 11)
  private let headerVersion = ClickLabel(size: 11)
  private var headerVersionText = "", clientBuildText = ""
  private var copiedFlash: ClickLabel?  // the line that was clicked shows "Copied"
  private var clientHostText: String?
  private var fitKey = ""
  private let displayLabel = label("", size: 11, secondary: true)
  private let pairTitleLabel = label("", size: 15, weight: .semibold)
  private let pairCodeLabel: NSTextField = {
    let t = NSTextField(labelWithString: "")
    t.font = .monospacedDigitSystemFont(ofSize: 28, weight: .medium)
    t.alignment = .center
    t.maximumNumberOfLines = 1
    return t
  }()
  private let pairHintLabel = label("", size: 12, secondary: true)
  private let pairNewCodeLabel = label("Wrong code 3 times, this is a new code.", size: 12, secondary: true)
  private let pairCancel = NSButton(title: "Cancel", target: nil, action: nil)
  private var pairingBlock: NSStackView!
  private let requireCodeBox = NSButton(checkboxWithTitle: "Require pairing code", target: nil, action: nil)
  private let requireCodeHelp = label("Off: any Mac on this network connects. On: a new Mac needs a code shown here.", size: 11, secondary: true)
  private let rememberedTitle = label("Remembered Macs", size: 13, weight: .semibold, wraps: false)
  private let rememberedEmpty = label("No Mac has connected yet.", size: 12, secondary: true)
  private let rememberedStack = NSStackView()
  private let rememberedScroll = NSScrollView()
  private var rememberedHeight: NSLayoutConstraint!
  private var remembered: [Streamer.RememberedMac] = []
  private var rememberedKey = ""
  private var shownPairingEpoch = -1
  private var applyingSnapshot = false
  private let noticeTitle = label("", weight: .semibold), noticeDetail = label("", size: 12)
  private let noticeSettings = NSButton(title: "Open System Settings", target: nil, action: nil)
  private let noticeRelaunch = NSButton(title: "Relaunch", target: nil, action: nil)
  private var notice: NSView!
  private let codecPopup = NSPopUpButton(), transportPopup = NSPopUpButton(), presencePopup = NSPopUpButton()
  private let applyButton = NSButton(title: "Apply", target: nil, action: nil)
  private var committedCodec = "auto"
  private var committedTransport = "udp"
  private let keepAwake = NSButton(checkboxWithTitle: "Keep display awake", target: nil, action: nil)
  private let openAtLoginBox = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
  private let logFilesBox = NSButton(checkboxWithTitle: "Write log files to ~/tmp/acu-lux", target: nil, action: nil)
  private let codecs = [("auto", "Auto"), ("hevc", "HEVC"), ("prores", "ProRes")]
  private let transports = [("udp", "UDP"), ("tcp", "TCP")]
  private let presences = [("dock", "Menu bar and Dock"), ("menubar", "Menu bar only")]
  private let logToggle = NSButton(title: "Show Log", target: nil, action: nil)
  private let quitButton = NSButton(title: "Quit Server", target: nil, action: nil)
  private var logSection: NSView!
  private var logView: NSTextView!
  private var logScroll: NSScrollView!
  private var logTimer: Timer?
  private var logNext = 0, logShown = 0
  private var loggedWindowId = false
  private var serverState = ServerController.State.stopped
  private var snapshot: Streamer.Snapshot?

  init(actions: ServerWindowActions, display: String, codec: String, transport: String, presence: String, keepAwake on: Bool, logFiles files: Bool, showLog: Bool, openAtLogin: Bool, requirePairingCode: Bool) {
    self.actions = actions
    super.init()
    displayLabel.stringValue = display
    for (p, items, v) in [(codecPopup, codecs, codec), (transportPopup, transports, transport), (presencePopup, presences, presence)] {
      p.addItems(withTitles: items.map { $0.1 }); p.selectItem(at: items.firstIndex { $0.0 == v } ?? 0)
      p.widthAnchor.constraint(equalToConstant: 190).isActive = true
    }
    committedCodec = codec
    committedTransport = transport
    codecPopup.target = self; codecPopup.action = #selector(codecChanged)
    transportPopup.target = self; transportPopup.action = #selector(transportChanged)
    applyButton.target = self; applyButton.action = #selector(applyPressed)
    applyButton.controlSize = .small
    applyButton.isEnabled = false
    presencePopup.target = self; presencePopup.action = #selector(presenceChanged)
    keepAwake.state = on ? .on : .off; keepAwake.target = self; keepAwake.action = #selector(keepAwakeChanged)
    openAtLoginBox.state = openAtLogin ? .on : .off; openAtLoginBox.target = self; openAtLoginBox.action = #selector(openAtLoginChanged)
    logFilesBox.state = files ? .on : .off; logFilesBox.target = self; logFilesBox.action = #selector(logFilesChanged)
    requireCodeBox.state = requirePairingCode ? .on : .off
    requireCodeBox.target = self; requireCodeBox.action = #selector(requireCodeChanged)
    primary.target = self; primary.action = #selector(toggleServer)
    primary.bezelStyle = .push; primary.controlSize = .large  // default button (accent colour, Return) only while it reads Start: render()
    primary.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
    noticeSettings.target = self; noticeSettings.action = #selector(openSettings)
    noticeRelaunch.target = self; noticeRelaunch.action = #selector(relaunchApp)
    logToggle.target = self; logToggle.action = #selector(toggleLog)
    quitButton.target = self; quitButton.action = #selector(quitServer)
    pairCancel.target = self; pairCancel.action = #selector(cancelPairingPressed)
    pairCancel.controlSize = .small
    for lab in [pairTitleLabel, pairHintLabel, pairNewCodeLabel] { lab.preferredMaxLayoutWidth = 400; lab.alignment = .center }
    pairTitleLabel.alignment = .center
    let block = vstack([pairTitleLabel, pairCodeLabel, pairHintLabel, pairNewCodeLabel, pairCancel], spacing: 4)
    block.alignment = .centerX
    block.detachesHiddenViews = true
    pairingBlock = block
    pairingBlock.isHidden = true
    pairNewCodeLabel.isHidden = true
    rememberedStack.orientation = .vertical
    rememberedStack.alignment = .leading
    rememberedStack.spacing = 0
    rememberedScroll.documentView = rememberedStack
    rememberedScroll.hasVerticalScroller = true
    rememberedScroll.hasHorizontalScroller = false
    rememberedScroll.autohidesScrollers = true
    rememberedScroll.drawsBackground = false
    rememberedScroll.borderType = .noBorder
    // Document width is the clip view. A legacy scroller insets the clip, so Forget stays on the clip's trailing edge.
    rememberedStack.translatesAutoresizingMaskIntoConstraints = false
    rememberedStack.setHuggingPriority(.defaultLow, for: .horizontal)
    rememberedStack.setClippingResistancePriority(.defaultLow, for: .horizontal)
    rememberedScroll.setContentHuggingPriority(.defaultLow, for: .horizontal)
    NSLayoutConstraint.activate([
      rememberedStack.leadingAnchor.constraint(equalTo: rememberedScroll.contentView.leadingAnchor),
      rememberedStack.topAnchor.constraint(equalTo: rememberedScroll.contentView.topAnchor),
      rememberedStack.widthAnchor.constraint(equalTo: rememberedScroll.contentView.widthAnchor),
    ])
    rememberedHeight = rememberedScroll.heightAnchor.constraint(equalToConstant: 0)
    rememberedHeight.isActive = true
    rememberedScroll.isHidden = true

    // Header: icon, name and version; Start/Stop on the right.
    let icon = NSImageView(image: NSApp.applicationIconImage)
    icon.widthAnchor.constraint(equalToConstant: 44).isActive = true; icon.heightAnchor.constraint(equalToConstant: 44).isActive = true
    let b = acuBuildInfo(app: "AcuLux Server")
    headerVersionText = "\(b.marketingVersion) (build \(b.buildNumber)) · \(b.gitRevision)"
    headerVersion.stringValue = headerVersionText
    for l in [headerVersion, buildLabel] { l.onClick = { [weak self, weak l] in self?.copyVersions(pasteboard: true, from: l) } }
    let titles = vstack([label("AcuLux Server", size: 17, weight: .semibold, wraps: false), headerVersion], spacing: 1)
    let header = edges([icon, titles], [primary])

    let statusLines = vstack([hstack([dot, stateLabel]), detailLabel, pairingBlock, statsLabel, buildLabel, displayLabel], spacing: 4)
    statusLines.detachesHiddenViews = true
    pairingBlock.widthAnchor.constraint(equalTo: statusLines.widthAnchor).isActive = true
    for lab in [pairTitleLabel, pairCodeLabel, pairHintLabel, pairNewCodeLabel] {
      lab.widthAnchor.constraint(equalTo: pairingBlock.widthAnchor).isActive = true
    }
    let state = CardView(statusLines, fill: .quaternarySystemFill)

    let n = CardView(vstack([noticeTitle, noticeDetail, hstack([noticeSettings, noticeRelaunch])], spacing: 6), fill: NSColor.systemYellow.withAlphaComponent(0.16))
    n.isHidden = true
    notice = n

    // Settings: the macOS form layout, labels right-aligned to the controls.
    let showFinder = NSButton(title: "Show in Finder", target: self, action: #selector(showInFinder))
    showFinder.controlSize = .small
    let empty = NSGridCell.emptyContentView
    let grid = NSGridView(views: [
      [label("Codec:", wraps: false), codecPopup],
      [label("Transport:", wraps: false), transportPopup],
      [empty, hstack([label("Codec and transport need a server restart.", size: 11, secondary: true, wraps: false), applyButton])],
      [label("Show in:", wraps: false), presencePopup],
      [empty, keepAwake],
      [empty, openAtLoginBox],
      [empty, hstack([logFilesBox, showFinder])],
    ])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.columnSpacing = 8; grid.rowSpacing = 8
    grid.row(at: 2).topPadding = -4
    grid.row(at: 3).topPadding = 6

    // Log: every server line and every forwarded client line of this launch, from LogBuffer.
    let scroll = NSTextView.scrollableTextView()
    let tv = scroll.documentView as! NSTextView
    tv.isEditable = false; tv.isSelectable = true; tv.isRichText = false
    tv.usesFindBar = true; tv.isIncrementalSearchingEnabled = true
    tv.textContainerInset = NSSize(width: 4, height: 6)
    tv.isHorizontallyResizable = true;  // no soft wrap: long lines scroll sideways
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.textContainer?.widthTracksTextView = false
    tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    tv.drawsBackground = true; tv.backgroundColor = .textBackgroundColor
    scroll.borderType = .lineBorder
    scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
    let h = scroll.heightAnchor.constraint(equalToConstant: 260); h.priority = .init(249); h.isActive = true  // below every hugging priority: a taller window grows the log
    scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
    scroll.setContentHuggingPriority(.init(1), for: .vertical)
    logView = tv; logScroll = scroll
    let copy = NSButton(title: "Copy All", target: self, action: #selector(copyLog)), clear = NSButton(title: "Clear", target: self, action: #selector(clearLog))
    copy.controlSize = .small; clear.controlSize = .small
    let logCol = vstack([scroll, edges([label("Lines marked [client] come from the MacBook", size: 11, secondary: true, wraps: false)], [copy, clear])], spacing: 6)
    logCol.distribution = .fill
    logCol.setHuggingPriority(.init(1), for: .vertical)
    for v in logCol.arrangedSubviews { v.widthAnchor.constraint(equalTo: logCol.widthAnchor).isActive = true }
    logCol.isHidden = true
    logSection = logCol

    let footer = edges([logToggle], [quitButton])
    // This server only. Header and status lines still copy versionsText.
    let serverVersionText = b.displayString
    let serverVersionLine = ClickLabel(size: 11)
    serverVersionLine.stringValue = serverVersionText
    serverVersionLine.maximumNumberOfLines = 1
    serverVersionLine.lineBreakMode = .byClipping
    serverVersionLine.setContentHuggingPriority(.defaultLow, for: .horizontal)
    serverVersionLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    serverVersionLine.onClick = {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(serverVersionText, forType: .string)
    }
    let rememberedBlock = vstack([rememberedTitle, rememberedEmpty, rememberedScroll], spacing: 6)
    rememberedBlock.detachesHiddenViews = true
    for v in rememberedBlock.arrangedSubviews { v.widthAnchor.constraint(equalTo: rememberedBlock.widthAnchor).isActive = true }
    let settingsExtra = vstack([requireCodeBox, requireCodeHelp, rememberedBlock], spacing: 6)
    requireCodeHelp.alignment = .left
    // settingsExtra is the column. An unpinned child keeps its fitting width, so the empty line wraps at the title and Forget stops short of the window edge.
    let column = Self.width - 2 * Self.inset
    requireCodeHelp.preferredMaxLayoutWidth = column
    rememberedEmpty.preferredMaxLayoutWidth = column
    for v in [requireCodeHelp, rememberedBlock] as [NSView] {
      v.widthAnchor.constraint(equalTo: settingsExtra.widthAnchor).isActive = true
    }

    let stack = vstack([header, state, n, NSBox.separator(), grid, settingsExtra, NSBox.separator(), logCol, footer, serverVersionLine], spacing: 14)
    stack.distribution = .fill
    for v in [header, state, n, footer, logCol, settingsExtra, serverVersionLine] as [NSView] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    for v in stack.arrangedSubviews where v is NSBox { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    window = makeWindow(stack)
    render()
    setLogVisible(showLog, persist: false)
  }

  private func makeWindow(_ content: NSView) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    w.title = "AcuLux Server"
    w.isReleasedWhenClosed = false
    w.isRestorable = false  // no AppKit window restoration: a restored window must not reopen the app
    w.delegate = self
    let pad = FillView()
    pad.addSubview(content)
    content.translatesAutoresizingMaskIntoConstraints = false
    let i = Self.inset
    NSLayoutConstraint.activate([
      content.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: i), content.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -i),
      content.topAnchor.constraint(equalTo: pad.topAnchor, constant: i), content.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -i),
      pad.widthAnchor.constraint(equalToConstant: Self.width),
    ])
    w.contentView = pad
    w.center()
    return w
  }

  var renderOnly = false  // ACU_UI_RENDER: the window is never ordered front

  // Render only. The remembered-many PNG shows the clip inset (rows end short of the column by the scroller width), not the scroller itself: cacheDisplay skips it.
  func renderLegacyScroller(_ legacy: Bool) {
    rememberedScroll.scrollerStyle = legacy ? .legacy : .overlay
  }
  var onClose: (() -> Void)?  // apply the saved presence once the window is gone

  // Visible window is always .regular, so it has a Dock tile. Policy is set before orderFront or the tile does not attach.
  func show() {
    guard let w = window, !renderOnly else { return }
    if NSApp.activationPolicy() != .regular {
      NSApp.setActivationPolicy(.regular)
      acuLog("ui: window open, activation regular (Dock)")
    }
    NSApp.unhide(nil)
    if !w.isVisible { acuLog("ui: window shown") }
    w.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if !loggedWindowId { loggedWindowId = true; acuLog("ui: window id=\(w.windowNumber)") }
  }

  func windowWillClose(_ n: Notification) {
    acuLog("ui: window closed")
    // After the close finishes. Skip when the window was shown again, so a late apply cannot drop the Dock tile.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.window?.isVisible != true else { return }
      self.onClose?()
    }
  }

  func syncKeepAwake(_ on: Bool) { keepAwake.state = on ? .on : .off }

  func setDisplayInfo(_ s: String) { displayLabel.stringValue = s }

  func setState(_ s: ServerController.State) {
    // Window Start, menu Start Server and auto-start all publish .starting here. The selection at that moment is what start() just read, so Apply on Running means the popup differs from the running server.
    if s == .starting {
      committedCodec = selectedCodec()
      committedTransport = selectedTransport()
    }
    serverState = s
    if s != .running {
      snapshot = nil
      let idle = remembered.map { var m = $0; m.connected = false; return m }
      syncRemembered(idle)
    }
    if s == .starting || s == .running { hideNotice() }
    refreshApply()
    render()
  }

  func apply(_ s: Streamer.Snapshot) {
    snapshot = s
    applyingSnapshot = true
    requireCodeBox.state = s.requirePairingCode ? .on : .off
    applyingSnapshot = false
    syncRemembered(s.remembered)
    render()
    if serverState == .running, let code = s.pairingCode, code.count == 6, s.pairingEpoch != shownPairingEpoch {
      shownPairingEpoch = s.pairingEpoch
      show()
    } else if s.pairingCode == nil {
      shownPairingEpoch = -1
    }
  }

  // Inline notice under the status: permission (with System Settings / Relaunch) or a start failure.
  func showNotice(_ title: String, _ detail: String, settings: Bool, relaunch: Bool) {
    noticeTitle.stringValue = title
    noticeDetail.stringValue = detail
    noticeSettings.isHidden = !settings
    noticeRelaunch.isHidden = !relaunch
    notice.isHidden = false
    refit()
    show()
  }

  private func hideNotice() {
    guard !notice.isHidden else { return }
    notice.isHidden = true
    refit()
  }

  // Fitting size, top-left corner kept.
  private func refit() {
    guard let w = window, let c = w.contentView else { return }
    c.layoutSubtreeIfNeeded()
    let top = w.frame.maxY
    w.setContentSize(c.fittingSize)
    w.setFrameTopLeftPoint(NSPoint(x: w.frame.minX, y: top))
  }

  private func render() {
    guard Thread.isMainThread else { DispatchQueue.main.async { [self] in render() }; return }  // controller.onState arrives on a task thread; refit() lays out
    var detail: String?, stats: String?, build: String?
    switch serverState {
    case .stopped: stateLabel.stringValue = "Stopped"; dot.color = .systemGray; detail = "Press Start to run the server."
    case .starting: stateLabel.stringValue = "Starting…"; dot.color = .systemOrange; detail = "Preparing the shared screen…"
    case .stopping: stateLabel.stringValue = "Stopping…"; dot.color = .systemOrange; detail = "Stopping…"
    case .running:
      dot.color = .systemGreen
      if let s = snapshot, let c = s.client {
        stateLabel.stringValue = "Connected"
        detail = "\(c.host ?? "AcuLux Client") connected over \(linkDisplay(label: c.label, interface: "?"))"
        let rate = s.paused ? "Paused while the AcuLux Client window on the MacBook is hidden" : String(format: s.mbit < 100 ? "%d fps · %.1f Mbit/s" : "%d fps · %.0f Mbit/s", s.encFps, s.mbit)
        let codecName = c.codec.label.replacingOccurrences(of: "prores", with: "ProRes").replacingOccurrences(of: "hevc", with: "HEVC").replacingOccurrences(of: "422hq", with: "422 HQ")
        stats = "\(codecName) · \(rate) · \(s.udpActive ? "UDP" : "TCP")"
        build = c.build
      } else {
        stateLabel.stringValue = "Running"
        detail = "Waiting for AcuLux Client on the MacBook"
      }
    }
    let isStart = serverState == .stopped || serverState == .starting
    primary.title = isStart ? "Start" : "Stop"
    primary.isEnabled = serverState == .stopped || serverState == .running
    primary.keyEquivalent = isStart ? "\r" : ""  // Return never stops a running server
    window?.defaultButtonCell = isStart ? primary.cell as? NSButtonCell : nil
    detailLabel.stringValue = detail ?? ""; detailLabel.isHidden = detail == nil
    let open = serverState == .running && snapshot?.pairingCode?.count == 6
    if open, let s = snapshot, let code = s.pairingCode {
      let who = s.pairingClient ?? "A Mac"
      pairTitleLabel.stringValue = "\(who) wants to connect"
      pairCodeLabel.stringValue = Pairing.grouped(code)
      pairHintLabel.stringValue = "Type this code in AcuLux Client on \(who)."
      pairNewCodeLabel.isHidden = !s.pairingNewCode
    }
    pairingBlock.isHidden = !open
    statsLabel.stringValue = stats ?? ""; statsLabel.isHidden = stats == nil
    clientBuildText = build ?? ""
    clientHostText = snapshot?.client?.host
    buildLabel.stringValue = copiedFlash === buildLabel ? "Copied" : (clientHostText.map { "\($0): " } ?? "") + clientBuildText; buildLabel.isHidden = build == nil
    headerVersion.stringValue = copiedFlash === headerVersion ? "Copied" : headerVersionText
    let pairingMode = open ? (snapshot?.pairingNewCode == true ? "new" : "open") : "closed"
    let key = "\(serverState)|\(stats != nil)|\(build != nil)|\(pairingMode)|\(remembered.count)"
    if key != fitKey { fitKey = key; refit() }  // layout changes with the state, not with the per-second numbers
  }

  // Click on a version line: server (+ client) versions to the pasteboard, "Copied" in place for ~1 s.
  func copyVersions(pasteboard: Bool, from: ClickLabel?) {
    if pasteboard {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(versionsText(client: clientBuildText.isEmpty ? nil : clientBuildText), forType: .string)
      acuLog("ui: versions copied")
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.copiedFlash = nil; self?.render() }
    }
    copiedFlash = from
    render()
  }
  func clearCopied() { copiedFlash = nil; render() }
  func renderCopied(header: Bool) { copyVersions(pasteboard: false, from: header ? headerVersion : buildLabel) }
  func selfTestClickVersion() { headerVersion.onClick?() }

  static func screenText(size: String, fps: Int) -> String { "Shared screen: \(size.replacingOccurrences(of: "x", with: " × ")), \(fps) Hz" }

  // MARK: log

  private func setLogVisible(_ on: Bool, persist: Bool) {
    guard let w = window else { return }
    logSection.isHidden = !on
    logToggle.title = on ? "Hide Log" : "Show Log"
    if on { w.styleMask.insert(.resizable) } else { w.styleMask.remove(.resizable) }
    logTimer?.invalidate(); logTimer = nil
    if on {
      pullLog()
      let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.pullLog() }
      RunLoop.main.add(t, forMode: .common)
      logTimer = t
    }
    refit()
    if on { logView.scrollToEndOfDocument(nil) }
    if persist { actions.setShowLog(on) }
  }

  private static let logAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.labelColor]
  private static let clientAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]

  // New LogBuffer lines into the text view; follows the end only while it is scrolled to the bottom. Rebuilt when lines were dropped or the view holds too many.
  func pullLog() {
    let r = LogBuffer.shared.since(logNext)
    let rebuild = r.reset || logShown + r.lines.count > LogBuffer.shared.cap + 1000
    guard rebuild || !r.lines.isEmpty, let storage = logView.textStorage else { logNext = r.next; return }
    let all = rebuild ? LogBuffer.shared.since(0).lines : r.lines
    let atBottom = logScroll.documentVisibleRect.maxY >= logView.bounds.maxY - 8
    let text = NSMutableAttributedString()
    for l in all { text.append(NSAttributedString(string: l + "\n", attributes: l.hasPrefix("[client] ") ? Self.clientAttrs : Self.logAttrs)) }
    storage.beginEditing()
    if rebuild { storage.setAttributedString(text); logShown = all.count } else { storage.append(text); logShown += all.count }
    storage.endEditing()
    logNext = r.next
    if atBottom || rebuild { logView.scrollToEndOfDocument(nil) }
  }

  // MARK: self-test: the same controls the user clicks, driven through their actions (no mouse)

  var selfTestWindowId: Int { window?.windowNumber ?? 0 }
  var selfTestState: String {
    "\(stateLabel.stringValue) | button \(primary.title)\(primary.isEnabled ? "" : " (disabled)") | show in \(presencePopup.titleOfSelectedItem ?? "")"
      + (notice.isHidden ? "" : " | notice: \(noticeTitle.stringValue)")
  }
  func selfTestClickPrimary() { primary.performClick(nil) }
  func selfTestClickQuit() { quitButton.performClick(nil) }
  func selfTestClickLogToggle() { logToggle.performClick(nil) }
  var selfTestLogVisible: Bool { !logSection.isHidden }
  var selfTestLogText: String { logView.string }
  func selfTestClose() { window?.performClose(nil) }
  func selfTestSelectPresence(_ v: String) {
    guard let i = presences.firstIndex(where: { $0.0 == v }) else { return }
    presencePopup.selectItem(at: i)
    presenceChanged()
  }
  var selfTestPresence: String { presences[max(0, presencePopup.indexOfSelectedItem)].0 }

  func renderSetLog(_ on: Bool) { setLogVisible(on, persist: false) }

  // Offscreen PNG of the content view (no window on screen), for scripts/ui-render.sh.
  func renderPNG(_ path: String, dark: Bool) -> Bool {
    guard let w = window, let v = w.contentView else { return false }
    w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    refit()
    v.layoutSubtreeIfNeeded()
    guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return false }
    v.cacheDisplay(in: v.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
  }

  @objc private func toggleServer() { actions.toggleServer() }
  @objc private func cancelPairingPressed() { actions.cancelPairing() }
  @objc private func requireCodeChanged() {
    guard !applyingSnapshot else { return }
    actions.setRequirePairingCode(requireCodeBox.state == .on)
  }

  private func syncRemembered(_ rows: [Streamer.RememberedMac]) {
    let key = rows.map { "\($0.id)|\($0.name)|\($0.connected)|\($0.pairedAt?.timeIntervalSince1970 ?? -1)|\($0.lastSeen?.timeIntervalSince1970 ?? -1)" }.joined(separator: ";")
    guard key != rememberedKey else { return }
    rememberedKey = key
    remembered = rows
    rebuildRemembered()
  }

  private func rebuildRemembered() {
    for v in rememberedStack.arrangedSubviews { rememberedStack.removeArrangedSubview(v); v.removeFromSuperview() }
    let rows = remembered
    rememberedEmpty.isHidden = !rows.isEmpty
    rememberedScroll.isHidden = rows.isEmpty
    let rowH: CGFloat = 36
    let shown = min(rows.count, 5)
    rememberedHeight.constant = rows.isEmpty ? 0 : rowH * CGFloat(shown)
    for m in rows {
      let row = rememberedRow(m)
      rememberedStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: rememberedStack.widthAnchor).isActive = true
      row.heightAnchor.constraint(equalToConstant: rowH).isActive = true
    }
    refit()
  }

  private func rememberedCaption(_ m: Streamer.RememberedMac) -> String {
    if m.connected { return "Connected now" }
    if m.pairedAt == nil { return "Paired before this update" }
    let paired = m.pairedAt!.formatted(date: .abbreviated, time: .shortened)
    let seen = (m.lastSeen ?? m.pairedAt!).formatted(date: .abbreviated, time: .shortened)
    return "Paired \(paired) · last seen \(seen)"
  }

  private func rememberedRow(_ m: Streamer.RememberedMac) -> NSView {
    let dot = StatusDot()
    dot.color = m.connected ? .systemGreen : .tertiaryLabelColor
    let name = label(m.name, size: 13, weight: .semibold, wraps: false)
    let cap = label(rememberedCaption(m), size: 11, secondary: true, wraps: false)
    // The caption compresses. Forget does not, so a long caption truncates and the button stays on the row's trailing edge.
    let text = vstack([name, cap], spacing: 0)
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    for lab in [name, cap] {
      lab.lineBreakMode = .byTruncatingTail
      lab.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    let forget = NSButton(title: "Forget", target: self, action: #selector(forgetPressed(_:)))
    forget.controlSize = .small
    forget.setContentCompressionResistancePriority(.required, for: .horizontal)
    forget.identifier = NSUserInterfaceItemIdentifier(m.id)
    let row = edges([dot, text], [forget])
    row.setClippingResistancePriority(.defaultLow, for: .horizontal)
    row.setHuggingPriority(.defaultLow, for: .horizontal)
    return row
  }

  @objc private func forgetPressed(_ sender: NSButton) {
    guard let idStr = sender.identifier?.rawValue, let id = UUID(uuidString: idStr),
          let m = remembered.first(where: { $0.id == idStr }) else { return }
    let alert = NSAlert()
    alert.messageText = "Forget “\(m.name)”?"
    var info = requireCodeBox.state == .on
      ? "Next time it needs a code shown on this screen."
      : "It connects again without a code next time."
    if m.connected { info += " Its stream stops now." }
    alert.informativeText = info
    alert.addButton(withTitle: "Forget")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    actions.forgetClient(id)
    if serverState != .running {
      syncRemembered(remembered.filter { $0.id != idStr })
    }
  }
  private func selectedCodec() -> String { codecs[max(0, codecPopup.indexOfSelectedItem)].0 }
  private func selectedTransport() -> String { transports[max(0, transportPopup.indexOfSelectedItem)].0 }
  private func refreshApply() {
    let dirty = selectedCodec() != committedCodec || selectedTransport() != committedTransport
    applyButton.isEnabled = dirty && serverState == .running
  }
  @objc private func applyPressed() {
    let alert = NSAlert()
    alert.messageText = "Restart the server?"
    alert.informativeText = "Codec and transport take effect when the server restarts. The screen will go away for a moment and come back."
    alert.addButton(withTitle: "Restart")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    committedCodec = selectedCodec()
    committedTransport = selectedTransport()
    refreshApply()
    actions.restartToApply()
  }
  @objc private func codecChanged() { actions.setCodec(selectedCodec()); refreshApply() }
  @objc private func transportChanged() { actions.setTransport(selectedTransport()); refreshApply() }
  @objc private func presenceChanged() { actions.setPresence(presences[max(0, presencePopup.indexOfSelectedItem)].0) }
  @objc private func keepAwakeChanged() { actions.setKeepAwake(keepAwake.state == .on) }
  @objc private func openAtLoginChanged() { actions.setOpenAtLogin(openAtLoginBox.state == .on) }
  @objc private func logFilesChanged() { actions.setLogFiles(logFilesBox.state == .on) }
  @objc private func toggleLog() { setLogVisible(logSection.isHidden, persist: true) }
  @objc private func copyLog() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(LogBuffer.shared.since(0).lines.joined(separator: "\n") + "\n", forType: .string)
  }
  @objc private func clearLog() {
    LogBuffer.shared.clear()
    logView.string = ""
    logShown = 0
    logNext = LogBuffer.shared.since(0).next
  }
  @objc private func quitServer() { actions.quit() }
  @objc private func openSettings() { actions.openScreenRecordingSettings() }
  @objc private func relaunchApp() { actions.relaunch() }
  @objc private func showInFinder() {
    try? FileManager.default.createDirectory(atPath: uiLogDir, withIntermediateDirectories: true)
    NSWorkspace.shared.open(URL(fileURLWithPath: uiLogDir))
  }
}

extension NSBox {
  static func separator() -> NSBox { let b = NSBox(); b.boxType = .separator; return b }
}
