// Finder positions and artwork share a point-based coordinate system from the top left.
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let width = 544, height = 272, titleBar = 32
let appX = 136, folderX = width - appX, iconY = 148, iconSize = 88
let canvas = CGRect(x: 0, y: 0, width: width, height: height)

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, alpha: CGFloat = 1) -> NSColor {
  NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
}

func render(scale: Int) -> NSBitmapImageRep {
  let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width * scale,
    pixelsHigh: height * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  bitmap.size = canvas.size
  NSGraphicsContext.saveGraphicsState()
  defer { NSGraphicsContext.restoreGraphicsState() }
  // AppKit has already installed a 2× CTM for a Retina representation of this point size.
  let context = NSGraphicsContext(bitmapImageRep: bitmap)!
  NSGraphicsContext.current = context
  context.shouldAntialias = true

  color(249, 249, 250).setFill()
  canvas.fill()

  let instruction = NSAttributedString(string: "将 Snapin 拖入「应用程序」", attributes: [
    .font: NSFont.systemFont(ofSize: 21, weight: .semibold),
    .foregroundColor: color(37, 39, 44),
  ])
  let textSize = instruction.size()
  instruction.draw(at: CGPoint(x: (canvas.width - textSize.width) / 2,
    y: canvas.height - 40 - textSize.height / 2))

  // Both native icons and their native filename labels sit inside this single surface.
  let tray = NSBezierPath(roundedRect: CGRect(x: 22.5, y: 22.5,
    width: canvas.width - 45, height: canvas.height - 98), xRadius: 21, yRadius: 21)
  NSGradient(starting: color(255, 255, 255), ending: color(236, 241, 248))!
    .draw(in: tray, angle: -16)
  color(103, 119, 143, alpha: 0.14).setStroke()
  tray.lineWidth = 1
  tray.stroke()

  let midX = CGFloat(appX + folderX) / 2
  let midY = canvas.height - CGFloat(iconY)
  let arrow = NSBezierPath()
  arrow.move(to: CGPoint(x: midX - 19, y: midY))
  arrow.line(to: CGPoint(x: midX + 18, y: midY))
  arrow.move(to: CGPoint(x: midX + 11, y: midY + 7))
  arrow.line(to: CGPoint(x: midX + 18, y: midY))
  arrow.line(to: CGPoint(x: midX + 11, y: midY - 7))
  arrow.lineWidth = 2.25
  arrow.lineCapStyle = .round
  arrow.lineJoinStyle = .round
  color(109, 123, 144).setStroke()
  arrow.stroke()
  context.flushGraphics()
  return bitmap
}

// Preserve the point size of each representation in the TIFF that Finder actually reads.
let representations = [1, 2].map(render)
let tiff = NSBitmapImageRep.representationOfImageReps(in: representations, using: .tiff,
  properties: [.compressionMethod: NSNumber(value: NSBitmapImageRep.TIFFCompression.lzw.rawValue)])!
try tiff.write(to: output.appendingPathComponent("background.tiff"), options: .atomic)
print(width, height + titleBar, iconSize, appX, folderX, iconY)
