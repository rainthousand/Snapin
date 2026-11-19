import AppKit

enum ScrollPreviewGeometry {
  static func frame(selection: CGRect, screen: CGRect, size: CGSize) -> CGRect {
    let usable = screen.insetBy(dx: 12, dy: 12)
    let fitted = CGSize(width: min(size.width, usable.width), height: min(size.height, usable.height))
    let y = min(max(selection.maxY - fitted.height, usable.minY), usable.maxY - fitted.height)
    let right = CGRect(x: selection.maxX + 14, y: y, width: fitted.width, height: fitted.height)
    if usable.contains(right) { return right }
    let left = CGRect(x: selection.minX - fitted.width - 14, y: y,
      width: fitted.width, height: fitted.height)
    if usable.contains(left) { return left }
    // Full-width selection: stay attached to its upper-right edge, never jump
    // to a detached lower-left tool window. Our own panels are excluded by SCK.
    return CGRect(x: min(max(selection.maxX - fitted.width - 8, usable.minX), usable.maxX - fitted.width),
      y: y, width: fitted.width, height: fitted.height)
  }
  static func screenCount(imageHeight: Int, viewportHeight: Int) -> String {
    String(format: "已截 %.1f 屏", Double(imageHeight) / Double(max(1, viewportHeight)))
  }
}

/// Buttons never take the keyboard focus from the scrolling app.
@MainActor
final class ScrollPreviewPanel: NSPanel {
  override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
    backing: NSWindow.BackingStoreType, defer flag: Bool) {
    super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    // A borderless nonactivating panel otherwise appears as an unnamed system
    // dialog, indistinguishable from the purely decorative capture outline.
    title = "Snapin · 长截图"
    setAccessibilityTitle(title)
    setAccessibilityIdentifier("snapin.scroll.preview-window")
    setAccessibilityRole(.window)
    setAccessibilitySubrole(.floatingWindow)
    setAccessibilityElement(true)
  }
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// This click-through frame is decoration, never an actionable AX window.
/// Omitting it also keeps assistive clients from choosing it instead of the HUD.
@MainActor
final class ScrollRegionPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
}

@MainActor
final class ScrollPreviewView: NSView {
  let status = NSTextField(wrappingLabelWithString: "正在连接画面…")
  let progress = NSTextField(labelWithString: "准备中…")
  let finishButton = NSButton(title: "完成", target: nil, action: nil)
  let cancelButton = NSButton(image: NSImage(systemSymbolName: "xmark",
    accessibilityDescription: "取消长截图")!, target: nil, action: nil)
  private let scroll = NSScrollView()
  private let imageView = NSImageView()
  static let preferredSize = CGSize(width: 128, height: 260)

  init() {
    super.init(frame: CGRect(origin: .zero, size: Self.preferredSize))
    setAccessibilityIdentifier("snapin.scroll.preview")
    setAccessibilityRole(.group)
    setAccessibilityLabel("长截图")
    setAccessibilityElement(true)
    wantsLayer = true
    layer?.cornerRadius = ChromeMetrics.surfaceRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    let material = NSVisualEffectView(frame: bounds)
    material.material = .hudWindow
    material.blendingMode = .behindWindow
    material.state = .active
    material.autoresizingMask = [.width, .height]
    addSubview(material)
    progress.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    progress.textColor = .secondaryLabelColor
    progress.alignment = .left
    progress.frame = CGRect(x: 10, y: 237, width: 87, height: 14)
    progress.setAccessibilityIdentifier("snapin.scroll.progress")
    progress.setAccessibilityLabel("长截图进度")
    addSubview(progress)
    scroll.frame = CGRect(x: 10, y: 78, width: 108, height: 148)
    scroll.setAccessibilityIdentifier("snapin.scroll.image-preview")
    scroll.setAccessibilityLabel("长截图预览")
    scroll.drawsBackground = true
    scroll.backgroundColor = .textBackgroundColor
    scroll.hasVerticalScroller = true
    scroll.scrollerStyle = .overlay
    scroll.borderType = .noBorder
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = ChromeMetrics.controlRadius
    scroll.layer?.masksToBounds = true
    imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.imageAlignment = .alignTop
    imageView.setAccessibilityLabel("已捕捉内容")
    scroll.documentView = imageView
    addSubview(scroll)
    status.font = .systemFont(ofSize: 10)
    status.textColor = .secondaryLabelColor
    status.maximumNumberOfLines = 2
    status.frame = CGRect(x: 10, y: 44, width: 108, height: 28)
    status.setAccessibilityIdentifier("snapin.scroll.status")
    status.setAccessibilityLabel("采集状态")
    addSubview(status)
    finishButton.frame = CGRect(x: 6, y: 8, width: 116, height: 30)
    finishButton.toolTip = "完成并复制长截图"
    finishButton.setAccessibilityIdentifier("snapin.scroll.finish")
    finishButton.setAccessibilityLabel("完成长截图")
    cancelButton.frame = CGRect(x: 99, y: 232, width: 22, height: 22)
    cancelButton.toolTip = "取消长截图（Esc）"
    cancelButton.setAccessibilityIdentifier("snapin.scroll.cancel")
    cancelButton.setAccessibilityLabel("取消长截图")
    for button in [finishButton, cancelButton] {
      button.bezelStyle = .rounded
      button.controlSize = .small
      button.refusesFirstResponder = true
      addSubview(button)
    }
    cancelButton.isBordered = false
    cancelButton.contentTintColor = .secondaryLabelColor
    finishButton.isEnabled = false
    // Keep the meaningful controls discoverable as one group; the visual
    // material and the drawn border do not add extra accessibility containers.
    setAccessibilityChildren([progress, scroll, status, finishButton, cancelButton])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.separatorColor.withAlphaComponent(0.15).setStroke()
    let edge = NSBezierPath(
      roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
      xRadius: ChromeMetrics.surfaceRadius - 0.5, yRadius: ChromeMetrics.surfaceRadius - 0.5)
    edge.lineWidth = 0.5
    edge.stroke()
  }
  func update(image: CGImage, viewportHeight: Int, documentHeight: Int? = nil, position: Double = 1) {
    progress.stringValue = ScrollPreviewGeometry.screenCount(imageHeight: documentHeight ?? image.height,
      viewportHeight: viewportHeight)
    let width = scroll.contentSize.width
    let height = CGFloat(image.height) * width / CGFloat(image.width)
    imageView.frame = CGRect(x: 0, y: 0, width: width, height: max(height, scroll.contentSize.height))
    imageView.image = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
    showPosition(position)
    finishButton.isEnabled = true
  }

  func showPosition(_ fraction: Double) {
    // AppKit uses unflipped coordinates here. At the frontier y=0 shows
    // newly appended pixels. Retracing old content only pans the thumbnail.
    let range = max(0, imageView.frame.height - scroll.contentSize.height)
    scroll.contentView.scroll(to: CGPoint(x: 0, y: range * (1 - min(1, max(0, fraction)))))
    scroll.reflectScrolledClipView(scroll.contentView)
  }
}

/// All ink sits outside the sampled rectangle; scrolling/clicks pass through.
@MainActor
final class ScrollRegionView: NSView {
  override func isAccessibilityElement() -> Bool { false }
  override func accessibilityChildren() -> [Any]? { [] }
  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
    NSColor.white.withAlphaComponent(0.65).setStroke()
    path.lineWidth = 1
    path.stroke()
  }
}
