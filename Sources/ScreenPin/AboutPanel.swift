import AppKit

/// Uses AppKit's standard About window so spacing, typography, keyboard behavior and
/// accessibility stay native across macOS releases.
@MainActor
enum AboutPanel {
  static let author = "@Alvin"
  private static weak var presentedWindow: NSWindow?

  static func show(bundle: Bundle = .main) {
    NSApp.activate(ignoringOtherApps: true)
    if let presentedWindow {
      presentedWindow.makeKeyAndOrderFront(nil)
      return
    }
    let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
    NSApp.orderFrontStandardAboutPanel(options: options(bundle: bundle))
    presentedWindow = NSApp.windows.first {
      !existing.contains(ObjectIdentifier($0)) && $0.styleMask.contains(.titled)
    } ?? NSApp.windows.first {
      $0.title.localizedCaseInsensitiveContains("Snapin") && $0.styleMask.contains(.titled)
    }
  }

  static func options(bundle: Bundle) -> [NSApplication.AboutPanelOptionKey: Any] {
    let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      ?? "开发版"
    let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let credits = NSAttributedString(
      string: "截图、贴图与 OCR\n\n作者 \(author)",
      attributes: [
        .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
        .foregroundColor: NSColor.secondaryLabelColor,
        .paragraphStyle: paragraph,
      ])
    var result: [NSApplication.AboutPanelOptionKey: Any] = [
      .applicationName: "Snapin",
      .applicationVersion: version,
      .applicationIcon: icon(),
      .credits: credits,
    ]
    if !build.isEmpty { result[.version] = build }
    return result
  }

  private static func icon() -> NSImage {
    if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
      let image = NSImage(contentsOf: url)
    { return image }
    let size = CGSize(width: 128, height: 128)
    return NSImage(size: size, flipped: false) { rect in
      let tile = NSBezierPath(roundedRect: rect.insetBy(dx: 8, dy: 8), xRadius: 28, yRadius: 28)
      NSGradient(
        starting: NSColor(calibratedWhite: 0.18, alpha: 1),
        ending: NSColor(calibratedWhite: 0.32, alpha: 1))?
        .draw(in: tile, angle: -55)

      let frame = rect.insetBy(dx: 35, dy: 35)
      let mark = NSBezierPath()
      let arm: CGFloat = 16
      mark.move(to: CGPoint(x: frame.minX + arm, y: frame.maxY))
      mark.line(to: CGPoint(x: frame.minX, y: frame.maxY))
      mark.line(to: CGPoint(x: frame.minX, y: frame.maxY - arm))
      mark.move(to: CGPoint(x: frame.maxX - arm, y: frame.maxY))
      mark.line(to: CGPoint(x: frame.maxX, y: frame.maxY))
      mark.line(to: CGPoint(x: frame.maxX, y: frame.maxY - arm))
      mark.move(to: CGPoint(x: frame.minX, y: frame.minY + arm))
      mark.line(to: CGPoint(x: frame.minX, y: frame.minY))
      mark.line(to: CGPoint(x: frame.minX + arm, y: frame.minY))
      mark.move(to: CGPoint(x: frame.maxX - arm, y: frame.minY))
      mark.line(to: CGPoint(x: frame.maxX, y: frame.minY))
      mark.line(to: CGPoint(x: frame.maxX, y: frame.minY + arm))
      NSColor.white.withAlphaComponent(0.96).setStroke()
      mark.lineWidth = 6
      mark.lineCapStyle = .round
      mark.lineJoinStyle = .round
      mark.stroke()

      let lens = NSBezierPath(ovalIn: CGRect(x: 54, y: 54, width: 20, height: 20))
      lens.lineWidth = 5
      lens.stroke()
      return true
    }
  }
}
