// Original Snapin icon artwork. AppKit vector paths keep the source editable and reproducible.
// swift scripts/render-icon.swift Resources/AppIcon.png
import AppKit

let destination = CommandLine.arguments[1]
let dimension = 1024
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: dimension,
  pixelsHigh: dimension, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high
context.shouldAntialias = true

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
  NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
    green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func rounded(_ rect: CGRect, _ radius: CGFloat) -> NSBezierPath {
  NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}
func gradient(_ path: NSBezierPath, _ top: UInt32, _ bottom: UInt32) {
  NSGradient(starting: color(top), ending: color(bottom))!.draw(in: path, angle: -90)
}
func shadow(_ blur: CGFloat, _ y: CGFloat, _ opacity: CGFloat, draw: () -> Void) {
  NSGraphicsContext.saveGraphicsState()
  let shadow = NSShadow()
  shadow.shadowColor = color(0x000000, opacity)
  shadow.shadowBlurRadius = blur
  shadow.shadowOffset = CGSize(width: 0, height: y)
  shadow.set()
  draw()
  NSGraphicsContext.restoreGraphicsState()
}

// A quiet pearl tile; translucent pixels outside the silhouette remain truly transparent.
let tile = rounded(CGRect(x: 80, y: 90, width: 864, height: 864), 192)
shadow(20, -9, 0.20) { color(0xEFEFEF).setFill(); tile.fill() }
gradient(tile, 0xFDFDFD, 0xE6E6E6)
let rim = rounded(CGRect(x: 83, y: 93, width: 858, height: 858), 189)
color(0xFFFFFF, 0.85).setStroke(); rim.lineWidth = 3; rim.stroke()

// Two restrained layers convey the screenshot / pin relationship, with one dominant glyph.
let back = rounded(CGRect(x: 304, y: 336, width: 386, height: 314), 54)
shadow(18, -12, 0.14) { color(0x555555).setFill(); back.fill() }
gradient(back, 0x666666, 0x333333)
let front = rounded(CGRect(x: 356, y: 390, width: 386, height: 314), 54)
shadow(26, -14, 0.20) { color(0xF0F0F0).setFill(); front.fill() }
gradient(front, 0xFAFAFA, 0xD8D8D8)
color(0xFFFFFF, 0.85).setStroke(); front.lineWidth = 3; front.stroke()

// The four corners form the capture symbol. Soft joins, deliberate gaps and no tiny details.
let mark = NSBezierPath()
let left: CGFloat = 253, right: CGFloat = 773, bottom: CGFloat = 294, top: CGFloat = 756
let reach: CGFloat = 86, radius: CGFloat = 30
mark.move(to: CGPoint(x: left, y: top - reach))
mark.line(to: CGPoint(x: left, y: top - radius))
mark.curve(to: CGPoint(x: left + radius, y: top),
  controlPoint1: CGPoint(x: left, y: top - 10), controlPoint2: CGPoint(x: left + 10, y: top))
mark.line(to: CGPoint(x: left + reach, y: top))
mark.move(to: CGPoint(x: right - reach, y: top))
mark.line(to: CGPoint(x: right - radius, y: top))
mark.curve(to: CGPoint(x: right, y: top - radius),
  controlPoint1: CGPoint(x: right - 10, y: top), controlPoint2: CGPoint(x: right, y: top - 10))
mark.line(to: CGPoint(x: right, y: top - reach))
mark.move(to: CGPoint(x: right, y: bottom + reach))
mark.line(to: CGPoint(x: right, y: bottom + radius))
mark.curve(to: CGPoint(x: right - radius, y: bottom),
  controlPoint1: CGPoint(x: right, y: bottom + 10), controlPoint2: CGPoint(x: right - 10, y: bottom))
mark.line(to: CGPoint(x: right - reach, y: bottom))
mark.move(to: CGPoint(x: left + reach, y: bottom))
mark.line(to: CGPoint(x: left + radius, y: bottom))
mark.curve(to: CGPoint(x: left, y: bottom + radius),
  controlPoint1: CGPoint(x: left + 10, y: bottom), controlPoint2: CGPoint(x: left, y: bottom + 10))
mark.line(to: CGPoint(x: left, y: bottom + reach))
mark.lineWidth = 37
mark.lineCapStyle = .round
mark.lineJoinStyle = .round
color(0x222222).setStroke(); mark.stroke()

context.flushGraphics()
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: destination))
