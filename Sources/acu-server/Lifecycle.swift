import AcuShared
import AppKit
import Darwin
import Foundation

// What starts and ends the app: one `ui: quit requested by <source>` line before teardown, and the launch context in the first lines.
var quitSourceLogged = false

func logQuitRequest(_ source: String) {
  guard !quitSourceLogged else { return }
  quitSourceLogged = true
  acuLog("ui: quit requested by \(source)")
}

// Quit Apple Event (Dock, Finder, logout, another app): sender pid of the current event, when AppKit still holds it.
func appleEventQuitSource() -> String {
  var s = "Apple Event quit (Dock, Finder, logout, other app)"
  if let ev = NSAppleEventManager.shared().currentAppleEvent {
    let spid = ev.attributeDescriptor(forKeyword: 0x7370_6964)?.int32Value ?? 0  // 'spid'
    s += spid > 0 ? " from pid \(spid) \(processName(pid_t(spid)))" : " sender pid unknown"
  } else { s += " (no current Apple Event)" }
  return s
}

func processName(_ pid: pid_t) -> String {
  var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
  let n = proc_pidpath(pid, &buf, UInt32(buf.count))
  return n > 0 ? URL(fileURLWithPath: String(cString: buf)).lastPathComponent : "?"
}

func logLaunchContext() {
  let ppid = getppid()
  let env = ProcessInfo.processInfo.environment
  let viaLS = ppid == 1 || env["__CFBundleIdentifier"] != nil
  acuLog("ui: launch parent pid \(ppid) (\(processName(ppid))), launched by LaunchServices: \(viaLS ? "yes" : "no") (ppid=1: \(ppid == 1), __CFBundleIdentifier=\(env["__CFBundleIdentifier"] ?? "-"), XPC_SERVICE_NAME=\(env["XPC_SERVICE_NAME"] ?? "-"))")
  let args = CommandLine.arguments.dropFirst().joined(separator: " ")
  let ud = UserDefaults.standard
  let saved = NSString(string: "~/Library/Saved Application State/\(Bundle.main.bundleIdentifier ?? "?").savedState").expandingTildeInPath
  acuLog("ui: launch restoration: args=[\(args)] NSQuitAlwaysKeepsWindows=\(ud.object(forKey: "NSQuitAlwaysKeepsWindows").map { "\($0)" } ?? "unset") NSDocumentRevisionsDebugMode=\(ud.object(forKey: "NSDocumentRevisionsDebugMode").map { "\($0)" } ?? "unset") savedStateDir=\(FileManager.default.fileExists(atPath: saved) ? "present" : "absent") windowRestoration=disabled (isRestorable=false, delegate refuses state)")
}

// One UI server. The fd stays open for the process lifetime; exit releases the flock.
// ACU_UI_SELFTEST and ACU_UI_RENDER skip it: they use another port and must be able to run beside the installed server.
let serverShowNotification = Notification.Name("dev.acu-lux.server.show")
var serverLockFD: Int32 = -1

func claimServerUIOrExit() {
  if uiSelfTestEnabled || selfTestEnv["ACU_UI_RENDER"] != nil { return }
  let dir = NSString(string: "~/tmp/acu-lux").expandingTildeInPath
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  let path = (dir as NSString).appendingPathComponent("server.lock")
  let fd = open(path, O_CREAT | O_RDWR, 0o644)
  if fd < 0 { acuLog("ui: server lock open failed (errno \(errno)), continuing"); return }
  if flock(fd, LOCK_EX | LOCK_NB) != 0 {
    acuLog("ui: another AcuLux Server holds ~/tmp/acu-lux/server.lock, asking it to show")
    DistributedNotificationCenter.default().postNotificationName(serverShowNotification, object: nil, userInfo: nil, deliverImmediately: true)
    close(fd)
    exit(0)
  }
  serverLockFD = fd
  acuLog("ui: server lock held (fd \(serverLockFD))")
}

// `open -n` started a second process while this one still held the lock; the new one then exited.
// Wait until this pid is gone, then `open` the bundle once.
func relaunchServerAndExit() {
  let pid = getpid()
  let quoted = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sh")
  p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; exec /usr/bin/open '\(quoted)'"]
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  do { try p.run(); acuLog("ui: relaunch waits for pid \(pid), then open") }
  catch { acuLog("ui: relaunch spawn failed: \(error)") }
  releaseAndExit("quit")
}
