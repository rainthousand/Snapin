import AppKit

final class FeedbackNoticePanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// Compact feedback for one-shot status and errors. It never steals focus or opens a document-like
/// window for a sentence, and it respects Reduce Motion.
@MainActor
final class FeedbackNotice: NSObject {
  static let shared = FeedbackNotice()
  let panel = FeedbackNoticePanel(
    contentRect: CGRect(x: 0, y: 0, width: 420, height: 58),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  private let label = NSTextField(wrappingLabelWithString: "")
  private let icon = NSImageView()
  private var dismissal: Task<Void, Never>?

  override init() {
    super.init()
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    let surface = NSVisualEffectView(frame: panel.contentView?.bounds ?? .zero)
    surface.material = .popover
    surface.blendingMode = .behindWindow
    surface.state = .active
    surface.autoresizingMask = [.width, .height]
    surface.wantsLayer = true
    surface.layer?.cornerRadius = ChromeMetrics.surfaceRadius
    surface.layer?.cornerCurve = .continuous
    surface.layer?.masksToBounds = true
    surface.layer?.borderWidth = 0.5
    surface.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.25).cgColor
    icon.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
    icon.contentTintColor = .secondaryLabelColor
    icon.frame = CGRect(x: 17, y: 20, width: 18, height: 18)
    label.frame = CGRect(x: 47, y: 11, width: 354, height: 36)
    label.font = .systemFont(ofSize: 12, weight: .medium)
    label.textColor = .labelColor
    label.maximumNumberOfLines = 2
    label.lineBreakMode = .byTruncatingTail
    surface.addSubview(icon)
    surface.addSubview(label)
    panel.contentView = surface
  }

  func show(_ message: String, above window: NSWindow? = nil) {
    dismissal?.cancel()
    // A retained screenshot editor sits at screenSaver level. Its recoverable errors must
    // remain visible above that surface, while ordinary notices keep their floating level.
    panel.level = window.map { NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue,
      $0.level.rawValue + 1)) } ?? .floating
    label.stringValue = message
    label.toolTip = message
    guard DesktopNoticePresentationPolicy.allowsDesktopPresentation else {
      panel.orderOut(nil)
      return
    }
    panel.alphaValue = 1
    let screen = window?.screen
      ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    if let frame = screen?.visibleFrame {
      panel.setFrameOrigin(CGPoint(
        x: frame.midX - panel.frame.width / 2,
        y: frame.maxY - panel.frame.height - 22))
    }
    panel.orderFrontRegardless()
    dismissal = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(4)) } catch { return }
      guard let self else { return }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        panel.orderOut(nil)
      } else {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0.2
        panel.animator().alphaValue = 0
        NSAnimationContext.endGrouping()
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        panel.orderOut(nil)
      }
    }
  }
}
