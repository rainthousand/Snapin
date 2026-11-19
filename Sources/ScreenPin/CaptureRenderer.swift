import AppKit
import CoreImage

enum Tool: String, Codable {
  case none, rect, roundedRect, ellipse, line, arrow, pen, highlighter, number, mosaic, blur, text
  case spotlight, highlightArea, redact
}
struct MarkStyle: Equatable {
  var color: NSColor = .systemRed
  var lineWidth: CGFloat = 3
  var fontSize: CGFloat = 18
  var dashed = false
  var doubleArrow = false
  var cornerRadius: CGFloat = 10
}
struct Mark: Equatable {
  var tool: Tool
  var a: NSPoint
  var b: NSPoint
  var text: String = ""
  var style = MarkStyle()
  var points: [CGPoint] = []

  func translated(dx: CGFloat, dy: CGFloat) -> Mark {
    var result = self
    result.a = CGPoint(x: a.x + dx, y: a.y + dy)
    result.b = CGPoint(x: b.x + dx, y: b.y + dy)
    result.points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
    return result
  }

  @MainActor var boundingBox: CGRect {
    CaptureRasterizer.boundingBox(of: self)
  }

  @MainActor func hitTest(_ point: CGPoint, tolerance: CGFloat = 7) -> Bool {
    let box = boundingBox
    guard box.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return false }
    switch tool {
    case .text, .number, .mosaic, .blur, .highlightArea, .redact: return true
    case .spotlight:
      return !box.insetBy(dx: tolerance, dy: tolerance).contains(point)
    case .rect, .roundedRect:
      return !box.insetBy(dx: tolerance, dy: tolerance).contains(point)
    case .ellipse:
      guard box.width > 0, box.height > 0 else { return true }
      let norm = hypot(
        (point.x - box.midX) / (box.width / 2), (point.y - box.midY) / (box.height / 2))
      return abs(norm - 1) <= tolerance / max(1, min(box.width, box.height) / 2)
    case .line, .arrow, .pen, .highlighter:
      let path = points.isEmpty ? [a, b] : points
      return zip(path, path.dropFirst()).contains { start, end in
        let vx = end.x - start.x
        let vy = end.y - start.y
        let length = vx * vx + vy * vy
        let t =
          length == 0
          ? 0 : max(0, min(1, ((point.x - start.x) * vx + (point.y - start.y) * vy) / length))
        return hypot(point.x - start.x - t * vx, point.y - start.y - t * vy) <= tolerance + style
          .lineWidth / 2
      }
    case .none: return false
    }
  }

  @MainActor func resized(to rect: CGRect) -> Mark {
    let box = boundingBox
    func transform(_ p: CGPoint) -> CGPoint {
      CGPoint(
        x: rect.minX + (box.width > 0 ? (p.x - box.minX) / box.width : 0) * rect.width,
        y: rect.minY + (box.height > 0 ? (p.y - box.minY) / box.height : 0) * rect.height)
    }
    var result = self
    result.a = transform(a)
    result.b = transform(b)
    result.points = points.map(transform)
    return result
  }
}

/// Only value snapshots and immutable source pixels cross the UI/worker boundary. In
/// particular, dynamic AppKit colors are resolved on the main actor before background
/// rasterization constructs its own color/font/path objects and thread-local context.
struct CaptureRenderSnapshot: Sendable {
  let source: CGImage
  let selection: CGRect
  let bounds: CGRect
  let marks: [MarkSnapshot]

  @MainActor init(source: CGImage, selection: CGRect, bounds: CGRect, marks: [Mark]) {
    self.source = source
    self.selection = selection
    self.bounds = bounds
    self.marks = marks.map(MarkSnapshot.init)
  }

  init(source: CGImage, project: ScreenPinProjectManifest) {
    self.source = source
    selection = project.selection.cgRect
    bounds = CGRect(x: 0, y: 0, width: project.canvasWidth, height: project.canvasHeight)
    marks = project.marks
  }

  nonisolated func render() -> CGImage? {
    guard !Task.isCancelled else { return nil }
    return autoreleasepool {
      let image = CaptureRasterizer.render(source: source, selection: selection, bounds: bounds,
        marks: marks.map(\.renderingMark))
      return Task.isCancelled ? nil : image
    }
  }
}

enum SelectionGeometry {
  static func rectangle(from a: CGPoint, to b: CGPoint, within bounds: CGRect) -> CGRect {
    CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
      .intersection(bounds)
  }
  static func constrainedRectangle(
    from a: CGPoint, to b: CGPoint, within bounds: CGRect, square: Bool
  ) -> CGRect {
    guard square else { return rectangle(from: a, to: b, within: bounds) }
    let sx: CGFloat = b.x >= a.x ? 1 : -1
    let sy: CGFloat = b.y >= a.y ? 1 : -1
    let maximumX = sx > 0 ? bounds.maxX - a.x : a.x - bounds.minX
    let maximumY = sy > 0 ? bounds.maxY - a.y : a.y - bounds.minY
    let side = max(0, min(max(abs(b.x - a.x), abs(b.y - a.y)), maximumX, maximumY))
    return rectangle(from: a, to: CGPoint(x: a.x + side * sx, y: a.y + side * sy), within: bounds)
  }
  static func pixels(for selection: CGRect, in bounds: CGRect, imageSize: CGSize) -> CGRect? {
    guard bounds.width > 0, bounds.height > 0 else { return nil }
    let s = selection.intersection(bounds)
    // A narrow, scaled-down editor can represent an entire tall image in <2 display
    // points. Its full image is still capturable; ordinary drag noise is rejected.
    guard !s.isNull, !s.isEmpty, s == bounds || (s.width >= 2 && s.height >= 2) else { return nil }
    let sx = imageSize.width / bounds.width
    let sy = imageSize.height / bounds.height
    return CGRect(
      x: (s.minX - bounds.minX) * sx, y: (bounds.maxY - s.maxY) * sy,
      width: s.width * sx, height: s.height * sy
    ).integral
      .intersection(CGRect(origin: .zero, size: imageSize))
  }
}

@MainActor
enum CaptureRenderer {
  static func blurred(_ sourceImage: CGImage, radius: CGFloat) -> CGImage? {
    CaptureRasterizer.blurred(sourceImage, radius: radius)
  }

  static func render(source: CGImage, selection: CGRect, bounds: CGRect, marks: [Mark]) -> CGImage? {
    CaptureRasterizer.render(source: source, selection: selection, bounds: bounds, marks: marks)
  }

  static func draw(_ mark: Mark) { CaptureRasterizer.draw(mark) }
  static func drawSpotlights(_ marks: [Mark], within bounds: CGRect) {
    CaptureRasterizer.drawSpotlights(marks, within: bounds)
  }
}

/// No views, windows, global AppKit appearance or mutable UI models are accessed here.
/// Drawing into a bitmap uses NSGraphicsContext.current, which is local to the current
/// thread. Each call owns its paths, fonts, colors and graphics state. CIContext itself
/// is immutable/thread-safe; individual CIFilters remain confined to a single call.
private enum CaptureRasterizer {
  private static let ciContext = CIContext(options: [.cacheIntermediates: false])

  static func boundingBox(of mark: Mark) -> CGRect {
    // Imported agent text and number badges keep their explicit pixel bounds in points.
    // This reuses the portable project geometry without adding incompatible archive fields.
    if (mark.tool == .text || mark.tool == .number), mark.points.count == 2 {
      return CGRect(x: min(mark.points[0].x, mark.points[1].x), y: min(mark.points[0].y, mark.points[1].y),
        width: abs(mark.points[1].x - mark.points[0].x), height: abs(mark.points[1].y - mark.points[0].y))
    }
    if mark.tool == .text {
      let size = (mark.text as NSString).size(withAttributes: [
        .font: NSFont.systemFont(ofSize: mark.style.fontSize, weight: .semibold)
      ])
      return CGRect(origin: mark.a, size: size)
    }
    if mark.tool == .number {
      let d = max(26, mark.style.fontSize * 1.7)
      return CGRect(x: mark.a.x - d / 2, y: mark.a.y - d / 2, width: d, height: d)
    }
    let all = mark.points.isEmpty ? [mark.a, mark.b] : mark.points
    let xs = all.map(\.x)
    let ys = all.map(\.y)
    return CGRect(
      x: xs.min() ?? mark.a.x, y: ys.min() ?? mark.a.y,
      width: (xs.max() ?? mark.b.x) - (xs.min() ?? mark.a.x),
      height: (ys.max() ?? mark.b.y) - (ys.min() ?? mark.a.y))
  }

  static func blurred(_ sourceImage: CGImage, radius: CGFloat) -> CGImage? {
    let source = CIImage(cgImage: sourceImage)
    let extent = source.extent
    guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
    filter.setValue(source.clampedToExtent(), forKey: kCIInputImageKey)
    filter.setValue(radius, forKey: kCIInputRadiusKey)
    guard let output = filter.outputImage else { return nil }
    return ciContext.createCGImage(output.cropped(to: extent), from: extent)
  }

  static func render(source: CGImage, selection: CGRect, bounds: CGRect, marks: [Mark]) -> CGImage?
  {
    guard
      let pixels = SelectionGeometry.pixels(
        for: selection, in: bounds,
        imageSize: CGSize(width: source.width, height: source.height)),
      let cropped = source.cropping(to: pixels)
    else { return nil }
    guard !marks.isEmpty else { return cropped }
    let selected = selection.intersection(bounds)
    guard
      let context = CGContext(
        data: nil, width: cropped.width, height: cropped.height,
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
    // Image effects are composited before the vector transform. Work only on each marked
    // rectangle so a small redaction on a Retina screenshot does not filter the whole image.
    // Keep one immutable source snapshot for all effects. Creating a full-size snapshot for
    // every mark made several small mosaic regions needlessly expensive and caused overlapping
    // marks to repeatedly degrade already-pixelated pixels.
    let imageEffects = marks.filter { $0.tool == .mosaic || $0.tool == .blur }
    let effectSource = imageEffects.isEmpty ? nil : context.makeImage()
    for mark in imageEffects {
      guard let effectSource else { break }
      applyImageEffect(
        mark, source: effectSource, in: context, selected: selected,
        pixelSize: CGSize(width: cropped.width, height: cropped.height))
    }
    context.scaleBy(
      x: CGFloat(cropped.width) / selected.width, y: CGFloat(cropped.height) / selected.height)
    context.translateBy(x: -selected.minX, y: -selected.minY)
    context.clip(to: selected)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    drawSpotlights(marks, within: selected)
    for mark in marks where ![Tool.mosaic, .blur, .spotlight, .redact].contains(mark.tool) { draw(mark) }
    // Redactions are always opaque and last, including after image effects and spotlight holes.
    for mark in marks where mark.tool == .redact { draw(mark) }
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }

  static func draw(_ mark: Mark) {
    mark.style.color.setStroke()
    let rect = CGRect(
      x: min(mark.a.x, mark.b.x), y: min(mark.a.y, mark.b.y),
      width: abs(mark.b.x - mark.a.x), height: abs(mark.b.y - mark.a.y))
    switch mark.tool {
    case .none, .spotlight: break
    case .highlightArea:
      mark.style.color.withAlphaComponent(0.28).setFill()
      NSBezierPath(rect: rect).fill()
    case .redact:
      mark.style.color.withAlphaComponent(1).setFill()
      NSBezierPath(rect: rect.integral).fill()
    case .rect, .roundedRect, .ellipse:
      let path: NSBezierPath
      switch mark.tool {
      case .ellipse: path = NSBezierPath(ovalIn: rect)
      case .roundedRect:
        path = NSBezierPath(roundedRect: rect, xRadius: mark.style.cornerRadius, yRadius: mark.style.cornerRadius)
      default: path = NSBezierPath(rect: rect)
      }
      configure(path, style: mark.style)
      path.stroke()
    case .line, .arrow:
      let angle = atan2(mark.b.y - mark.a.y, mark.b.x - mark.a.x)
      let path = NSBezierPath()
      path.move(to: mark.a)
      path.line(to: mark.b)
      if mark.tool == .arrow {
        arrowHead(path, at: mark.b, angle: angle)
        if mark.style.doubleArrow { arrowHead(path, at: mark.a, angle: angle + .pi) }
      }
      configure(path, style: mark.style)
      path.stroke()
    case .pen, .highlighter:
      guard let start = mark.points.first else { break }
      let path = NSBezierPath()
      path.move(to: start)
      for point in mark.points.dropFirst() { path.line(to: point) }
      if mark.tool == .highlighter {
        mark.style.color.withAlphaComponent(0.28).setStroke()
        path.lineWidth = max(10, mark.style.lineWidth * 4)
      } else {
        path.lineWidth = mark.style.lineWidth
      }
      path.lineCapStyle = .round
      path.lineJoinStyle = .round
      if mark.style.dashed { path.setLineDash([7, 5], count: 2, phase: 0) }
      path.stroke()
    case .number:
      mark.style.color.setFill()
      let d = max(26, mark.style.fontSize * 1.7)
      let badge = mark.points.count == 2 ? boundingBox(of: mark)
        : CGRect(x: mark.a.x - d / 2, y: mark.a.y - d / 2, width: d, height: d)
      NSBezierPath(ovalIn: badge).fill()
      let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: min(mark.style.fontSize, badge.height * 0.58,
          badge.width / CGFloat(max(1, mark.text.count)) * 1.3), weight: .bold),
        .foregroundColor: NSColor.white,
      ]
      let size = (mark.text as NSString).size(withAttributes: attributes)
      (mark.text as NSString).draw(
        at: CGPoint(x: badge.midX - size.width / 2, y: badge.midY - size.height / 2),
        withAttributes: attributes)
    case .mosaic, .blur:
      // Source-aware effects are applied in render(source:selection:bounds:marks:).
      break
    case .text:
      if mark.points.count == 2 {
        let box = boundingBox(of: mark)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: box).addClip()
        (mark.text as NSString).draw(with: box, options: [.usesLineFragmentOrigin], attributes: [
          .font: NSFont.systemFont(ofSize: mark.style.fontSize, weight: .regular),
          .foregroundColor: mark.style.color,
        ])
        NSGraphicsContext.restoreGraphicsState()
        break
      }
      (mark.text as NSString).draw(
        at: mark.a,
        withAttributes: [
          .font: NSFont.systemFont(ofSize: mark.style.fontSize, weight: .semibold),
          .foregroundColor: mark.style.color,
        ])
    }
  }

  /// Sequential subtractive clips produce the union of the clear regions. One even-odd
  /// path containing all holes would incorrectly darken overlaps between two spotlights.
  static func drawSpotlights(_ marks: [Mark], within bounds: CGRect) {
    let regions = marks.filter { $0.tool == .spotlight }.map { boundingBox(of: $0) }
    guard !regions.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    defer { context.restoreGState() }
    for rect in regions where rect.width > 0 && rect.height > 0 {
      context.addRect(bounds)
      context.addPath(CGPath(roundedRect: rect, cornerWidth: min(8, rect.width / 2),
                            cornerHeight: min(8, rect.height / 2), transform: nil))
      context.clip(using: .evenOdd)
    }
    context.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
    context.fill(bounds)
  }

  private static func configure(_ path: NSBezierPath, style: MarkStyle) {
    path.lineWidth = style.lineWidth
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    if style.dashed { path.setLineDash([7, 5], count: 2, phase: 0) }
  }

  private static func arrowHead(_ path: NSBezierPath, at point: CGPoint, angle: CGFloat) {
    for delta in [-CGFloat.pi / 6, CGFloat.pi / 6] {
      path.move(to: point)
      path.line(to: CGPoint(x: point.x - 14 * cos(angle + delta), y: point.y - 14 * sin(angle + delta)))
    }
  }

  private static func applyImageEffect(
    _ mark: Mark, source snapshot: CGImage, in context: CGContext, selected: CGRect,
    pixelSize: CGSize
  ) {
    let viewRect = CGRect(
      x: min(mark.a.x, mark.b.x), y: min(mark.a.y, mark.b.y),
      width: abs(mark.b.x - mark.a.x), height: abs(mark.b.y - mark.a.y)
    ).intersection(selected)
    guard !viewRect.isNull, viewRect.width >= 1, viewRect.height >= 1 else { return }
    let sx = pixelSize.width / selected.width
    let sy = pixelSize.height / selected.height
    let pixels = CGRect(
      x: (viewRect.minX - selected.minX) * sx,
      y: (viewRect.minY - selected.minY) * sy,
      width: viewRect.width * sx, height: viewRect.height * sy
    ).integral.intersection(CGRect(origin: .zero, size: pixelSize))
    // `pixels` is a Quartz drawing destination (bottom-left origin), while CGImage cropping uses
    // image pixel coordinates (top-left origin). Keep those spaces separate or a mark near the
    // bottom would pixelate colors sampled from the corresponding area near the top.
    let sourcePixels = CGRect(
      x: pixels.minX, y: pixelSize.height - pixels.maxY,
      width: pixels.width, height: pixels.height)
    guard pixels.width >= 2, pixels.height >= 2,
      let region = snapshot.cropping(to: sourcePixels)
    else { return }

    if mark.tool == .mosaic {
      let block = max(8, Int((12 * max(sx, sy)).rounded()))
      let tinyWidth = max(1, region.width / block)
      let tinyHeight = max(1, region.height / block)
      guard let tiny = CGContext(
        data: nil, width: tinyWidth, height: tinyHeight, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return }
      tiny.interpolationQuality = .low
      tiny.draw(region, in: CGRect(x: 0, y: 0, width: tinyWidth, height: tinyHeight))
      guard let pixelated = tiny.makeImage() else { return }
      context.saveGState()
      context.interpolationQuality = .none
      context.draw(pixelated, in: pixels)
      context.restoreGState()
    } else {
      guard let blurred = blurred(region, radius: max(5, 7 * max(sx, sy))) else { return }
      context.draw(blurred, in: pixels)
    }
  }
}
