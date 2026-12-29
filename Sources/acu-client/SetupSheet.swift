import AppKit

// The "Check Setup" sheet over the Settings window. It only shows a `SetupReport`; it reads no permission and no preference.
final class SetupSheet: NSObject {
  private static let width: CGFloat = 460
  private static let textWidth: CGFloat = 390  // width minus 20 pt margins, the 20 pt icon column and its 10 pt gap

  let window: NSWindow
  var onFix: ((SetupFix) -> Void)?
  var onDone: (() -> Void)?
  private var report: SetupReport

  init(report: SetupReport) {
    self.report = report
    let panel = SetupWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window = panel
    window.isReleasedWhenClosed = false
    window.preventsApplicationTerminationWhenModal = false  // Cmd-Q and the quit paths still work with the sheet up
    super.init()
    panel.onEscape = { [weak self] in self?.onDone?() }
    build()
  }

  func update(_ new: SetupReport) {
    guard new != report else { return }
    report = new
    build()
  }

  private func build() {
    let verdict = Self.wrapping(report.verdict, size: 15, weight: .semibold, width: Self.textWidth)
    let head = NSStackView(views: [Self.icon(report.state, size: 17), verdict])
    head.orientation = .horizontal
    head.alignment = .centerY
    head.spacing = 10

    let line = NSBox()
    line.boxType = .separator

    let done = NSButton(title: "Done", target: self, action: #selector(donePressed))
    done.bezelStyle = .push
    done.keyEquivalent = "\r"
    done.widthAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
    let footer = NSStackView()
    footer.orientation = .horizontal
    footer.setViews([done], in: .trailing)

    var views: [NSView] = [head, Self.section("Needed")]
    views += report.needed.map(row)
    views += [line, Self.section("Optional")]
    views += report.optional.map(row)
    views.append(footer)
    let stack = NSStackView(views: views)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 12
    for v in [line, footer] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

    let pad = SetupFill()
    pad.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -20),
      stack.topAnchor.constraint(equalTo: pad.topAnchor, constant: 20),
      stack.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -16),
      pad.widthAnchor.constraint(equalToConstant: Self.width),
    ])
    window.contentView = pad
    pad.layoutSubtreeIfNeeded()
    window.setContentSize(pad.fittingSize)
    window.defaultButtonCell = done.cell as? NSButtonCell
  }

  private func row(_ r: SetupRow) -> NSView {
    let title = NSTextField(labelWithString: r.title)
    title.font = .systemFont(ofSize: 13, weight: .semibold)
    let status = NSTextField(labelWithString: r.status)
    status.font = .systemFont(ofSize: 12)
    status.textColor = .secondaryLabelColor
    let head = NSStackView()
    head.orientation = .horizontal
    head.alignment = .firstBaseline
    head.setViews([title], in: .leading)
    head.setViews([status], in: .trailing)
    head.widthAnchor.constraint(equalToConstant: Self.textWidth).isActive = true

    let sentence = Self.wrapping(r.sentence, size: 12, weight: .regular, width: Self.textWidth)
    sentence.textColor = .secondaryLabelColor
    var column: [NSView] = [head, sentence]
    if let fix = r.fix {
      let b = SetupFixButton(title: fix.title, target: self, action: #selector(fixPressed(_:)))
      b.fix = fix
      b.bezelStyle = .push
      column.append(b)
    }
    let text = NSStackView(views: column)
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 3

    let stack = NSStackView(views: [Self.icon(r.state, size: 14), text])
    stack.orientation = .horizontal
    stack.alignment = .top
    stack.spacing = 10
    return stack
  }

  private static func section(_ s: String) -> NSTextField {
    let t = NSTextField(labelWithString: s)
    t.font = .systemFont(ofSize: 11, weight: .semibold)
    t.textColor = .secondaryLabelColor
    return t
  }

  private static func wrapping(_ s: String, size: CGFloat, weight: NSFont.Weight, width: CGFloat) -> NSTextField {
    let t = NSTextField(wrappingLabelWithString: s)
    t.font = .systemFont(ofSize: size, weight: weight)
    t.isSelectable = false
    t.preferredMaxLayoutWidth = width
    t.widthAnchor.constraint(equalToConstant: width).isActive = true
    return t
  }

  // Orange is only for a needed item that is missing. Off and not checked are grey.
  private static func icon(_ state: SetupState, size: CGFloat) -> NSImageView {
    let name: String, color: NSColor, words: String
    switch state {
    case .ok: (name, color, words) = ("checkmark.circle.fill", .systemGreen, "fine")
    case .missing: (name, color, words) = ("exclamationmark.circle.fill", .systemOrange, "missing")
    case .unknown: (name, color, words) = ("questionmark.circle", .secondaryLabelColor, "not checked")
    case .off: (name, color, words) = ("minus.circle", .secondaryLabelColor, "off")
    }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: words)?.withSymbolConfiguration(.init(pointSize: size, weight: .regular))
    let v = NSImageView(image: image ?? NSImage())
    v.contentTintColor = color
    v.widthAnchor.constraint(equalToConstant: 20).isActive = true
    return v
  }

  @objc private func fixPressed(_ b: SetupFixButton) { if let fix = b.fix { onFix?(fix) } }
  @objc private func donePressed() { onDone?() }

  func renderPNG(_ path: String, dark: Bool) -> Bool {
    guard let content = window.contentView else { return false }
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    content.layoutSubtreeIfNeeded()
    guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
    content.cacheDisplay(in: content.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path))) != nil
  }
}

private final class SetupWindow: NSWindow {
  var onEscape: (() -> Void)?
  override func cancelOperation(_ sender: Any?) { onEscape?() }
}

private final class SetupFixButton: NSButton {
  var fix: SetupFix?
}

private final class SetupFill: NSView {
  override func draw(_ r: NSRect) { NSColor.windowBackgroundColor.setFill(); bounds.fill() }
}

// ACU_UI_RENDER: the sheet from injected states, never shown. No permission, preference or link is read.
func renderSetupSheet(dir: String) {
  let good = SetupInputs(session: true, phase: .connected(server: "studio-mini", via: "Thunderbolt"), pasteOn: true, pasteAccepted: true,
                         universalControl: false, dictation: .listening, accessibility: false)
  var missing = good
  missing.phase = .denied
  missing.pasteOn = false
  missing.dictation = .inUse
  var unchecked = good
  unchecked.session = false
  unchecked.phase = nil
  unchecked.pasteAccepted = nil
  unchecked.accessibility = true
  for (name, inputs) in [("ok", good), ("missing", missing), ("unchecked", unchecked)] {
    let sheet = SetupSheet(report: SetupCheck.evaluate(inputs))
    for dark in [false, true] {
      let path = "\(dir)/client-setup-\(name)-\(dark ? "dark" : "light").png"
      print("\(sheet.renderPNG(path, dark: dark) ? "wrote" : "FAILED") \(path)")
    }
  }
}
