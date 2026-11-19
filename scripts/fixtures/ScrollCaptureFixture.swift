// Standalone native scrolling acceptance fixture. Never include this in Snapin.app.
// Compile as SnapinScrollFixture; --metadata PID inspects only that fixture's window.
// The fixture contains no files, web content, network access, clipboard or user data.
import AppKit
import CoreGraphics
import Darwin

private let fixtureName = "SnapinScrollFixture"
private let rowHeight: CGFloat = 96
private let rowCount = 40
private let viewport = CGSize(width: 640, height: 480)

@MainActor
private final class RowsView: NSView {
  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.white.setFill()
    dirtyRect.fill()
    for row in 0..<rowCount {
      let rect = CGRect(x: 0, y: CGFloat(row) * rowHeight, width: bounds.width, height: rowHeight)
      guard rect.intersects(dirtyRect) else { continue }
      NSColor(srgbRed: row.isMultiple(of: 2) ? 0.94 : 1,
        green: row.isMultiple(of: 2) ? 0.96 : 1, blue: 1, alpha: 1).setFill()
      rect.fill()
      // Unique high contrast geometry prevents repeated rows from falsely matching.
      NSColor(srgbRed: 0.1 + Double(row % 7) * 0.08,
        green: 0.25, blue: 0.5, alpha: 1).setFill()
      CGRect(x: 16 + CGFloat((row * 37) % 180), y: rect.minY + 12,
        width: 17 + CGFloat(row % 9) * 5, height: 9 + CGFloat(row % 5) * 7).fill()
      let text = String(format: "SNAPIN ROW %02d", row)
      (text as NSString).draw(at: CGPoint(x: 240, y: rect.minY + 24), withAttributes: [
        .font: NSFont.monospacedSystemFont(ofSize: 25, weight: .semibold),
        .foregroundColor: NSColor.black,
      ])
      NSColor(srgbRed: 0.75, green: 0.8, blue: 0.85, alpha: 1).setFill()
      CGRect(x: 0, y: rect.maxY - 1, width: bounds.width, height: 1).fill()
    }
  }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let visible = NSScreen.screens.first?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = CGRect(x: visible.midX - viewport.width / 2,
      y: visible.midY - viewport.height / 2, width: viewport.width, height: viewport.height)
    let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    window.title = fixtureName
    window.isReleasedWhenClosed = false
    window.animationBehavior = .none
    let scroll = NSScrollView(frame: CGRect(origin: .zero, size: viewport))
    scroll.autoresizingMask = [.width, .height]
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.drawsBackground = true
    scroll.backgroundColor = .white
    scroll.documentView = RowsView(frame: CGRect(x: 0, y: 0,
      width: viewport.width, height: rowHeight * CGFloat(rowCount)))
    scroll.setAccessibilityIdentifier("snapin.qa.synthetic-scroll")
    window.contentView = scroll
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    self.window = window
    print("fixture_pid=\(getpid())")
    fflush(stdout)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
private func metadata(pid: pid_t) -> Bool {
  guard pid > 0,
    let app = NSRunningApplication(processIdentifier: pid),
    app.executableURL?.lastPathComponent == fixtureName,
    let primaryTop = NSScreen.screens.first?.frame.maxY,
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID) as? [[String: Any]] else { return false }
  let ownWindows = windows.compactMap { item -> [String: Any]? in
    guard (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
      (item[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
      let id = item[kCGWindowNumber as String] as? NSNumber,
      let bounds = item[kCGWindowBounds as String] as? [String: NSNumber],
      let x = bounds["X"]?.doubleValue, let y = bounds["Y"]?.doubleValue,
      let width = bounds["Width"]?.doubleValue, let height = bounds["Height"]?.doubleValue
    else { return nil }
    return ["windowID": id, "framePoints": ["x": x, "y": primaryTop - y - height,
      "width": width, "height": height],
      "contentFramePoints": ["x": x, "y": primaryTop - y - height,
        "width": viewport.width, "height": viewport.height]]
  }
  guard ownWindows.count == 1,
    let data = try? JSONSerialization.data(withJSONObject: ["fixturePID": Int(pid),
      "applicationName": app.localizedName ?? fixtureName, "windows": ownWindows],
      options: .sortedKeys) else { return false }
  FileHandle.standardOutput.write(data)
  FileHandle.standardOutput.write(Data([10]))
  return true
}

@main
@MainActor
private enum Main {
  static func main() {
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--metadata",
      let pid = pid_t(CommandLine.arguments[2]) {
      exit(metadata(pid: pid) ? 0 : 1)
    }
    guard CommandLine.arguments.count == 1,
      URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == fixtureName
    else { exit(1) }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = FixtureDelegate()
    app.delegate = delegate
    app.run()
  }
}
