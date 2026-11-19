import AppKit

/// Screenshot chrome is neutral regardless of the user's system accent color.
/// The shadow separates a single pale contour from light content without a hard double stroke.
@MainActor
enum SelectionChrome {
  static func outline(_ rect: CGRect, radius: CGFloat = 3) {
    guard rect.width > 0, rect.height > 0 else { return }
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowBlurRadius = 3
    shadow.shadowOffset = .zero
    shadow.set()
    NSColor.white.withAlphaComponent(0.85).setStroke()
    let path = NSBezierPath(roundedRect: rect, xRadius: min(radius, rect.width / 2),
      yRadius: min(radius, rect.height / 2))
    path.lineWidth = 1
    path.stroke()
    NSGraphicsContext.restoreGraphicsState()
  }

  private static var labelAttributes: [NSAttributedString.Key: Any] {
    [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
      .foregroundColor: NSColor.secondaryLabelColor,
    ]
  }

  // Drawing and damage tracking must use the same clamped frame, including at screen edges.
  static func labelFrame(_ text: String, at origin: CGPoint, within bounds: CGRect) -> CGRect {
    let measured = (text as NSString).size(withAttributes: labelAttributes)
    let size = CGSize(width: min(bounds.width - 16, measured.width + 20), height: 26)
    return CGRect(x: max(bounds.minX + 8, min(origin.x, bounds.maxX - size.width - 8)),
      y: max(bounds.minY + 8, min(origin.y, bounds.maxY - size.height - 8)),
      width: max(0, size.width), height: size.height)
  }

  static func label(_ text: String, at origin: CGPoint, within bounds: CGRect) {
    let attributes = labelAttributes
    let string = text as NSString
    let measured = string.size(withAttributes: attributes)
    let frame = labelFrame(text, at: origin, within: bounds)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
    shadow.shadowBlurRadius = 8
    shadow.shadowOffset = CGSize(width: 0, height: -1)
    shadow.set()
    NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
    NSBezierPath(roundedRect: frame, xRadius: 9, yRadius: 9).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: frame.insetBy(dx: 10, dy: 3)).addClip()
    string.draw(at: CGPoint(x: frame.minX + 10, y: frame.midY - measured.height / 2),
      withAttributes: attributes)
    NSGraphicsContext.restoreGraphicsState()
  }
}
