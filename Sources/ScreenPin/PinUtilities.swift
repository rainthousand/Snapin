import AppKit
import UniformTypeIdentifiers

enum PinImageTransform {
  static func render(
    _ source: CGImage, rotation degrees: CGFloat = 0, flipX: Bool = false,
    flipY: Bool = false
  ) -> CGImage? {
    let quarterTurn = Int(abs(degrees).rounded()).isMultiple(of: 180) == false
    let width = quarterTurn ? source.height : source.width
    let height = quarterTurn ? source.width : source.height
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: source.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
    context.rotate(by: degrees * .pi / 180)
    context.scaleBy(x: flipX ? -1 : 1, y: flipY ? -1 : 1)
    context.draw(source, in: CGRect(
      x: -CGFloat(source.width) / 2, y: -CGFloat(source.height) / 2,
      width: CGFloat(source.width), height: CGFloat(source.height)))
    return context.makeImage()
  }
}

@MainActor
enum PinImport {
  static func canImport(_ pasteboard: NSPasteboard) -> Bool {
    pasteboard.canReadObject(forClasses: [NSImage.self, NSURL.self, NSString.self])
  }

  static func images(from pasteboard: NSPasteboard) -> [NSImage] {
    var result: [NSImage] = []
    // Read encoded pasteboard payloads first. Asking AppKit for NSImage objects up front may
    // decompress attacker-controlled dimensions before we can enforce the pixel budget.
    for item in pasteboard.pasteboardItems ?? [] where result.count < 24 {
      let imageType = item.types.first { type in
        UTType(type.rawValue)?.conforms(to: .image) == true
      }
      guard let imageType, let data = item.data(forType: imageType),
        ImportedContentLimits.acceptsImage(data: data),
        let image = NSImage(data: data), image.isValid,
        ImportedContentLimits.acceptsImage(image)
      else { continue }
      result.append(image)
    }
    if let urls = pasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
      for url in urls where result.count < 24 {
        guard ImportedContentLimits.acceptsImage(at: url) else { continue }
        if let image = NSImage(contentsOf: url), image.isValid,
          ImportedContentLimits.acceptsImage(image) { result.append(image) }
      }
    }
    if result.isEmpty, let value = pasteboard.string(forType: .string)?
      .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
      result.append(color(from: value).map(colorImage) ?? textImage(value))
    }
    return result
  }

  static func color(from text: String) -> NSColor? {
    var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard value.first == "#" else { return nil }
    value.removeFirst()
    if value.count == 3 { value = value.map { "\($0)\($0)" }.joined() }
    guard value.count == 6 || value.count == 8, let rgba = UInt64(value, radix: 16) else { return nil }
    let hasAlpha = value.count == 8
    return NSColor(
      red: CGFloat((rgba >> (hasAlpha ? 24 : 16)) & 0xff) / 255,
      green: CGFloat((rgba >> (hasAlpha ? 16 : 8)) & 0xff) / 255,
      blue: CGFloat((rgba >> (hasAlpha ? 8 : 0)) & 0xff) / 255,
      alpha: hasAlpha ? CGFloat(rgba & 0xff) / 255 : 1)
  }

  private static func colorImage(_ color: NSColor) -> NSImage {
    let size = CGSize(width: 240, height: 160)
    let image = NSImage(size: size)
    image.lockFocus(); color.setFill(); NSBezierPath(roundedRect: CGRect(origin: .zero, size: size),
      xRadius: 16, yRadius: 16).fill(); image.unlockFocus()
    return image
  }

  private static func textImage(_ text: String) -> NSImage {
    let limited = String(text.prefix(4000))
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.labelColor,
    ]
    let constraint = CGSize(width: 520, height: 2000)
    let measured = (limited as NSString).boundingRect(with: constraint,
      options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
    let size = CGSize(width: max(180, ceil(measured.width) + 40),
      height: max(72, ceil(measured.height) + 40))
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.windowBackgroundColor.setFill(); CGRect(origin: .zero, size: size).fill()
    (limited as NSString).draw(in: CGRect(x: 20, y: 20, width: size.width - 40,
      height: size.height - 40), withAttributes: attributes)
    image.unlockFocus()
    return image
  }
}
