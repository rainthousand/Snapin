import AppKit

struct PickedColor: Equatable, Sendable {
  let red: UInt8
  let green: UInt8
  let blue: UInt8
  let alpha: UInt8

  init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
  }

  var hex: String {
    String(format: "#%02X%02X%02X", red, green, blue)
  }

  @MainActor var color: NSColor {
    NSColor(
      srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
      blue: CGFloat(blue) / 255, alpha: CGFloat(alpha) / 255)
  }

  @MainActor init?(color: NSColor) {
    guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
    func byte(_ value: CGFloat) -> UInt8 {
      UInt8((min(1, max(0, value)) * 255).rounded())
    }
    self.init(
      red: byte(rgb.redComponent), green: byte(rgb.greenComponent),
      blue: byte(rgb.blueComponent), alpha: byte(rgb.alphaComponent))
  }
}

enum ScreenColorSampler {
  /// Samples the original captured pixels. AppKit view coordinates start at the bottom-left,
  /// while CGImage pixel coordinates start at the top-left.
  static func sample(_ image: CGImage, at point: CGPoint, in bounds: CGRect) -> PickedColor? {
    guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return nil }
    let scaleX = CGFloat(image.width) / bounds.width
    let scaleY = CGFloat(image.height) / bounds.height
    let x = min(image.width - 1, max(0, Int(floor((point.x - bounds.minX) * scaleX))))
    let yFromBottom = Int(floor((point.y - bounds.minY) * scaleY))
    let y = min(image.height - 1, max(0, image.height - 1 - yFromBottom))
    guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }

    var bytes = [UInt8](repeating: 0, count: 4)
    guard let context = CGContext(
      data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.interpolationQuality = .none
    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let alpha = bytes[3]
    guard alpha > 0 else { return PickedColor(red: 0, green: 0, blue: 0, alpha: 0) }
    // The context is premultiplied; recover straight sRGB components for a useful copied value.
    let unpremultiply: (UInt8) -> UInt8 = { component in
      UInt8(min(255, (Int(component) * 255 + Int(alpha) / 2) / Int(alpha)))
    }
    return PickedColor(
      red: unpremultiply(bytes[0]), green: unpremultiply(bytes[1]),
      blue: unpremultiply(bytes[2]), alpha: alpha)
  }
}

/// Native one-shot sampler for taking a color anywhere on any connected display. Keeping this
/// separate from screen capture avoids allocating full-screen images just to inspect one pixel.
@MainActor
final class SystemColorPicker {
  static let shared = SystemColorPicker()
  private var activeSampler: NSColorSampler?
  private var activeID: UUID?
  var isActive: Bool { activeSampler != nil }

  func begin() {
    guard activeSampler == nil else { return }
    let sampler = NSColorSampler()
    let id = UUID()
    activeSampler = sampler
    activeID = id
    sampler.show { [weak self] color in
      Task { @MainActor in
        guard let self, self.activeID == id else { return }
        self.activeSampler = nil
        self.activeID = nil
        guard let color, let picked = PickedColor(color: color) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(picked.hex, forType: .string)
        Feedback.show("已复制 \(picked.hex)")
      }
    }
  }
}
