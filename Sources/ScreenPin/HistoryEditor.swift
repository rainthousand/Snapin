import AppKit

/// Reuses the capture editor for history and `.screenpin` documents without starting
/// another screen capture or requesting permission again.
@MainActor
final class HistoryEditor: NSObject, NSWindowDelegate {
  static let shared = HistoryEditor()
  private var window: NSWindow?
  private var canvases = [NSWindow: Overlay]()
  private var recentWindows = [UUID: NSWindow]()
  /// Includes minimized windows: an agent must never replace unsaved human edits.
  var isOpen: Bool { !canvases.isEmpty }

  private func focus(_ window: NSWindow) {
    window.deminiaturize(nil)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func pinIfFocused() -> Bool {
    guard NSApp.isActive, let window = NSApp.keyWindow, let canvas = canvases[window] else { return false }
    canvas.pin()
    return true
  }

  func show(image: CGImage, manifest: ScreenPinProjectManifest? = nil,
            title: String = "Snapin · 重新编辑", recentID: UUID? = nil) {
    if let recentID, let openWindow = recentWindows[recentID] {
      focus(openWindow)
      return
    }
    if recentID == nil { window?.close() }
    let sourceSize = CGSize(
      width: manifest?.canvasWidth ?? Double(image.width),
      height: manifest?.canvasHeight ?? Double(image.height))
    let available = (NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 900))
    let maximum = CGSize(width: min(1100, max(100, available.width - 32)),
      height: min(720, max(100, available.height - 200)))
    let scale = min(1, maximum.width / sourceSize.width, maximum.height / sourceSize.height)
    let displaySize = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
    // An isolated image canvas keeps even a tiny crop at its correct scale. Its tools
    // live in a sibling bar, so their hit targets never cover or stretch the screenshot.
    let hostWidth = min(maximum.width, max(600, displaySize.width))
    let hostHeight: CGFloat = 154
    let contentSize = CGSize(width: hostWidth, height: max(76, displaySize.height) + hostHeight)
    let container = NSView(frame: CGRect(origin: .zero, size: contentSize))
    let toolbar = NSView(frame: CGRect(x: 0, y: 0, width: hostWidth, height: hostHeight))
    toolbar.autoresizingMask = [.minXMargin, .maxXMargin]
    container.addSubview(toolbar)
    let nsImage = NSImage(cgImage: image, size: displaySize)
    let panel = NSWindow(
      contentRect: CGRect(origin: .zero, size: contentSize),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    panel.title = title
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = contentSize
    panel.delegate = self
    let initial = manifest.map {
      let rect = $0.selection.cgRect
      return CGRect(x: rect.minX * scale, y: rect.minY * scale,
        width: rect.width * scale, height: rect.height * scale)
    } ?? CGRect(origin: .zero, size: displaySize)
    let overlay = Overlay(image: nsImage, cg: image, mode: .capture, done: { [weak panel] in panel?.close() },
      initialSelection: initial, externalToolbarHost: toolbar)
    if let manifest {
      overlay.marks = manifest.marks.map { snapshot in
        let mark = snapshot.mark
        return Mark(tool: mark.tool,
          a: CGPoint(x: mark.a.x * scale, y: mark.a.y * scale),
          b: CGPoint(x: mark.b.x * scale, y: mark.b.y * scale), text: mark.text,
          style: MarkStyle(color: mark.style.color, lineWidth: mark.style.lineWidth * scale,
            fontSize: mark.style.fontSize * scale, dashed: mark.style.dashed,
            doubleArrow: mark.style.doubleArrow, cornerRadius: mark.style.cornerRadius * scale),
          points: mark.points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) })
      }
    }
    overlay.setFrameOrigin(CGPoint(x: (hostWidth - displaySize.width) / 2,
      y: hostHeight + (contentSize.height - hostHeight - displaySize.height) / 2))
    overlay.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
    container.addSubview(overlay)
    canvases[panel] = overlay
    panel.contentView = container
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(overlay)
    NSApp.activate(ignoringOtherApps: true)
    if let recentID { recentWindows[recentID] = panel } else { window = panel }
  }

  func windowWillClose(_ notification: Notification) {
    guard let closed = notification.object as? NSWindow else { return }
    // Closing a reopened editor must invalidate in-flight copy/export just like Escape on
    // a live capture; otherwise a late native encoder could overwrite the clipboard.
    canvases.removeValue(forKey: closed)?.invalidateCapture()
    recentWindows = recentWindows.filter { $0.value !== closed }
    if window === closed { window = nil }
  }
}
