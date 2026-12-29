import AcuShared
import AppKit

// No-argument client. Connection options apply on Start; stats overlay, Open at login and Use Universal Control apply in the caller.
enum ClientSettings {
  static let transportKey = "transport"
  static let modeKey = "displaySizeMode"
  static let widthKey = "displayWidth"
  static let heightKey = "displayHeight"
  static let statsKey = "statsOverlay"
  static let loginKey = "openAtLogin"
  static let hostKey = "serverHost"
  static let codecKey = "codec"
  static let hudCornerKey = "hudCorner"
  static let fullScreenOnLaunchKey = "fullScreenOnLaunch"  // next no-argument launch; toggling does not start or stop
  static let presenceKey = "presence"  // dock | menubar, the server's key and values; applies at once
  static let pasteKey = "remoteTextPaste"

  static func register() {
    UserDefaults.standard.register(defaults: [
      transportKey: "udp", modeKey: "5k", widthKey: 5120, heightKey: 2880, statsKey: false, loginKey: false,
      hostKey: "", codecKey: "auto", hudCornerKey: "topRight", fullScreenOnLaunchKey: false, presenceKey: "dock", pasteKey: false,
    ])
  }

  static func presence(_ raw: String?) -> String { raw == "menubar" ? "menubar" : "dock" }
  static func menuBarPresence() -> Bool { presence(UserDefaults.standard.string(forKey: presenceKey)) == "menubar" }

  // The saved Code field is gone. Called on a real launch, not from `ACU_UI_RENDER` (that path exits first).
  static func migratePairingV1() { UserDefaults.standard.removeObject(forKey: "authCode") }

  // 5k and 4k are pixel presets. match and custom are not.
  static func mode(_ raw: String?) -> String {
    switch raw {
    case "5k", "4k", "match", "custom": return raw!
    default: return "5k"
    }
  }

  static func presetPixels(_ mode: String) -> (Int, Int)? {
    switch mode {
    case "5k": return (5120, 2880)
    case "4k": return (3840, 2160)
    default: return nil
    }
  }

  static func corner(_ raw: String?) -> String {
    switch raw {
    case "topLeft", "topRight", "bottomLeft", "bottomRight": return raw!
    default: return "topRight"
    }
  }

  static let maxWidth = 7680
  static let maxHeight = 4320  // CGVirtualDisplay descriptor maxPixelsHigh; a taller mode cannot be applied

  // Even, clamped to 640...limit. An odd value steps to the nearest even inside the range.
  static func evenPixels(_ n: Int, limit: Int) -> Int {
    var v = min(limit, max(640, n))
    if v % 2 != 0 { v += v < limit ? 1 : -1 }
    return v
  }
}

struct ClientSettingsDraft: Equatable {
  var transportUdp: Bool
  var mode: String  // 5k | 4k | match | custom
  var width: Int
  var height: Int
  var stats: Bool
  var login: Bool
  var host: String
  var codec: String  // auto | hevc | prores
  var hudCorner: String
  var fullScreenOnLaunch: Bool
  var presence: String  // dock | menubar
  var remoteTextPaste: Bool
  static let standard = ClientSettingsDraft(transportUdp: true, mode: "5k", width: 5120, height: 2880, stats: false, login: false, host: "", codec: "auto", hudCorner: "topRight", fullScreenOnLaunch: false, presence: "dock", remoteTextPaste: false)

  // The fields a session is started with. Options that apply live or on the next launch do not trigger a restart.
  func sessionDiffers(from o: ClientSettingsDraft) -> Bool {
    transportUdp != o.transportUdp || mode != o.mode || width != o.width || height != o.height || host.trimmingCharacters(in: .whitespacesAndNewlines) != o.host.trimmingCharacters(in: .whitespacesAndNewlines) || codec != o.codec
  }

  static func saved() -> ClientSettingsDraft {
    let d = UserDefaults.standard
    let codec = d.string(forKey: ClientSettings.codecKey) ?? "auto"
    var mode = ClientSettings.mode(d.string(forKey: ClientSettings.modeKey))
    var width = ClientSettings.evenPixels(d.integer(forKey: ClientSettings.widthKey), limit: ClientSettings.maxWidth)
    var height = ClientSettings.evenPixels(d.integer(forKey: ClientSettings.heightKey), limit: ClientSettings.maxHeight)
    // The old custom-field default was 2560×1440, the point size of 5K, not a pixel size.
    if mode == "custom", width == 2560, height == 1440 {
      mode = "5k"
      width = 5120
      height = 2880
    }
    return ClientSettingsDraft(
      transportUdp: d.string(forKey: ClientSettings.transportKey) != "tcp",
      mode: mode,
      width: width,
      height: height,
      stats: d.bool(forKey: ClientSettings.statsKey),
      login: d.bool(forKey: ClientSettings.loginKey),
      host: d.string(forKey: ClientSettings.hostKey) ?? "",
      codec: codec == "hevc" || codec == "prores" ? codec : "auto",
      hudCorner: ClientSettings.corner(d.string(forKey: ClientSettings.hudCornerKey)),
      fullScreenOnLaunch: d.bool(forKey: ClientSettings.fullScreenOnLaunchKey),
      presence: ClientSettings.presence(d.string(forKey: ClientSettings.presenceKey)),
      remoteTextPaste: d.bool(forKey: ClientSettings.pasteKey))
  }

  func save() {
    let d = UserDefaults.standard
    d.set(transportUdp ? "udp" : "tcp", forKey: ClientSettings.transportKey)
    d.set(mode, forKey: ClientSettings.modeKey)
    d.set(width, forKey: ClientSettings.widthKey)
    d.set(height, forKey: ClientSettings.heightKey)
    d.set(stats, forKey: ClientSettings.statsKey)
    d.set(login, forKey: ClientSettings.loginKey)
    d.set(host.trimmingCharacters(in: .whitespacesAndNewlines), forKey: ClientSettings.hostKey)
    d.set(codec, forKey: ClientSettings.codecKey)
    d.set(hudCorner, forKey: ClientSettings.hudCornerKey)
    d.set(fullScreenOnLaunch, forKey: ClientSettings.fullScreenOnLaunchKey)
    d.set(presence, forKey: ClientSettings.presenceKey)
    d.set(remoteTextPaste, forKey: ClientSettings.pasteKey)
  }

  // Empty host is Bonjour. One colon and a numeric tail is host:port. Anything else, including IPv6, is the host on the default port.
  static func endpoint(_ raw: String) -> (host: String?, port: UInt16) {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return (nil, Acu.defaultPort) }
    if s.filter({ $0 == ":" }).count == 1, let i = s.lastIndex(of: ":") {
      let h = String(s[..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
      let tail = s[s.index(after: i)...]
      if !h.isEmpty, let p = UInt16(tail), p > 0 { return (h, p) }
    }
    return (s, Acu.defaultPort)
  }
}

// Shown instead of connecting on a no-argument launch, and again after Stop. Closing it while a stream is up does not quit (App is the delegate).
final class SettingsWindow: NSObject {
  let window: NSWindow
  var onStart: (() -> Void)?
  var onStop: (() -> Void)?
  var onRestart: (() -> Void)?
  var onStats: ((Bool) -> Void)?
  var onLogin: ((Bool) -> Void)?
  var onUseUniversalControl: ((Bool) -> Void)?
  var onCorner: ((String) -> Void)?
  var onPresence: ((String) -> Void)?
  var onCheckSetup: (() -> SetupReport)?
  var onSetupFix: ((SetupFix) -> Void)?
  private var setupSheet: SetupSheet?
  private let setupButton = NSButton(title: "Check Setup…", target: nil, action: nil)
  private let transportPopup = NSPopUpButton(), modePopup = NSPopUpButton(), codecPopup = NSPopUpButton(), cornerPopup = NSPopUpButton(), presencePopup = NSPopUpButton()
  private let widthField = NSTextField(string: ""), heightField = NSTextField(string: "")
  private let hostField = NSTextField(string: "")
  private let statsBox = NSButton(checkboxWithTitle: "Stats overlay", target: nil, action: nil)
  private let loginBox = NSButton(checkboxWithTitle: "Open at login", target: nil, action: nil)
  private let universalControlBox = NSButton(checkboxWithTitle: "Use Universal Control", target: nil, action: nil)
  private let pasteBox = NSButton(checkboxWithTitle: "Paste Hex dictation on the mini", target: nil, action: nil)
  var onRemoteTextPaste: ((Bool) -> Void)?
  private let fullScreenBox = NSButton(checkboxWithTitle: "Connect and go full screen on launch", target: nil, action: nil)
  private let startButton = NSButton(title: "Start", target: nil, action: nil)
  private let footerNote: NSTextField
  private let footerHelp: NSButton = {
    let b = NSButton()
    b.bezelStyle = .helpButton
    b.title = ""
    b.setContentHuggingPriority(.required, for: .horizontal)
    b.setContentHuggingPriority(.required, for: .vertical)
    b.setContentCompressionResistancePriority(.required, for: .horizontal)
    b.setContentCompressionResistancePriority(.required, for: .vertical)
    return b
  }()
  private static let helpText = "Server, codec, transport and display size apply on Start, or on Restart while the picture is up. Full screen on launch applies on the next launch. Stats, login, Universal Control, the overlay corner and Show in apply as you change them."
  enum Action { case start, stop, restart }
  private var live = false
  private var statusText = "Stopped"
  private var running: ClientSettingsDraft?  // the settings the live session started with; nil when it did not start from this window (flags)
  private(set) var action = Action.start
  private let transports = [("udp", "UDP"), ("tcp", "TCP")]
  private let codecs = [("auto", "Auto"), ("hevc", "HEVC"), ("prores", "ProRes")]
  private let modes = [("5k", "5K · 5120×2880"), ("4k", "4K · 3840×2160"), ("match", "Match this screen"), ("custom", "Custom")]
  private let corners = [("topRight", "Top right"), ("topLeft", "Top left"), ("bottomRight", "Bottom right"), ("bottomLeft", "Bottom left")]
  private let presences = [("dock", "Menu bar and Dock"), ("menubar", "Menu bar only")]

  // `draft` is what the window shows. The live window loads UserDefaults; the offscreen render passes `.standard` and does not read or write them.
  init(draft: ClientSettingsDraft) {
    let size = NSSize(width: 460, height: 540)
    window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "AcuLux Client"
    window.isReleasedWhenClosed = false
    footerNote = label("Stopped", size: 12, weight: .medium)
    super.init()
    transportPopup.addItems(withTitles: transports.map { $0.1 })
    codecPopup.addItems(withTitles: codecs.map { $0.1 })
    modePopup.addItems(withTitles: modes.map { $0.1 })
    cornerPopup.addItems(withTitles: corners.map { $0.1 })
    presencePopup.addItems(withTitles: presences.map { $0.1 })
    for p in [transportPopup, codecPopup, modePopup, cornerPopup, presencePopup] { p.widthAnchor.constraint(equalToConstant: 220).isActive = true; p.target = self }
    transportPopup.action = #selector(transportChanged)
    codecPopup.action = #selector(codecChanged)
    modePopup.action = #selector(modeChanged)
    cornerPopup.action = #selector(cornerChanged)
    presencePopup.action = #selector(presenceChanged)
    presencePopup.toolTip = "Menu bar only: no Dock icon, the menu bar item is the way in. Applies at once."
    modePopup.toolTip = "5K is the normal size and looks like 2560×1440. 4K looks like 1920×1080. Match uses the screen this window is on."
    cornerPopup.toolTip = "Where the stats overlay sits. Top right is the default."
    hostField.placeholderString = "Automatic"
    hostField.toolTip = "Empty finds the mini on the network. A name, or name:port, connects only there."
    codecPopup.toolTip = "Auto follows the link: Thunderbolt is ProRes, anything else is HEVC."
    hostField.font = .systemFont(ofSize: 13)
    hostField.widthAnchor.constraint(equalToConstant: 220).isActive = true
    hostField.target = self
    hostField.action = #selector(hostEdited)
    for f in [widthField, heightField] {
      f.alignment = .right
      f.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
      f.widthAnchor.constraint(equalToConstant: 72).isActive = true
      f.target = self
      f.action = #selector(pixelsEdited)
    }
    statsBox.target = self; statsBox.action = #selector(statsChanged)
    loginBox.target = self; loginBox.action = #selector(loginChanged)
    universalControlBox.target = self; universalControlBox.action = #selector(universalControlChanged)
    pasteBox.target = self; pasteBox.action = #selector(pasteChanged)
    fullScreenBox.target = self; fullScreenBox.action = #selector(fullScreenLaunchChanged)
    startButton.target = self; startButton.action = #selector(startPressed)
    startButton.bezelStyle = .push
    startButton.controlSize = .large
    startButton.keyEquivalent = "\r"
    startButton.bezelColor = .controlAccentColor
    startButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
    startButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    setupButton.target = self; setupButton.action = #selector(checkSetupPressed)
    setupButton.bezelStyle = .push
    setupButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    footerHelp.target = self
    footerHelp.action = #selector(footerHelpClicked)
    footerHelp.toolTip = Self.helpText
    apply(draft)

    let icon = NSImageView(image: NSApp.applicationIconImage)
    icon.widthAnchor.constraint(equalToConstant: 44).isActive = true
    icon.heightAnchor.constraint(equalToConstant: 44).isActive = true
    let titles = NSStackView(views: [
      label("AcuLux Client", size: 17, weight: .semibold),
      label("The Mac mini's screen, on this Mac.", size: 12, secondary: true),
    ])
    titles.orientation = .vertical
    titles.alignment = .leading
    titles.spacing = 1
    let header = NSStackView()
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 10
    header.setViews([icon, titles], in: .leading)
    header.setViews([setupButton], in: .trailing)

    let px = label("px", size: 12, secondary: true)
    let px2 = label("px", size: 12, secondary: true)
    let widthRow = NSStackView(views: [widthField, px])
    widthRow.orientation = .horizontal
    widthRow.spacing = 6
    let heightRow = NSStackView(views: [heightField, px2])
    heightRow.orientation = .horizontal
    heightRow.spacing = 6
    let empty = NSGridCell.emptyContentView
    let launchHelp = label("Skips this window at launch. Settings… in the menu bar brings it back.", size: 11, secondary: true)
    launchHelp.maximumNumberOfLines = 1
    launchHelp.lineBreakMode = .byClipping
    launchHelp.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    let ucHelp = label("Off sends keys through this window. On leaves them to Universal Control.", size: 11, secondary: true)
    ucHelp.maximumNumberOfLines = 1
    ucHelp.lineBreakMode = .byClipping
    ucHelp.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    let grid = NSGridView(views: [
      [label("Server:", size: 13), hostField],
      [label("Codec:", size: 13), codecPopup],
      [label("Transport:", size: 13), transportPopup],
      [label("Display size:", size: 13), modePopup],
      [empty, fullScreenBox],
      [launchHelp, empty],
      [label("Width:", size: 13), widthRow],
      [label("Height:", size: 13), heightRow],
      [label("Overlay:", size: 13), cornerPopup],
      [empty, statsBox],
      [empty, loginBox],
      [empty, universalControlBox],
      [ucHelp, empty],
      [empty, pasteBox],
      [label("Show in:", size: 13), presencePopup],
    ])
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.columnSpacing = 8
    grid.rowSpacing = 8
    grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: 5, length: 1))
    grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: 12, length: 1))
    grid.row(at: 5).topPadding = -2
    grid.row(at: 9).topPadding = 6
    grid.row(at: 12).topPadding = -2
    grid.row(at: 13).topPadding = 6

    // One line. The help button holds when each row applies. The version under it is this client only.
    footerNote.maximumNumberOfLines = 1
    footerNote.lineBreakMode = .byTruncatingTail
    footerNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    footerNote.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    let noteRow = NSStackView(views: [footerNote, footerHelp])
    noteRow.orientation = .horizontal
    noteRow.alignment = .centerY
    noteRow.spacing = 4
    noteRow.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    let footer = NSStackView()
    footer.orientation = .horizontal
    footer.alignment = .centerY
    footer.spacing = 8
    footer.setViews([noteRow], in: .leading)
    footer.setViews([startButton], in: .trailing)

    let versionLine = SettingsClickLabel(text: ClientStatusItem.buildText)
    versionLine.onClick = {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(ClientStatusItem.buildText, forType: .string)
    }
    versionLine.setContentHuggingPriority(.defaultLow, for: .horizontal)
    versionLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let stack = NSStackView(views: [header, grid, footer, versionLine])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    for v in [header, grid, footer, versionLine] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

    let pad = SettingsFill()
    pad.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -20),
      stack.topAnchor.constraint(equalTo: pad.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -16),
      pad.widthAnchor.constraint(equalToConstant: 460),
    ])
    window.contentView = pad
    refreshButton()
    fit()
  }

  func show(focus: Bool) {
    acuLog("ui: settings window shown (session \(live ? "live" : "stopped"))")
    refreshUniversalControl()
    fit()
    if focus { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) } else { window.orderFrontRegardless() }
  }

  // The state line and the primary button follow the session: Start when stopped, Stop when live, Restart when live and the draft differs from the running settings.
  func setSession(live: Bool, status: String) {
    self.live = live
    statusText = status
    refreshButton()
  }
  func setRunning(_ d: ClientSettingsDraft?) { running = d; refreshButton() }

  private func refreshButton() {
    let a: Action
    if !live { a = .start } else if let r = running, current().sessionDiffers(from: r) { a = .restart } else { a = .stop }
    action = a
    startButton.title = a == .start ? "Start" : a == .stop ? "Stop" : "Restart with new settings"
    startButton.isEnabled = true
    startButton.keyEquivalent = "\r"
    window.defaultButtonCell = startButton.cell as? NSButtonCell
    footerNote.stringValue = a == .restart ? "Changes not applied" : statusText
  }

  // The sheet asks for a fresh report on open, after a fix, when the app becomes active and on the 1 s tick.
  private func showCheckSetup() {
    guard setupSheet == nil, let report = onCheckSetup?() else { return }
    let sheet = SetupSheet(report: report)
    sheet.onDone = { [weak self] in self?.closeCheckSetup() }
    sheet.onFix = { [weak self] fix in self?.onSetupFix?(fix) }
    setupSheet = sheet
    acuLog("ui: check setup, \(report.verdict)")
    window.beginSheet(sheet.window)
  }
  func refreshCheckSetup() {
    guard let sheet = setupSheet, let report = onCheckSetup?() else { return }
    sheet.update(report)
  }
  // Also called before this window is ordered out: a sheet must not stay attached to a hidden window.
  func closeCheckSetup() {
    guard let sheet = setupSheet else { return }
    setupSheet = nil
    window.endSheet(sheet.window)
    sheet.window.orderOut(nil)
  }
  // The fix button's path to the setting: the same as ticking the checkbox.
  func turnOnRemoteTextPaste() {
    pasteBox.state = .on
    pasteChanged()
  }

  func setStats(_ on: Bool) { statsBox.state = on ? .on : .off }
  func setLogin(_ on: Bool) { loginBox.state = on ? .on : .off }
  func setPresence(_ v: String) { presencePopup.selectItem(at: presences.firstIndex { $0.0 == v } ?? 0) }

  // Coerces the pixel fields, writes UserDefaults, returns the values Start should use.
  func draft() -> ClientSettingsDraft {
    let d = current()
    widthField.stringValue = "\(d.width)"
    heightField.stringValue = "\(d.height)"
    d.save()
    refreshButton()
    return d
  }

  private func current() -> ClientSettingsDraft {
    let mode = modes[max(0, modePopup.indexOfSelectedItem)].0
    let preset = ClientSettings.presetPixels(mode)
    return ClientSettingsDraft(
      transportUdp: transports[max(0, transportPopup.indexOfSelectedItem)].0 == "udp",
      mode: mode,
      width: preset?.0 ?? ClientSettings.evenPixels(Int(widthField.stringValue) ?? 5120, limit: ClientSettings.maxWidth),
      height: preset?.1 ?? ClientSettings.evenPixels(Int(heightField.stringValue) ?? 2880, limit: ClientSettings.maxHeight),
      stats: statsBox.state == .on,
      login: loginBox.state == .on,
      host: hostField.stringValue,
      codec: codecs[max(0, codecPopup.indexOfSelectedItem)].0,
      hudCorner: corners[max(0, cornerPopup.indexOfSelectedItem)].0,
      fullScreenOnLaunch: fullScreenBox.state == .on,
      presence: presences[max(0, presencePopup.indexOfSelectedItem)].0,
      remoteTextPaste: pasteBox.state == .on)
  }

  func renderPNG(_ path: String, dark: Bool) -> Bool {
    guard let content = window.contentView, let frame = content.superview else { return false }
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    fit()
    content.layoutSubtreeIfNeeded()
    guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return false }
    frame.cacheDisplay(in: frame.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
  }

  private func apply(_ d: ClientSettingsDraft) {
    transportPopup.selectItem(at: d.transportUdp ? 0 : 1)
    codecPopup.selectItem(at: codecs.firstIndex { $0.0 == d.codec } ?? 0)
    modePopup.selectItem(at: modes.firstIndex { $0.0 == d.mode } ?? 0)
    cornerPopup.selectItem(at: corners.firstIndex { $0.0 == d.hudCorner } ?? 0)
    presencePopup.selectItem(at: presences.firstIndex { $0.0 == d.presence } ?? 0)
    hostField.stringValue = d.host
    widthField.stringValue = "\(d.width)"
    heightField.stringValue = "\(d.height)"
    statsBox.state = d.stats ? .on : .off
    loginBox.state = d.login ? .on : .off
    fullScreenBox.state = d.fullScreenOnLaunch ? .on : .off
    pasteBox.state = d.remoteTextPaste ? .on : .off
    refreshUniversalControl()
    syncFields()
  }

  // The checkbox is the system state, read fresh; nothing stored decides it.
  private func refreshUniversalControl() {
    universalControlBox.state = UniversalControl.liveEnabled() ? .on : .off
  }

  private func syncFields() {
    let mode = modes[max(0, modePopup.indexOfSelectedItem)].0
    let custom = mode == "custom"
    widthField.isEnabled = custom
    heightField.isEnabled = custom
    if let p = ClientSettings.presetPixels(mode) {
      widthField.stringValue = "\(p.0)"
      heightField.stringValue = "\(p.1)"
    }
  }

  private func fit() {
    guard let c = window.contentView else { return }
    c.layoutSubtreeIfNeeded()
    let top = window.frame.maxY
    window.setContentSize(c.fittingSize)
    if window.frame.origin == .zero { window.center() } else { window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top)) }
  }

  @objc private func transportChanged() { _ = draft() }
  @objc private func codecChanged() { _ = draft() }
  @objc private func hostEdited() { _ = draft() }
  @objc private func modeChanged() { syncFields(); _ = draft() }
  @objc private func cornerChanged() { let c = draft().hudCorner; onCorner?(c) }
  @objc private func presenceChanged() { let p = draft().presence; onPresence?(p) }
  @objc private func pixelsEdited() { _ = draft() }
  @objc private func statsChanged() { _ = draft(); onStats?(statsBox.state == .on) }
  @objc private func loginChanged() { _ = draft(); onLogin?(loginBox.state == .on) }
  @objc private func universalControlChanged() { _ = draft(); onUseUniversalControl?(universalControlBox.state == .on) }
  @objc private func pasteChanged() { onRemoteTextPaste?(draft().remoteTextPaste) }
  @objc private func fullScreenLaunchChanged() { _ = draft() }
  @objc private func startPressed() {
    switch action {
    case .start: acuLog("ui: settings start"); onStart?()
    case .stop: acuLog("ui: settings stop"); onStop?()
    case .restart: acuLog("ui: settings restart"); onRestart?()
    }
  }
  @objc private func footerHelpClicked() {}
  @objc private func checkSetupPressed() { showCheckSetup() }
}

private final class SettingsFill: NSView {
  override func draw(_ r: NSRect) { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
}

// Click copies the string. The server's ClickLabel stays in ServerWindow.swift.
private final class SettingsClickLabel: NSTextField {
  var onClick: (() -> Void)?
  convenience init(text: String) {
    self.init(labelWithString: text)
    font = .systemFont(ofSize: 11)
    textColor = .secondaryLabelColor
    toolTip = "Click to copy"
    maximumNumberOfLines = 1
    lineBreakMode = .byClipping
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
  override func mouseDown(with e: NSEvent) { onClick?() }
}

private func label(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, secondary: Bool = false) -> NSTextField {
  let t = NSTextField(labelWithString: s)
  t.font = .systemFont(ofSize: size, weight: weight)
  if secondary { t.textColor = .secondaryLabelColor }
  return t
}

// ACU_UI_RENDER: the settings window stopped (defaults, and with full screen on launch checked), and live: unchanged (Stop) and with a changed draft (Restart), light and dark.
// Does not read or write UserDefaults, does not connect.
func renderSettingsWindow(dir: String) {
  var on = ClientSettingsDraft.standard
  on.fullScreenOnLaunch = true
  var pasteOn = ClientSettingsDraft.standard
  pasteOn.remoteTextPaste = true
  var changed = ClientSettingsDraft.standard
  changed.codec = "hevc"
  changed.host = "mini"
  var states: [(ClientSettingsDraft, String, Bool, ClientSettingsDraft?)] = [(.standard, "client-settings", false, nil), (on, "client-settings-fullscreen-on", false, nil)]
  states.append((pasteOn, "client-settings-paste-on", false, nil))
  states.append((.standard, "client-settings-live", true, .standard))
  states.append((changed, "client-settings-live-changed", true, .standard))
  for (draft, name, live, running) in states {
    let w = SettingsWindow(draft: draft)
    if live { w.setRunning(running); w.setSession(live: true, status: "Connected to mini") }
    for dark in [false, true] {
      let path = "\(dir)/\(name)-\(dark ? "dark" : "light").png"
      print("\(w.renderPNG(path, dark: dark) ? "wrote" : "FAILED") \(path)")
    }
  }
}
