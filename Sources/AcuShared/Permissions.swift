import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// The app side of a permission check (`--permissions`). The caller starts the app through `open`: a binary run
// straight from a terminal is judged by the terminal's grants, not the app's. Call first in main: it always exits, before
// any log sink, window, display, listener or login item. The installed app says it knows this through the Info.plist key
// `AcuPermissionsCheck`; the script does not start an app without it (an older server takes unknown flags and starts).
//   --permissions check                          print `name=granted|partial|missing` and `done`, reads only
//   --permissions request <name> <seconds>       raise the system prompt, open the pane, wait, print that name's line
public enum PermissionCheck {
  private static let screenRecording = "screen-recording", accessibility = "accessibility"

  public static func runIfAsked(server: Bool) {
    let a = Array(CommandLine.arguments.dropFirst())
    guard a.first == "--permissions" else { return }
    let names = server ? [screenRecording, accessibility] : [accessibility]
    if a.count == 2, a[1] == "check" {
      for name in names { print("\(name)=\(state(name))") }
      print("done")
      exit(0)
    }
    if a.count == 4, a[1] == "request", names.contains(a[2]), let seconds = Double(a[3]) {
      print("\(a[2])=\(request(a[2], wait: seconds))")
      print("done")
      exit(0)
    }
    fputs("usage: --permissions check | request \(names.joined(separator: "|")) <seconds>\n", stderr)
    exit(2)
  }

  // `partial`: some access, not all that acu-lux needs. On macOS 27.3 `AXIsProcessTrusted` is also true when the app is
  // allowed to use single applications only, so the all-applications target and event posting are asked separately.
  private static func state(_ name: String) -> String {
    if name == screenRecording { return CGPreflightScreenCaptureAccess() ? "granted" : "missing" }
    let all = trustedForAllApplications(prompt: false), post = CGPreflightPostEventAccess()
    if all && post { return "granted" }
    return all || post || AXIsProcessTrusted() ? "partial" : "missing"
  }

  private static func trustedForAllApplications(prompt: Bool) -> Bool {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt,
                                   kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications] as CFDictionary)
  }

  private static func request(_ name: String, wait seconds: Double) -> String {
    let pane: String
    if name == screenRecording {
      _ = CGRequestScreenCaptureAccess()
      pane = "Privacy_ScreenCapture"
    } else {
      if trustedForAllApplications(prompt: false) { _ = CGRequestPostEventAccess() } else { _ = trustedForAllApplications(prompt: true) }
      pane = "Privacy_Accessibility"
    }
    // The pane is opened too: macOS does not show a prompt again after an earlier answer.
    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    // Screen Recording stays "missing" inside a process that already read it, so each re-check is a new one.
    let end = Date().addingTimeInterval(seconds)
    var now = fresh(name)
    while now != "granted" && Date() < end {
      Thread.sleep(forTimeInterval: 2)
      now = fresh(name)
    }
    return now
  }

  // `check` in a child of this process: macOS holds the app responsible for it, so it reads the app's grants.
  private static func fresh(_ name: String) -> String {
    let p = Process(), out = Pipe()
    p.executableURL = Bundle.main.executableURL
    p.arguments = ["--permissions", "check"]
    p.standardOutput = out
    do { try p.run() } catch { return "unknown" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first { $0.hasPrefix("\(name)=") }
    return line.map { String($0.dropFirst(name.count + 1)) } ?? "unknown"
  }
}
