// Native vector artwork for the Finder installation window, rendered at 1x and 2x.
// Keep text and placement in points, matching build-installer.sh's Finder icon coordinates.
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let size = CGSize(width: 720, height: 440)
for scale in [1, 2] {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
    pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  bitmap.size = size
  let context = NSGraphicsContext(bitmapImageRep: bitmap)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = context
  context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
  context.shouldAntialias = true

  let canvas = NSBezierPath(rect: CGRect(origin: .zero, size: size))
  NSGradient(starting: NSColor(white: 1, alpha: 1),
    ending: NSColor(white: 0.955, alpha: 1))!.draw(in: canvas, angle: -90)

  func text(_ value: String, top: CGFloat, font: NSFont, gray: CGFloat) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    (value as NSString).draw(in: CGRect(x: 32, y: size.height - top - 40,
      width: size.width - 64, height: 40), withAttributes: [
        .font: font, .foregroundColor: NSColor(white: gray, alpha: 1),
        .paragraphStyle: paragraph,
      ])
  }
  text("安装 Snapin", top: 44, font: .systemFont(ofSize: 28, weight: .semibold), gray: 0.14)
  text("将 Snapin 拖入「应用程序」", top: 91,
    font: .systemFont(ofSize: 14, weight: .regular), gray: 0.43)

  // Quiet landing areas; the actual draggable icons and filenames belong to Finder.
  for x: CGFloat in [180, 540] {
    let tile = NSBezierPath(roundedRect: CGRect(x: x - 76, y: 440 - 226 - 70,
      width: 152, height: 140), xRadius: 28, yRadius: 28)
    NSColor(white: 1, alpha: 0.75).setFill()
    tile.fill()
    NSColor(white: 0, alpha: 0.035).setStroke()
    tile.lineWidth = 1
    tile.stroke()
  }
  let arrow = NSBezierPath()
  let y: CGFloat = 440 - 226
  arrow.move(to: CGPoint(x: 336, y: y))
  arrow.line(to: CGPoint(x: 384, y: y))
  arrow.move(to: CGPoint(x: 376, y: y + 8))
  arrow.line(to: CGPoint(x: 384, y: y))
  arrow.line(to: CGPoint(x: 376, y: y - 8))
  arrow.lineWidth = 1.8
  arrow.lineCapStyle = .round
  arrow.lineJoinStyle = .round
  NSColor(white: 0.60, alpha: 1).setStroke()
  arrow.stroke()
  text("已安装？拖入后选择「替换」", top: 357,
    font: .systemFont(ofSize: 12, weight: .regular), gray: 0.53)
  context.flushGraphics()
  NSGraphicsContext.restoreGraphicsState()
  try bitmap.representation(using: .png, properties: [:])!.write(
    to: output.appendingPathComponent("installer-\(scale)x.png"))
}
