import AcuShared
import AppKit
import CoreGraphics
import Foundation

// Scripted run of the server window, `ACU_UI_SELFTEST=1` on a UI launch. Drives the same controls the user clicks (performClick, popup
// selection), never the mouse. Lines go to acuLog and, when ACU_UI_SELFTEST_LOG is set, to that file (scripts/ui-smoke.sh polls it).
let selfTestEnv = ProcessInfo.processInfo.environment
let uiSelfTestEnabled = selfTestEnv["ACU_UI_SELFTEST"] == "1"
let uiSelfTestPort = UInt16(selfTestEnv["ACU_UI_SELFTEST_PORT"] ?? "") ?? 47900
let uiSelfTestBonjourType = "_acu-lux-test._tcp"

@MainActor final class UiSelfTest {
  private let window: ServerWindow
  private let controller: ServerController
  private var failed = false
  private let holdNs = UInt64(Int(selfTestEnv["ACU_UI_SELFTEST_HOLD_MS"] ?? "") ?? 0) * 1_000_000
  private let logPath = selfTestEnv["ACU_UI_SELFTEST_LOG"]

  init(window: ServerWindow, controller: ServerController) {
    self.window = window; self.controller = controller
  }

  private func say(_ s: String) {
    acuLog("selftest: \(s)")
    guard let logPath, let data = "selftest: \(s)\n".data(using: .utf8) else { return }
    if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(data); try? h.close() } else { FileManager.default.createFile(atPath: logPath, contents: data) }
  }

  private func ms(_ t: Date) -> Int { Int(Date().timeIntervalSince(t) * 1000) }

  private func step(_ name: String, timeout: Double = 5, _ cond: () -> String?, after action: (() -> Void)? = nil) async {
    let t = Date()
    action?()
    var why = cond()
    while why != nil && Date().timeIntervalSince(t) < timeout {
      try? await Task.sleep(nanoseconds: 50_000_000)
      why = cond()
    }
    if let why { failed = true; say("\(name) FAIL (\(why), \(ms(t)) ms)") } else { say("\(name) ok (\(ms(t)) ms)") }
  }

  private func virtualDisplaysOnline() -> Int {
    var n: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &n)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
    CGGetOnlineDisplayList(n, &ids, &n)
    // only this process's display (serial & 0xFFFFF == pid, ServerController): another server's or an orphan must not fail "display gone"
    return ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) == 0x3456 && CGDisplayModelNumber($0) == 0x1234 && pid_t(CGDisplaySerialNumber($0) & 0xFFFFF) == getpid() }.count
  }

  private func startServer(_ n: Int) async {
    await step(n == 1 ? "auto-start on launch -> running" : "start \(n) -> running", timeout: 20, {
      if self.window.selfTestState.contains("notice:") { return "start blocked, notice shown: \(self.window.selfTestState)" }
      return self.controller.state == .running ? nil : "state \(self.controller.state), window: \(self.window.selfTestState)"
    }, after: { if n > 1 { self.window.selfTestClickPrimary() } })  // start 1 is the launch auto-start
    await step("running state shown (button Stop, display online)", { self.window.selfTestState.contains("button Stop") && self.virtualDisplaysOnline() >= 1 ? nil : "window: \(self.window.selfTestState), virtual displays \(self.virtualDisplaysOnline())" })
    say("window: \(window.selfTestState)")
    if n == 1 { say("hold running"); try? await Task.sleep(nanoseconds: holdNs) }
  }

  private func stopServer(_ n: Int) async {
    await step("stop \(n) -> stopped, virtual display gone", timeout: 10, {
      self.controller.state == .stopped && self.virtualDisplaysOnline() == 0 ? nil : "state \(self.controller.state), virtual displays \(self.virtualDisplaysOnline())"
    }, after: { self.window.selfTestClickPrimary() })
    await step("stopped state shown (button Start)", { self.window.selfTestState.contains("Stopped | button Start") ? nil : "window: \(self.window.selfTestState)" })
    say("window: \(window.selfTestState)")
    if n == 1 { say("hold stopped"); try? await Task.sleep(nanoseconds: holdNs) }
  }

  func run() async {
    say("begin (port \(uiSelfTestPort), bonjour \(uiSelfTestBonjourType))")
    await step("window visible", { self.window.selfTestWindowId > 0 && NSApp.windows.contains { $0.isVisible } ? nil : "no visible window" })
    say("window id=\(window.selfTestWindowId)")
    let origPresence = window.selfTestPresence
    await startServer(1)
    await stopServer(1)
    await startServer(2)
    await stopServer(2)
    let logWas = window.selfTestLogVisible
    await step("Show/Hide Log toggles the log", { self.window.selfTestLogVisible != logWas ? nil : "visibility unchanged (\(logWas))" }, after: { self.window.selfTestClickLogToggle() })
    if window.selfTestLogVisible {
      await step("log shows the self-test lines", { self.window.selfTestLogText.contains("selftest: begin") ? nil : "no \"selftest: begin\" in the log view" })
    }
    await step("log toggle restores the setting", { self.window.selfTestLogVisible == logWas ? nil : "visibility \(self.window.selfTestLogVisible)" }, after: { self.window.selfTestClickLogToggle() })
    await step("click on the version line copies the server version", {
      NSPasteboard.general.string(forType: .string) == versionsText(client: nil) ? nil : "pasteboard: \(NSPasteboard.general.string(forType: .string) ?? "nil")"
    }, after: { self.window.selfTestClickVersion() })
    await step("show in Menu bar only, window open -> stays regular", { NSApp.activationPolicy() == .regular ? nil : "policy \(NSApp.activationPolicy().rawValue)" }, after: { self.window.selfTestSelectPresence("menubar") })
    await step("window closed, Menu bar only -> accessory", { NSApp.activationPolicy() == .accessory ? nil : "policy \(NSApp.activationPolicy().rawValue)" }, after: { self.window.selfTestClose() })
    await step("show in Dock -> regular", { NSApp.activationPolicy() == .regular ? nil : "policy \(NSApp.activationPolicy().rawValue)" }, after: { self.window.selfTestSelectPresence("dock") })
    if origPresence != "dock" { window.selfTestSelectPresence(origPresence); say("settings restored (presence \(origPresence))") }
    else { say("settings restored (presence unchanged)") }
    say("quit through the Quit Server handler")
    say("RESULT \(failed ? "FAIL" : "PASS")")
    window.selfTestClickQuit()
  }
}

// ACU_UI_RENDER=<dir> on a no-argument launch: every window state to <dir>/<state>-<light|dark>.png, offscreen; the window is never ordered front and nothing is persisted.
@MainActor func renderWindowStates(_ win: ServerWindow, dir: String) {
  win.renderOnly = true
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  func shoot(_ state: String) {
    for dark in [false, true] {
      let p = "\(dir)/\(state)-\(dark ? "dark" : "light").png"
      print("\(win.renderPNG(p, dark: dark) ? "wrote" : "FAILED") \(p)")
    }
  }
  let info = Streamer.ClientInfo(endpoint: "169.254.10.2:51234", interface: "bridge0", label: "thunderbolt", codec: .prores4444, reason: "thunderbolt link", build: "AcuLux 0.2.0 (build 106) · a7baf2a", host: "macbook")
  let snap = Streamer.Snapshot(client: info, width: 5120, height: 2880, encFps: 58, mbit: 4600, encMs: 15, paused: false, udpActive: true)
  let idle = Streamer.Snapshot(client: nil, width: 5120, height: 2880, encFps: 0, mbit: 0, encMs: 0, paused: false, udpActive: false)
  var paired = DateComponents(); paired.year = 2026; paired.month = 11; paired.day = 1; paired.hour = 9; paired.minute = 41
  var seen = DateComponents(); seen.year = 2026; seen.month = 11; seen.day = 9; seen.hour = 18; seen.minute = 5
  let pairedAt = Calendar.current.date(from: paired) ?? Date(timeIntervalSince1970: 1_762_000_000)
  let lastSeen = Calendar.current.date(from: seen) ?? Date(timeIntervalSince1970: 1_762_700_000)
  let rows = [
    Streamer.RememberedMac(id: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE", name: "macbook", connected: true, pairedAt: pairedAt, lastSeen: lastSeen),
    Streamer.RememberedMac(id: "BBBBBBBB-BBBB-CCCC-DDDD-EEEEEEEEEEEE", name: "macbook", connected: false, pairedAt: pairedAt, lastSeen: lastSeen),
    Streamer.RememberedMac(id: "CCCCCCCC-BBBB-CCCC-DDDD-EEEEEEEEEEEE", name: "Unknown Mac", connected: false, pairedAt: nil, lastSeen: nil),
  ]
  win.setState(.stopped)
  shoot("stopped")
  win.setState(.running)
  shoot("waiting")
  win.apply(idle)
  shoot("settings-code-off")
  var codeOn = idle
  codeOn.requirePairingCode = true
  win.apply(codeOn)
  shoot("settings-code-on")
  var remembered = idle
  remembered.remembered = rows
  win.apply(remembered)
  shoot("remembered")
  win.renderLegacyScroller(true)
  var manyRows: [Streamer.RememberedMac] = []
  for i in 0..<7 {
    let id = String(format: "%08X-BBBB-CCCC-DDDD-EEEEEEEEEEEE", i + 1)
    let unknown = i == 6
    manyRows.append(Streamer.RememberedMac(id: id, name: i == 0 ? "macbook" : "mac-\(i)", connected: i == 0, pairedAt: unknown ? nil : pairedAt, lastSeen: unknown ? nil : lastSeen))
  }
  var many = idle
  many.remembered = manyRows
  win.apply(many)
  shoot("remembered-many")
  win.renderLegacyScroller(false)
  win.apply(idle)
  shoot("remembered-empty")
  var open = idle
  open.pairingCode = "123456"
  open.pairingClient = "macbook"
  open.pairingEpoch = 1
  win.apply(open)
  shoot("pairing-open")
  open.pairingNewCode = true
  open.pairingEpoch = 2
  win.apply(open)
  shoot("pairing-new-code")
  win.apply(snap)
  shoot("connected")
  win.renderCopied(header: false)
  shoot("copied-build")
  win.renderCopied(header: true)
  shoot("copied-header")
  win.clearCopied()
  win.setState(.stopped)
  win.showNotice("Allow screen recording", "Turn on AcuLux Server under Screen & System Audio Recording, then press Start.", settings: true, relaunch: false)
  shoot("permission")
  win.setState(.running)  // hides the notice
  win.apply(snap)
  for i in 1...30 {
    let t = String(format: "12:00:%02d", i)
    LogBuffer.shared.append(i % 4 == 0 ? "[client] \(t) client: decoded 58 fps, queue 1, last frame 17 ms" : "\(t) enc: 58 fps, 4600 Mbit/s, encode 15 ms max 21 ms, in flight 2, sent 58")
  }
  win.renderSetLog(true)
  shoot("log")
}
