import AcuShared
import AppKit

// Menu bar status item of the server. Main thread only; Streamer publishes a snapshot per second (Streamer.onSnapshot).
final class StatusUI: NSObject, NSApplicationDelegate {
  private var item: NSStatusItem?
  private let clientRow = NSMenuItem(), codecRow = NSMenuItem(), encodingRow = NSMenuItem(), displayRow = NSMenuItem()
  private let codeRow = NSMenuItem()
  private var serverRunning = false
  private var last: Streamer.Snapshot?
  private var loggedFirstClient = false
  private let display: () -> String
  private let keepAwakeRow = NSMenuItem()
  private let setKeepAwake: (Bool) -> Void  // hops to the streamer queue
  var openWindow: (() -> Void)?  // set before app.run() on a no-argument launch
  var showOnLaunch = true  // false when saved presence is menu bar only
  var onLaunched: (() -> Void)?  // UI launch: runs once after the status item is installed
  var toggleServer: (() -> Void)?  // same launch: Start Server / Stop Server item
  private let serverRow = NSMenuItem()

  init(display: @escaping () -> String, keepAwake: Bool, setKeepAwake: @escaping (Bool) -> Void) {
    self.display = display; self.setKeepAwake = setKeepAwake
    keepAwakeRow.state = keepAwake ? .on : .off
  }

  func applicationWillFinishLaunching(_ n: Notification) {
    logLaunchContext()
    acuLog("ui: launch notification userInfo=\(n.userInfo ?? [:])")
    guard openWindow != nil else { return }
    // AppKit suspends distributed notifications while the app is not active. Menu-bar-only must still receive this.
    DistributedNotificationCenter.default().addObserver(self, selector: #selector(showFromPeer), name: serverShowNotification, object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationDidFinishLaunching(_ n: Notification) {
    let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    menu.autoenablesItems = false  // serverRow is disabled while Starting / Stopping
    codeRow.isEnabled = false
    codeRow.isHidden = true
    menu.addItem(codeRow)
    for r in [clientRow, codecRow, encodingRow, displayRow] { r.isEnabled = false; menu.addItem(r) }
    if toggleServer != nil { serverRow.title = "Start Server"; serverRow.action = #selector(toggle); serverRow.target = self; menu.addItem(serverRow) }
    if openWindow != nil { menu.addItem(withTitle: "Open AcuLux Server…", action: #selector(showWindow), keyEquivalent: "").target = self }
    menu.addItem(.separator())
    keepAwakeRow.title = "Keep display awake"; keepAwakeRow.action = #selector(toggleKeepAwake); keepAwakeRow.target = self
    menu.addItem(keepAwakeRow)
    // One versions row, directly above Quit. Gray text, click copies. No second version line and no Copy Versions item.
    let versions = NSMenuItem()
    let versionText = acuBuildInfo(app: "AcuLux Server").displayString
    versions.attributedTitle = NSAttributedString(string: versionText, attributes: [
      .foregroundColor: NSColor.secondaryLabelColor,
      .font: NSFont.menuFont(ofSize: 0),
    ])
    versions.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy versions")
    versions.isEnabled = true
    versions.action = #selector(copyVersions)
    versions.target = self
    versions.toolTip = "Click to copy versions"
    menu.addItem(versions)
    menu.addItem(withTitle: "Quit AcuLux Server", action: #selector(quit), keyEquivalent: "q").target = self
    it.menu = menu
    item = it
    refresh()
    acuLog("status item installed (menu bar, symbol \(symbolName(connected: false)))")
    if showOnLaunch { openWindow?() } else { acuLog("ui: menu bar only, window stays closed") }
    onLaunched?()
  }

  // The status menu is still tracking. A show from this call is discarded when the menu closes, so the window never becomes the Dock tile.
  @objc private func showWindow() { DispatchQueue.main.async { self.openWindow?() } }
  @objc private func showFromPeer() {
    acuLog("ui: another launch asked this server to show")
    DispatchQueue.main.async { self.openWindow?() }
  }
  @objc func showAbout(_ sender: Any?) {
    let b = acuBuildInfo(app: "AcuLux Server")
    NSApp.orderFrontStandardAboutPanel(options: [
      .applicationName: b.appName,
      .applicationVersion: b.marketingVersion,
      .version: acuAboutVersionLine(buildNumber: b.buildNumber, gitRevision: b.gitRevision),
    ])
  }

  @objc private func copyVersions() {
    let text = versionsText(client: last?.client?.build)
    // After the status-item menu closes. A write during menu tracking is discarded when the menu ends.
    DispatchQueue.main.async {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      acuLog("ui: versions copied")
    }
  }
  @objc private func toggle() { toggleServer?() }

  func setServerState(_ s: ServerController.State) {
    serverRow.title = s == .running || s == .stopping ? "Stop Server" : "Start Server"
    serverRow.isEnabled = s == .stopped || s == .running
    serverRunning = s == .running
    if s != .running { last = nil; loggedFirstClient = false }
    refresh()
  }

  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool { acuLog("ui: reopen event (hasVisibleWindows=\(hasVisibleWindows))"); openWindow?(); return true }

  func setKeepAwakeState(_ on: Bool) { keepAwakeRow.state = on ? .on : .off }

  @objc private func toggleKeepAwake() {
    let on = keepAwakeRow.state != .on
    keepAwakeRow.state = on ? .on : .off
    setKeepAwake(on)
  }

  @objc func quit() { logQuitRequest("status menu"); releaseAndExit("quit") }
  @objc func quitFromAppMenu() { logQuitRequest("app menu / Cmd-Q"); releaseAndExit("quit") }

  // Dock, Finder, logout, another app. .terminateNow would exit on this turn, before the wake wait.
  // A quit that releaseAndExit already started gets no reply: that path calls exit(0) when terminate finishes.
  func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
    logQuitRequest(appleEventQuitSource())
    if serverExitStarted {
      if !serverExitDuplicateLogged {
        serverExitDuplicateLogged = true
        acuLog("release: already shutting down, ignoring quit")
      }
      return .terminateLater
    }
    serverExitStarted = true
    Task { @MainActor in
      await controller.terminate(reason: "quit")
      NSApp.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool { false }
  func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { false }

  func apply(_ s: Streamer.Snapshot) {
    last = s
    if s.client != nil, !loggedFirstClient {
      loggedFirstClient = true
      acuLog("status: first client snapshot: \(text(s).joined(separator: "; "))")
    }
    refresh()
  }

  private func symbolName(connected: Bool) -> String {
    for n in connected ? ["play.display", "display"] : ["display"] where NSImage(systemSymbolName: n, accessibilityDescription: nil) != nil { return n }
    return "display"
  }

  private func text(_ s: Streamer.Snapshot) -> [String] {
    let roster = s.clients.isEmpty ? (s.client.map { [$0] } ?? []) : s.clients
    let client: String
    if roster.count > 1 {
      client = "Clients: " + roster.map { $0.host ?? $0.endpoint }.joined(separator: ", ")
    } else {
      client = roster.first.map { "Client: \($0.endpoint) via \(linkDisplay(label: $0.label, interface: $0.interface))" } ?? "Client: none"
    }
    let codec = roster.first.map { "Codec: \($0.codec.label) (\($0.reason))" } ?? "Codec: -"
    return [client, codec, s.paused ? "Encoding: paused (client window hidden)" : String(format: "Encoding: %d fps, %.1f Mbit/s", s.encFps, s.mbit), "Screen: \(s.width) × \(s.height) px"]
  }

  private func refresh() {
    let connected = last?.client != nil || !(last?.clients.isEmpty ?? true)
    let img = NSImage(systemSymbolName: symbolName(connected: connected), accessibilityDescription: "AcuLux Server")
    img?.isTemplate = true
    item?.button?.image = img
    let t = last.map(text) ?? ["Client: none", "Codec: -", "Encoding: 0 fps, 0.0 Mbit/s", "Virtual display: \(display()) px"]
    for (row, s) in zip([clientRow, codecRow, encodingRow, displayRow], t) { row.title = s }
    if serverRunning, let code = last?.pairingCode, code.count == 6 {
      let who = last?.pairingClient ?? "a Mac"
      codeRow.title = "Pairing code \(Pairing.grouped(code)) for \(who)"
      codeRow.isHidden = false
    } else {
      codeRow.isHidden = true
    }
  }
}
