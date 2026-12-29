import AcuShared
import AppKit

// Stream window toolbar: link indicator, TCP/UDP switch, green input-border toggle, stats overlay, Stop.
// Attached always; in full screen it auto-hides and overlays on a top-edge hover. Main thread only.
final class ClientToolbar: NSObject, NSToolbarDelegate {
  static let showMiniBorderKey = "showMiniBorder"
  private enum ID {
    static let link = NSToolbarItem.Identifier("acu.link"), transport = NSToolbarItem.Identifier("acu.transport"), border = NSToolbarItem.Identifier("acu.border")
    static let stats = NSToolbarItem.Identifier("acu.stats"), stop = NSToolbarItem.Identifier("acu.stop")
  }
  let toolbar = NSToolbar(identifier: "acu.main")
  private let icon = NSImageView(), text = NSTextField(labelWithString: "")
  private let linkView: NSStackView
  private let transportItem: NSToolbarItemGroup
  private let borderButton: NSButton
  private let statsButton: NSButton
  private let stopButton: NSButton
  private var lastShown: String?
  var onTransport: ((Bool) -> Void)?
  var onBorder: ((Bool) -> Void)?
  var onStats: ((Bool) -> Void)?
  var onStop: (() -> Void)?

  init(transportEnabled: Bool, statsOn: Bool) {
    linkView = NSStackView(views: [icon, text])
    linkView.orientation = .horizontal
    linkView.spacing = 6
    text.font = .systemFont(ofSize: 12)
    transportItem = NSToolbarItemGroup(itemIdentifier: ID.transport, titles: ["TCP", "UDP"], selectionMode: .selectOne, labels: ["TCP", "UDP"], target: nil, action: nil)
    borderButton = NSButton(checkboxWithTitle: "Green border", target: nil, action: nil)
    statsButton = NSButton(checkboxWithTitle: "Stats", target: nil, action: nil)
    stopButton = NSButton(title: "Stop", target: nil, action: nil)
    super.init()
    transportItem.target = self; transportItem.action = #selector(transportChosen(_:))
    transportItem.selectedIndex = -1
    transportItem.isEnabled = transportEnabled
    transportItem.toolTip = "Transport for ProRes and HEVC frames"
    borderButton.target = self; borderButton.action = #selector(borderToggled(_:))
    borderButton.state = UserDefaults.standard.bool(forKey: Self.showMiniBorderKey) ? .on : .off
    statsButton.target = self; statsButton.action = #selector(statsToggled(_:))
    statsButton.state = statsOn ? .on : .off
    statsButton.toolTip = "Connection info"
    stopButton.target = self; stopButton.action = #selector(stopPressed(_:))
    stopButton.bezelStyle = .push
    stopButton.controlSize = .small
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    update(connected: false, label: "none", codec: "", transport: nil)
  }

  // `transport`: "udp" / "tcp" / "-" from the status info; nil when the status has no such field yet.
  func update(connected: Bool, label: String, codec: String, transport: String?) {
    let name: String, symbol: String, tint: NSColor
    var parts: [String] = []
    if connected {
      let l = ClientStatusItem.linkShort(label)
      name = l.name; symbol = l.symbol
      tint = label == "thunderbolt" ? .systemYellow : .labelColor
      parts = [l.name]
      if !codec.isEmpty { parts.append(codec) }
      if let t = transport, t == "udp" || t == "tcp" { parts.append(t.uppercased()) }
    } else {
      name = "not connected"; symbol = "bolt.slash"; tint = .secondaryLabelColor
    }
    let shown = connected ? parts.joined(separator: " · ") : name
    if shown != lastShown {
      lastShown = shown
      icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
      icon.contentTintColor = tint
      text.stringValue = shown
      text.textColor = connected ? .labelColor : .secondaryLabelColor
    }
    transportItem.selectedIndex = transport == "udp" ? 1 : transport == "tcp" ? 0 : -1
  }

  func setStats(_ on: Bool) { statsButton.state = on ? .on : .off }

  @objc private func transportChosen(_ g: NSToolbarItemGroup) {
    guard g.selectedIndex >= 0 else { return }
    onTransport?(g.selectedIndex == 1)
  }
  @objc private func borderToggled(_ b: NSButton) { onBorder?(b.state == .on) }
  @objc private func statsToggled(_ b: NSButton) { onStats?(b.state == .on) }
  @objc private func stopPressed(_ b: NSButton) { onStop?() }

  func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [ID.link, .flexibleSpace, ID.transport, ID.border, ID.stats, ID.stop] }
  func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }
  func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
    switch id {
    case ID.link:
      let i = NSToolbarItem(itemIdentifier: id)
      i.view = linkView; i.label = "Link"
      return i
    case ID.transport: return transportItem
    case ID.border:
      let i = NSToolbarItem(itemIdentifier: id)
      i.view = borderButton; i.label = "Green border"
      i.toolTip = "Green frame while the input is on the mini"
      return i
    case ID.stats:
      let i = NSToolbarItem(itemIdentifier: id)
      i.view = statsButton; i.label = "Stats"
      return i
    case ID.stop:
      let i = NSToolbarItem(itemIdentifier: id)
      i.view = stopButton; i.label = "Stop"
      return i
    default: return nil
    }
  }
}
