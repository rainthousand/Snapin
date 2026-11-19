import AppKit

enum OCRNoticeContent: Equatable {
  case recognizing, copied, failed(OCRFailure), copyFailed, hidden
  var message: String {
    switch self {
    case .recognizing: "识别文字"
    case .copied: "文字已复制，可直接粘贴"
    case .failed(.empty): "未识别到文字，请重新框选"
    case .failed(.timeout): "识别超时，请缩小选区重试"
    case .failed: "识别失败，请重新框选"
    case .copyFailed: "无法写入剪贴板，请重试"
    case .hidden: ""
    }
  }
}

final class OCRNoticePanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// A small, non-activating notice. No recognized text is displayed or retained here.
@MainActor
final class OCRNotice: NSObject {
  static let shared = OCRNotice()
  let panel = OCRNoticePanel(contentRect: CGRect(x: 0, y: 0, width: 264, height: 44),
    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
  private let label = NSTextField(labelWithString: "")
  private let button = ChromeButton(title: "", target: nil, action: nil)
  private let icon = NSImageView()
  private let spinner = NSProgressIndicator()
  private var action: (() -> Void)?
  private var dismissal: Task<Void, Never>?
  private var anchor = CGPoint.zero
  var onStatusChange: ((OCRNoticeContent) -> Void)?
  private(set) var current: OCRNoticeContent = .hidden
  override init() {
    super.init()
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    let surface = NSVisualEffectView(frame: CGRect(x: 0, y: 0, width: 264, height: 44))
    surface.material = .popover
    surface.blendingMode = .behindWindow
    surface.state = .active
    surface.wantsLayer = true
    surface.layer?.cornerRadius = ChromeMetrics.surfaceRadius
    surface.layer?.cornerCurve = .continuous
    surface.layer?.masksToBounds = true
    surface.layer?.borderWidth = 0.5
    surface.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor
    label.frame = CGRect(x: 42, y: 14, width: 178, height: 16)
    label.font = .systemFont(ofSize: 12, weight: .medium)
    label.lineBreakMode = .byTruncatingTail
    icon.frame = CGRect(x: 16, y: 14, width: 16, height: 16)
    icon.contentTintColor = .secondaryLabelColor
    spinner.frame = icon.frame
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false
    button.frame = CGRect(x: 226, y: 8, width: 28, height: 28)
    button.isBordered = false
    button.imagePosition = .imageOnly
    button.contentTintColor = .secondaryLabelColor
    button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    button.target = self
    button.action = #selector(performAction)
    surface.addSubview(label)
    surface.addSubview(button)
    surface.addSubview(icon)
    surface.addSubview(spinner)
    panel.contentView = surface
  }
  func configure(_ content: OCRNoticeContent, hasAction: Bool) {
    label.stringValue = content.message
    button.image = NSImage(systemSymbolName: content == .recognizing ? "xmark" : "arrow.counterclockwise",
      accessibilityDescription: content == .recognizing ? "取消识别" : "重新框选")
    button.toolTip = content == .recognizing ? "取消识别" : "重新框选"
    button.setAccessibilityLabel(button.toolTip)
    button.isHidden = !hasAction
    icon.image = NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)
    icon.isHidden = content == .recognizing
    if content == .recognizing { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
  }
  func show(_ content: OCRNoticeContent, action: (() -> Void)? = nil) {
    dismissal?.cancel()
    self.action = action
    current = content
    onStatusChange?(content)
    panel.orderOut(nil)
    panel.alphaValue = 1
    guard content != .hidden else { spinner.stopAnimation(nil); return }
    if content == .recognizing { anchor = NSEvent.mouseLocation }
    configure(content, hasAction: action != nil)
    // Success belongs in the menu bar, not another window over the user's work.
    if content == .copied {
      dismissal = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
        self?.current = .hidden
        self?.onStatusChange?(.hidden)
        self?.action = nil
      }
      return
    }
    let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
    if let frame = screen?.visibleFrame {
      panel.setFrameOrigin(CGPoint(
        x: max(frame.minX + 12, min(anchor.x + 18, frame.maxX - panel.frame.width - 12)),
        y: max(frame.minY + 12, min(anchor.y - 60, frame.maxY - panel.frame.height - 12))))
    }
    dismissal = Task { @MainActor [weak self] in
      // Fast recognition never flashes a loading UI.
      if content == .recognizing {
        do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
      }
      guard !Task.isCancelled, let self else { return }
      let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
      // Keep status callbacks and dismissal timing testable, but never surface an automatic
      // test's delayed OCR notice over the user's desktop (unless visual QA explicitly opts in).
      if DesktopNoticePresentationPolicy.allowsDesktopPresentation {
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion {
          NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().alphaValue = 1
          }, completionHandler: nil)
        }
      }
      if content == .recognizing { return }
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
      if !reduceMotion {
        NSAnimationContext.runAnimationGroup({ context in
          context.duration = 0.2
          panel.animator().alphaValue = 0
        }, completionHandler: nil)
        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
      }
      panel.orderOut(nil)
      self.action = nil
      current = .hidden
      onStatusChange?(.hidden)
    }
  }
  @objc private func performAction() { action?() }
}
