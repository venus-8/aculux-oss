import AcuShared
import AppKit

// One remembered server in the Forget submenu. `representedObject` needs a class.
private final class ForgetTarget: NSObject {
  let id: UUID
  let name: String
  init(id: UUID, name: String) { self.id = id; self.name = name; super.init() }
}

// Client menu bar status item: link type + codec from launch, visible in full screen where the window title is not.
// Placement persists through autosaveName; a crowded menu bar can hide it behind the notch (Cmd-drag moves it).
final class ClientStatusItem: NSObject, NSMenuDelegate {
  struct Info {
    var connected: Bool, text: String, label: String, interface: String, server: String, codec: String
    var fps: Int, mbit: Double, ageMs: Double
  }

  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  static let buildText = acuBuildInfo(app: "AcuLux Client").displayString
  private let serverRow = NSMenuItem(), linkRow = NSMenuItem(), codecRow = NSMenuItem(), streamRow = NSMenuItem()
  private let hudRow: NSMenuItem
  private let forgetItem = NSMenuItem(title: "Forget Server", action: nil, keyEquivalent: "")
  private let forgetMenu = NSMenu()
  private var lastTitle: String?, lastSymbol: String?
  private var lastRows: [String] = []
  private(set) var windowTitle = "acu-lux"
  // Read on menu open. Forget runs after the confirm alert; the Bool from the link says whether to Stop.
  var servers: () -> [(id: UUID, name: String)] = { [] }
  var forget: (UUID, String) -> Void = { _, _ in }

  init(hudAction: Selector, copyAction: Selector, settingsAction: Selector, startAction: Selector, stopAction: Selector, windowAction: Selector, presenceAction: Selector, connectAction: Selector, target: AnyObject) {
    hudRow = NSMenuItem(title: "Show Connection Info", action: hudAction, keyEquivalent: "")
    super.init()
    hudRow.target = target
    item.autosaveName = Self.autosaveName
    // Under presence "Menu bar only" the item is the only way in, so a stored "hidden" (`NSStatusItem VisibleCC <name>` = 0, read back by autosaveName) is undone.
    if !item.isVisible {
      acuLog("status item: stored as hidden (\(Self.storedDefaults())), making it visible")
      item.isVisible = true
    }
    let menu = NSMenu()
    for r in [serverRow, linkRow, codecRow, streamRow] { r.isEnabled = false; menu.addItem(r) }
    menu.addItem(.separator())
    menu.addItem(hudRow)
    menu.addItem(withTitle: "Settings…", action: settingsAction, keyEquivalent: "").target = target
    forgetItem.submenu = forgetMenu
    forgetItem.isHidden = true
    menu.addItem(forgetItem)
    menu.addItem(withTitle: "Start", action: startAction, keyEquivalent: "").target = target
    menu.addItem(withTitle: "Stop", action: stopAction, keyEquivalent: "").target = target
    menu.addItem(withTitle: "Connect", action: connectAction, keyEquivalent: "").target = target  // enabled by App.validateMenuItem; with Menu bar only the app menu is not drawn
    menu.addItem(withTitle: "Show Window", action: windowAction, keyEquivalent: "").target = target  // title set by App.validateMenuItem
    menu.addItem(withTitle: "Menu Bar Only", action: presenceAction, keyEquivalent: "").target = target  // checkmark set by App.validateMenuItem
    // One versions row, directly above Quit. Gray text, click copies. No second version line and no Copy Versions item.
    let versions = NSMenuItem()
    versions.attributedTitle = NSAttributedString(string: Self.buildText, attributes: [
      .foregroundColor: NSColor.secondaryLabelColor,
      .font: NSFont.menuFont(ofSize: 0),
    ])
    versions.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy versions")
    versions.isEnabled = true
    versions.action = copyAction
    versions.target = target
    versions.toolTip = "Click to copy versions"
    menu.addItem(versions)
    menu.addItem(withTitle: "Quit AcuLux Client", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    menu.delegate = self
    item.menu = menu
    update(Info(connected: false, text: "starting", label: "none", interface: "?", server: "", codec: "", fps: 0, mbit: 0, ageMs: 0))
  }

  private static let autosaveName = "acu-lux.link"

  private static func storedDefaults() -> String {
    let all = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("NSStatusItem") && $0.key.hasSuffix(autosaveName) }
    return all.isEmpty ? "no NSStatusItem defaults" : all.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
  }

  // An item macOS does not draw (System Settings > Menu Bar > Menu Bar Controls off) keeps isVisible=true, and its button window has height 0 (a drawn one 30 pt).
  // It is 0 for every item right after launch, so read this seconds later.
  var isDrawn: Bool { (item.button?.window?.frame.height ?? 0) > 0 }

  // What AppKit says about the item, so a "no icon" report is answered from the log.
  func logState(_ when: String) {
    let w = item.button?.window
    let frame = w.map { NSStringFromRect($0.frame) } ?? "none"
    let screen = w?.screen.map { "\"\($0.localizedName)\" \(NSStringFromRect($0.frame))" } ?? "none"
    acuLog("status item state (\(when)): isVisible=\(item.isVisible) button window frame=\(frame) screen=\(screen) windowVisible=\(w?.isVisible ?? false) occlusionVisible=\(w?.occlusionState.contains(.visible) ?? false) defaults: \(Self.storedDefaults())")
  }

  func menuWillOpen(_ menu: NSMenu) {
    guard menu === item.menu else { return }
    forgetMenu.removeAllItems()
    let list = servers()
    forgetItem.isHidden = list.isEmpty
    for row in list {
      let it = NSMenuItem(title: "Forget “\(row.name)”…", action: #selector(forgetPressed(_:)), keyEquivalent: "")
      it.target = self
      it.representedObject = ForgetTarget(id: row.id, name: row.name)
      forgetMenu.addItem(it)
    }
  }

  @objc private func forgetPressed(_ sender: NSMenuItem) {
    guard let t = sender.representedObject as? ForgetTarget else { return }
    let id = t.id, name = t.name
    DispatchQueue.main.async { [weak self] in
      let alert = NSAlert()
      alert.messageText = "Forget “\(name)”?"
      alert.informativeText = "This Mac connects again on its own if \(name) does not require a code; otherwise you type the code shown on \(name)."
      alert.addButton(withTitle: "Forget")
      alert.addButton(withTitle: "Cancel")
      guard alert.runModal() == .alertFirstButtonReturn else { return }
      self?.forget(id, name)
    }
  }

  static func linkShort(_ label: String) -> (name: String, short: String, symbol: String) {
    switch label {
    case "thunderbolt": return ("Thunderbolt", "TB", "bolt.fill")
    case "wifi": return ("Wi-Fi", "Wi-Fi", "wifi")
    case "ethernet": return ("Ethernet", "Eth", "cable.connector")
    default: return (label == "loopback" ? "local" : "network", label == "loopback" ? "local" : "Net", "network")
    }
  }

  private static func codecShort(_ codec: String) -> String {
    codec.hasPrefix("ProRes") ? "ProRes" : codec.isEmpty ? "" : "HEVC"
  }

  func update(_ i: Info) {
    let title: String, symbol: String
    if i.connected {
      let l = Self.linkShort(i.label), c = Self.codecShort(i.codec)
      title = c.isEmpty ? l.short : "\(l.short) · \(c)"
      symbol = l.symbol
      windowTitle = "\(Self.buildText) · \(i.server) · \(l.name)" + (i.codec.isEmpty ? "" : " · \(i.codec)") + " · UC \(UniversalControl.statusText())"
    } else {
      title = "off"
      symbol = "bolt.slash"
      windowTitle = "\(Self.buildText) · not connected · UC \(UniversalControl.statusText())"
    }
    if title != lastTitle || symbol != lastSymbol {
      let link = i.connected ? linkDisplay(label: i.label, interface: i.interface) : "not connected"
      acuLog("status item: \(title) (\(link))")
      if let b = item.button {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        b.image?.isTemplate = true
        b.imagePosition = b.image == nil ? .noImage : .imageLeading
        b.title = title
      }
      lastTitle = title; lastSymbol = symbol
    }
    let rows: [String]
    if i.connected {
      rows = ["Host: \(i.server)", "Link: \(linkDisplay(label: i.label, interface: i.interface))", "Codec: \(i.codec)",
              String(format: "Stream: %d fps, %.1f Mbit/s, age %.0f ms", i.fps, i.mbit, i.ageMs)]
    } else {
      rows = ["Host: -", "Link: not connected: \(i.text)", "Codec: -", "Stream: -"]
    }
    if rows != lastRows {
      for (r, s) in zip([serverRow, linkRow, codecRow, streamRow], rows) { r.title = s }
      lastRows = rows
    }
  }
}
