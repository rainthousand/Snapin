import AppKit

enum ChromeMetrics {
  // The picker and wheel use one scale so the displayed size cannot lag behind the text.
  static let annotationFontSizes: [CGFloat] = [12, 16, 18, 24, 32, 48, 64, 80, 96]
  static let surfaceRadius: CGFloat = 12
  static let controlRadius: CGFloat = 7
  static let toolbarSpacing: CGFloat = 5
  static let toolbarRowSpacing: CGFloat = 4
  static let styleSpacing: CGFloat = 6
  static let textHorizontalPadding: CGFloat = 8
  static let textVerticalPadding: CGFloat = 6
}

/// Neutral floating surfaces shared by capture controls. Explicit cursor regions keep
/// the capture canvas from leaking its crosshair into controls or their padding.
@MainActor
final class ChromeStackView: NSStackView {
  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(
      roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
      xRadius: ChromeMetrics.surfaceRadius, yRadius: ChromeMetrics.surfaceRadius)
    NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
    path.fill()
    NSColor.separatorColor.withAlphaComponent(0.28).setStroke()
    path.lineWidth = 0.5
    path.stroke()
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func mouseDown(with event: NSEvent) {}
  override func mouseDragged(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {}
}

@MainActor
final class ChromeButton: NSButton {
  var floating = false
  var onHoverChange: ((Bool) -> Void)?
  private var hovered = false
  private var tracking: NSTrackingArea?

  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    tracking = area
    addTrackingArea(area)
  }
  override func mouseEntered(with event: NSEvent) {
    hovered = true
    needsDisplay = true
    onHoverChange?(true)
  }
  override func mouseExited(with event: NSEvent) {
    hovered = false
    needsDisplay = true
    onHoverChange?(false)
  }
  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1),
      xRadius: floating ? bounds.height / 2 : ChromeMetrics.controlRadius,
      yRadius: floating ? bounds.height / 2 : ChromeMetrics.controlRadius)
    if floating {
      NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
      path.fill()
      NSColor.separatorColor.withAlphaComponent(0.4).setStroke()
      path.lineWidth = 0.5
      path.stroke()
    }
    if hovered || state == .on || isHighlighted {
      NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.18 : state == .on ? 0.12 : 0.07).setFill()
      path.fill()
    }
    super.draw(dirtyRect)
  }
}

/// A lightweight in-canvas text editor: the screenshot remains visible through the field,
/// while a single quiet outline makes the active editing area discoverable.
@MainActor
final class InlineTextField: NSTextField {
  let preferredOrigin: CGPoint
  var onFontSizeStep: ((Int) -> Void)?
  private var preciseScrollRemainder: CGFloat = 0

  override init(frame frameRect: NSRect) {
    preferredOrigin = frameRect.origin
    super.init(frame: frameRect)
    cell = InlineTextFieldCell(textCell: "")
    isEditable = true
    isSelectable = true
    isEnabled = true
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  var annotationOrigin: CGPoint {
    CGPoint(
      x: frame.minX + ChromeMetrics.textHorizontalPadding,
      y: frame.minY + ChromeMetrics.textVerticalPadding)
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let outline = NSBezierPath(
      roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
      xRadius: ChromeMetrics.controlRadius, yRadius: ChromeMetrics.controlRadius)
    NSColor.labelColor.withAlphaComponent(0.52).setStroke()
    outline.lineWidth = 1
    outline.stroke()
  }

  override func scrollWheel(with event: NSEvent) {
    handleFontScroll(event)
  }

  func handleFontScroll(_ event: NSEvent) {
    guard event.momentumPhase.isEmpty else { return }
    let delta = event.scrollingDeltaY
    guard delta != 0 else { return }
    if event.hasPreciseScrollingDeltas {
      preciseScrollRemainder += delta
      let threshold: CGFloat = 3
      let count = min(3, Int(abs(preciseScrollRemainder) / threshold))
      guard count > 0 else { return }
      let direction = preciseScrollRemainder > 0 ? 1 : -1
      preciseScrollRemainder -= CGFloat(direction * count) * threshold
      onFontSizeStep?(direction * count)
    } else {
      onFontSizeStep?(delta > 0 ? 1 : -1)
    }
  }
}

@MainActor
private final class InlineTextFieldCell: NSTextFieldCell {
  private func contentRect(_ frame: NSRect) -> NSRect {
    NSRect(
      x: frame.minX + ChromeMetrics.textHorizontalPadding,
      y: frame.minY + ChromeMetrics.textVerticalPadding,
      width: max(0, frame.width - ChromeMetrics.textHorizontalPadding * 2),
      height: max(0, frame.height - ChromeMetrics.textVerticalPadding * 2))
  }

  override func drawingRect(forBounds rect: NSRect) -> NSRect { contentRect(rect) }
  override func titleRect(forBounds rect: NSRect) -> NSRect { contentRect(rect) }

  override func edit(
    withFrame aRect: NSRect, in controlView: NSView, editor textObj: NSText,
    delegate: Any?, event: NSEvent?
  ) {
    super.edit(withFrame: contentRect(aRect), in: controlView, editor: textObj,
      delegate: delegate, event: event)
  }

  override func select(
    withFrame aRect: NSRect, in controlView: NSView, editor textObj: NSText,
    delegate: Any?, start selStart: Int, length selLength: Int
  ) {
    super.select(withFrame: contentRect(aRect), in: controlView, editor: textObj,
      delegate: delegate, start: selStart, length: selLength)
  }
}

enum ChromeGeometry {
  /// Keep the complete toolbar group outside the crop when any edge has room.
  /// On a full-screen crop, use the least-overlapping clamped candidate.
  static func toolbarFrame(size: CGSize, selection: CGRect, bounds: CGRect) -> CGRect {
    let inset: CGFloat = 8
    let usable = bounds.insetBy(dx: inset, dy: inset)
    let candidates = [
      CGPoint(x: selection.minX, y: selection.minY - size.height - inset),
      CGPoint(x: selection.minX, y: selection.maxY + 24),
      CGPoint(x: selection.maxX + inset, y: selection.maxY - size.height),
      CGPoint(x: selection.minX - size.width - inset, y: selection.maxY - size.height),
    ].map { origin in
      CGRect(x: max(bounds.minX, min(max(usable.minX, origin.x), usable.maxX - size.width)),
        y: max(bounds.minY, min(max(usable.minY, origin.y), usable.maxY - size.height)),
        width: size.width, height: size.height)
    }
    return candidates.enumerated().min { a, b in
      let aOverlap = a.element.intersection(selection)
      let bOverlap = b.element.intersection(selection)
      let aArea = aOverlap.isNull ? 0 : aOverlap.width * aOverlap.height
      let bArea = bOverlap.isNull ? 0 : bOverlap.width * bOverlap.height
      return aArea == bArea ? a.offset < b.offset : aArea < bArea
    }!.element
  }
  static func subtract(_ cut: CGRect, from rect: CGRect) -> [CGRect] {
    let hit = rect.intersection(cut)
    guard !hit.isNull, !hit.isEmpty else { return [rect] }
    return [
      CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: hit.minY - rect.minY),
      CGRect(x: rect.minX, y: hit.maxY, width: rect.width, height: rect.maxY - hit.maxY),
      CGRect(x: rect.minX, y: hit.minY, width: hit.minX - rect.minX, height: hit.height),
      CGRect(x: hit.maxX, y: hit.minY, width: rect.maxX - hit.maxX, height: hit.height),
    ].filter { !$0.isEmpty }
  }
  static func closeFrame(in bounds: CGRect) -> CGRect {
    let side = min(28, bounds.width, bounds.height)
    let inset = min(12, max(0, (min(bounds.width, bounds.height) - side) / 2))
    return CGRect(x: bounds.minX + inset, y: bounds.maxY - inset - side, width: side, height: side)
  }
}
