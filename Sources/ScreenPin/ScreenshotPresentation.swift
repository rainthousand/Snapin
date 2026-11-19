import CoreGraphics
import Foundation

enum ScreenshotBackground: String, Codable, Sendable, CaseIterable {
  case transparent, light, dark, blue
}

struct ScreenshotPresentationOptions: Codable, Sendable, Equatable {
  var padding: Int = 32
  var cornerRadius: Int = 14
  var shadowRadius: Int = 18
  var background: ScreenshotBackground = .transparent
}

enum ScreenshotPresentationRenderer {
  /// Adds presentation chrome without AppKit and is safe to run in a detached export task.
  static func render(_ source: CGImage, options: ScreenshotPresentationOptions) -> CGImage? {
    let padding = max(0, options.padding)
    let shadow = max(0, options.shadowRadius)
    let inset = padding + shadow
    let width = source.width + inset * 2
    let height = source.height + inset * 2
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    switch options.background {
    case .transparent: context.clear(canvas)
    case .light: context.setFillColor(CGColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)); context.fill(canvas)
    case .dark: context.setFillColor(CGColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1)); context.fill(canvas)
    case .blue: context.setFillColor(CGColor(red: 0.18, green: 0.34, blue: 0.72, alpha: 1)); context.fill(canvas)
    }
    let imageRect = CGRect(x: inset, y: inset, width: source.width, height: source.height)
    if shadow > 0 {
      context.saveGState()
      context.setShadow(offset: CGSize(width: 0, height: -4), blur: CGFloat(shadow),
        color: CGColor(gray: 0, alpha: 0.28))
      context.addPath(CGPath(roundedRect: imageRect, cornerWidth: CGFloat(options.cornerRadius),
        cornerHeight: CGFloat(options.cornerRadius), transform: nil))
      context.setFillColor(CGColor(gray: 1, alpha: 1))
      context.fillPath()
      context.restoreGState()
    }
    context.saveGState()
    let radius = CGFloat(max(0, options.cornerRadius))
    let path = CGPath(roundedRect: imageRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    context.addPath(path)
    context.clip()
    context.draw(source, in: imageRect)
    context.restoreGState()
    return context.makeImage()
  }
}
