import CoreGraphics
import CoreImage
import CoreText
import Foundation
import SnapinAgentProtocol

/// Core Graphics/Core Text counterpart to the AppKit human editor renderer. Avoids invoking
/// NSGraphicsContext and MainActor CaptureRenderer while an agent renders a large screenshot.
enum AgentEditRenderer {
  static func render(source: CGImage, annotations: [CaptureAnnotation]) throws -> CGImage {
    guard !annotations.isEmpty else { return source }
    let width = source.width, height = source.height
    guard let context = CGContext(data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: 0,
      space: (source.colorSpace?.model == .rgb ? source.colorSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      throw AgentError(code: .internalError, message: "Could not allocate annotation renderer.")
    }
    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    let imageContext = annotations.contains(where: { $0.kind == .blur || $0.kind == .mosaic })
      ? CIContext(options: [.cacheIntermediates: false]) : nil
    func point(_ value: PointValue) -> CGPoint { CGPoint(x: value.x, y: Double(height) - value.y) }
    func rect(_ value: RectValue) -> CGRect {
      CGRect(x: value.x, y: Double(height) - value.y - value.height, width: value.width, height: value.height)
    }
    // Opaque redactions always composite last, regardless of insertion/update ordering.
    // Later blur/mosaic must never sample the original and reveal a redacted rectangle.
    let effects = annotations.filter { $0.kind == .mosaic || $0.kind == .blur }
    let spotlights = annotations.filter { $0.kind == .spotlight }
    let vectors = annotations.filter { ![CaptureAnnotationKind.redact, .mosaic, .blur, .spotlight].contains($0.kind) }
    for annotation in effects + spotlights.prefix(1) + vectors + annotations.filter({ $0.kind == .redact }) {
      try Task.checkCancellation()
      context.saveGState()
      defer { context.restoreGState() }
      let color = cgColor(annotation.color)
      context.setStrokeColor(color); context.setFillColor(color)
      context.setLineWidth(annotation.lineWidth)
      context.setLineCap(.round); context.setLineJoin(.round)
      let box = annotation.rect.map(rect)
      switch annotation.kind {
      case .spotlight:
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        // Clip each hole separately so overlapping spotlights stay clear (union, not XOR).
        for region in spotlights.compactMap(\.rect).map(rect) {
          context.addRect(canvas)
          context.addPath(CGPath(roundedRect: region, cornerWidth: min(8, region.width / 2),
                                cornerHeight: min(8, region.height / 2), transform: nil))
          context.clip(using: .evenOdd)
        }
        context.setFillColor(CGColor(gray: 0, alpha: 0.38))
        context.fill(canvas)
      case .number:
        if let box, let text = annotation.text {
          context.fillEllipse(in: box)
          let font = CTFontCreateWithName(".AppleSystemUIFont-Bold" as CFString,
            min(annotation.fontSize, box.height * 0.58, box.width / CGFloat(max(1, text.count)) * 1.3), nil)
          let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
          ]))
          let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
          context.textPosition = CGPoint(x: box.midX - ink.midX, y: box.midY - ink.midY)
          CTLineDraw(line, context)
        }
      case .rect:
        if let box { context.stroke(box) }
      case .roundedRect:
        if let box {
          let radius = min(10, min(box.width, box.height) / 2)
          context.addPath(CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil))
          context.strokePath()
        }
      case .ellipse:
        if let box { context.strokeEllipse(in: box) }
      case .highlight:
        if let box { context.setAlpha(0.28); context.fill(box) }
      case .redact:
        // Solid opacity is mandatory. Blur and mosaic are presentation effects, not secure redaction.
        if let box { context.setAlpha(1); context.fill(box.integral) }
      case .line, .arrow:
        if let from = annotation.start, let to = annotation.end {
          let a = point(from), b = point(to)
          context.move(to: a); context.addLine(to: b)
          if annotation.kind == .arrow {
            let angle = atan2(b.y - a.y, b.x - a.x)
            let length = max(12, annotation.lineWidth * 3)
            for offset in [-Double.pi / 6, Double.pi / 6] {
              context.move(to: b)
              context.addLine(to: CGPoint(x: b.x - cos(angle + offset) * length,
                                          y: b.y - sin(angle + offset) * length))
            }
          }
          context.strokePath()
        }
      case .text:
        if let box, let text = annotation.text {
          let font = CTFontCreateWithName(".AppleSystemUIFont" as CFString, annotation.fontSize, nil)
          let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
          ])
          context.clip(to: box)
          let setter = CTFramesetterCreateWithAttributedString(attributed)
          let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0),
            CGPath(rect: box, transform: nil), nil)
          CTFrameDraw(frame, context)
        }
      case .mosaic, .blur:
        try autoreleasepool {
        guard let requested = annotation.rect, let box,
          let cropped = source.cropping(to: CGRect(x: requested.x, y: requested.y,
            width: requested.width, height: requested.height).integral) else {
          throw AgentError(code: .internalError, message: "Could not crop image effect region.")
        }
        let input = CIImage(cgImage: cropped)
        let output: CIImage
        if annotation.kind == .blur {
          output = input.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 10])
        } else {
          output = input.applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: 12])
        }
        guard let filtered = imageContext?.createCGImage(output.cropped(to: input.extent), from: input.extent) else {
          throw AgentError(code: .internalError, message: "Image effect rendering failed.")
        }
        context.draw(filtered, in: box)
        }
      }
    }
    guard let image = context.makeImage() else {
      throw AgentError(code: .internalError, message: "Could not finish annotation rendering.")
    }
    return image
  }

  private static func cgColor(_ hex: String) -> CGColor {
    let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0xFF3B30
    return CGColor(red: CGFloat((rgb >> 16) & 255) / 255,
                   green: CGFloat((rgb >> 8) & 255) / 255,
                   blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }
}
