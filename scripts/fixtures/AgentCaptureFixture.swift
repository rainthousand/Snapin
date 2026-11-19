// Standalone live-verification fixture. Never add this file to an application target or bundle.
// Compile separately as "SnapinCaptureFixture", then pass its running PID to
// scripts/check-agent-reliability.mjs. The visible window contains synthetic data only.
import AppKit
import CoreGraphics
import Darwin
import Foundation

private let expectedExecutableName = "SnapinCaptureFixture"

@MainActor
private func printFixtureMetadata(processID: pid_t) -> Bool {
  guard processID > 0,
    let application = NSRunningApplication(processIdentifier: processID),
    let executable = application.executableURL,
    executable.lastPathComponent == expectedExecutableName,
    let ownerName = application.localizedName,
    let primaryTop = NSScreen.screens.first?.frame.maxY,
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID) as? [[String: Any]]
  else { return false }
  // Inspect only the explicitly supplied fixture PID. No titles or other owners leave here.
  let ownWindows: [[String: Any]] = windows.compactMap { item in
    guard (item[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
      (item[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
      let windowID = item[kCGWindowNumber as String] as? NSNumber,
      let bounds = item[kCGWindowBounds as String] as? [String: Any],
      let x = (bounds["X"] as? NSNumber)?.doubleValue,
      let y = (bounds["Y"] as? NSNumber)?.doubleValue,
      let width = (bounds["Width"] as? NSNumber)?.doubleValue,
      let height = (bounds["Height"] as? NSNumber)?.doubleValue,
      width >= 40, height >= 40, width <= 2_048, height <= 2_048
    else { return nil }
    return ["windowID": windowID,
      "framePoints": ["x": x, "y": primaryTop - y - height, "width": width, "height": height]]
  }
  guard ownWindows.count == 1,
    let data = try? JSONSerialization.data(withJSONObject: [
      "fixturePID": Int(processID), "applicationName": ownerName,
      "executablePath": executable.path, "windows": ownWindows,
    ], options: [.sortedKeys])
  else { return false }
  FileHandle.standardOutput.write(data)
  FileHandle.standardOutput.write(Data([0x0A]))
  return true
}

@MainActor
private final class FixtureView: NSView {
  override var isOpaque: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.white.setFill()
    bounds.fill()
    let centered = NSMutableParagraphStyle()
    centered.alignment = .center
    ("Snapin" as NSString).draw(in: NSRect(x: 40, y: 200, width: 560, height: 90),
      withAttributes: [.font: NSFont.systemFont(ofSize: 64, weight: .semibold),
        .foregroundColor: NSColor.black, .paragraphStyle: centered])
    ("921878" as NSString).draw(in: NSRect(x: 40, y: 80, width: 560, height: 100),
      withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 76, weight: .medium),
        .foregroundColor: NSColor.black, .paragraphStyle: centered])
  }
}

@MainActor
private final class FixtureWindow: NSWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = NSRect(x: visible.midX - 320, y: visible.midY - 180, width: 640, height: 360)
    let window = FixtureWindow(contentRect: frame, styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.animationBehavior = .none
    window.backgroundColor = .white
    window.isOpaque = true
    window.hasShadow = false
    window.isReleasedWhenClosed = false
    window.title = "SnapinCaptureFixture"
    window.contentView = FixtureView(frame: NSRect(origin: .zero, size: frame.size))
    if CommandLine.arguments.dropFirst().contains("--background-window") {
      window.orderBack(nil)
    } else {
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    self.window = window
    FileHandle.standardOutput.write(Data("fixture_pid=\(getpid())\n".utf8))
  }
}

@main
@MainActor
private enum FixtureMain {
static func main() {
if CommandLine.arguments.dropFirst().contains("--metadata") {
  guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--metadata",
    let pid = pid_t(CommandLine.arguments[2]), printFixtureMetadata(processID: pid)
  else { exit(1) }
  exit(0)
}
guard CommandLine.arguments.count == 1 || Array(CommandLine.arguments.dropFirst()) == ["--background-window"],
  URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == expectedExecutableName
else { exit(1) }
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = FixtureDelegate()
application.delegate = delegate
application.run()
}
}
