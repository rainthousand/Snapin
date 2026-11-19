import AppKit

/// Explicit --demo launch only. Contains no screen content or permission calls.
@MainActor
enum DemoCapture {
  static func image(size: CGSize, scale: CGFloat) -> CGImage? {
    guard
      let context = CGContext(
        data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.scaleBy(x: scale, y: scale)
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(origin: .zero, size: size))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let title: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black,
    ]
    ("Snapin OCR 12345" as NSString).draw(
      at: CGPoint(x: 100, y: size.height - 220), withAttributes: title)
    ("中文识别测试 · 框选后点击 OCR" as NSString).draw(
      at: CGPoint(x: 100, y: size.height - 300), withAttributes: title)
    ("合成演示图片 · 没有读取真实屏幕" as NSString).draw(
      at: CGPoint(x: 100, y: size.height - 390),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.gray,
      ])
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }
}
