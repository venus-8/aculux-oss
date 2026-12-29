import AcuShared
import Foundation
import os

// server.log and client.log on the mini; the previous run's files are kept as *.prev.log.
final class LogFiles {
  private let lock = NSLock()
  private let server: FileHandle?, client: FileHandle?
  let dir: String

  init(dir: String) {
    self.dir = dir
    let fm = FileManager.default
    try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func open(_ name: String) -> FileHandle? {
      let p = "\(dir)/\(name).log", prev = "\(dir)/\(name).prev.log"
      if fm.fileExists(atPath: p) { try? fm.removeItem(atPath: prev); try? fm.moveItem(atPath: p, toPath: prev) }
      fm.createFile(atPath: p, contents: nil)
      return FileHandle(forWritingAtPath: p)
    }
    server = open("server"); client = open("client")
  }

  private func append(_ h: FileHandle?, _ s: String) {
    lock.lock(); defer { lock.unlock() }
    h?.write(Data(s.utf8))
  }
  func appendServer(_ line: String) { append(server, line + "\n") }
  func appendClient(_ text: String) { append(client, text) }
}

// Process-wide server.log / client.log target; nil = files off. Written from the main thread (flag, window toggle), read from every thread.
private let logFilesLock = NSLock()
private var logFilesStore: LogFiles?
var logFiles: LogFiles? {
  get { logFilesLock.lock(); defer { logFilesLock.unlock() }; return logFilesStore }
  set { logFilesLock.lock(); defer { logFilesLock.unlock() }; logFilesStore = newValue }
}

// In-window log: server lines and forwarded client lines of a UI launch, the last `cap` (plus up to 500) lines. Any thread.
final class LogBuffer {
  static let shared = LogBuffer()
  let cap = 5000
  private let lock = NSLock()
  private var lines: [String] = []
  private var first = 0  // sequence number of lines[0]
  func append(_ s: String) {
    lock.lock(); defer { lock.unlock() }
    lines.append(s)
    if lines.count > cap + 500 { let n = lines.count - cap; lines.removeFirst(n); first += n }
  }
  // Lines from sequence `from` on. `reset`: some of them were dropped, `lines` is everything held and the reader rebuilds.
  func since(_ from: Int) -> (lines: [String], next: Int, reset: Bool) {
    lock.lock(); defer { lock.unlock() }
    let next = first + lines.count
    if from < first { return (lines, next, true) }
    return (Array(lines[min(from - first, lines.count)...]), next, false)
  }
  func clear() { lock.lock(); first += lines.count; lines = []; lock.unlock() }
}

// A no-argument launch has no visible stdout: every line also goes to the unified log (`log stream --predicate 'subsystem == "dev.acu-lux.server"'`)
// and to LogBuffer. Set once at startup, before any other thread logs.
private let unifiedLogger = Logger(subsystem: "dev.acu-lux.server", category: "server")
private let clientLogger = Logger(subsystem: "dev.acu-lux.server", category: "client")
private var uiLogging = false
func installLogSink(unified: Bool) {
  uiLogging = unified
  acuLogSink = { line in
    if unified { unifiedLogger.notice("\(line, privacy: .public)"); LogBuffer.shared.append(line) }
    logFiles?.appendServer(line)
  }
}

// One line the client forwarded (it carries the client's own timestamp). stdout only when no client.log takes it.
func forwardedClientLine(_ line: String, stdout: Bool) {
  if stdout { print("[client] \(line)") }
  guard uiLogging else { return }
  clientLogger.notice("\(line, privacy: .public)")
  LogBuffer.shared.append("[client] \(line)")
}

let uiLogDir = NSString(string: "~/tmp/acu-lux").expandingTildeInPath

func setLogFilesEnabled(_ on: Bool) {
  if on {
    guard logFiles == nil else { return }
    let f = LogFiles(dir: uiLogDir)
    logFiles = f
    acuLog("logs: \(f.dir)/server.log, \(f.dir)/client.log")
  } else if logFiles != nil {
    acuLog("logs: files off")
    logFiles = nil
  }
}
