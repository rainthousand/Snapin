import CoreGraphics
import Foundation

/// Detect stationary edge bands, then let the existing matcher prove that the
/// remaining body really scrolls. Detection alone is never permission to stitch.
enum ScrollFixedEdges {
  struct Insets: Equatable, Sendable { let top: Int; let bottom: Int }
  static func detect(_ old: CGImage, _ new: CGImage) -> Insets? {
    guard old.width == new.width, old.height == new.height,
      let a = bytes(old), let b = bytes(new) else { return nil }
    let width = old.width, height = old.height
    func sameRow(_ y: Int) -> Bool {
      let samples = min(96, width)
      var error = 0
      for c in 0..<samples {
        let x = c * (width - 1) / max(1, samples - 1)
        let i = (y * width + x) * 4
        for channel in 0..<3 { error += abs(Int(a[i + channel]) - Int(b[i + channel])) }
      }
      return Double(error) / Double(samples * 3) <= 2
    }
    let limit = height / 3
    var top = 0, bottom = 0
    while top < limit, sameRow(top) { top += 1 }
    while bottom < limit, sameRow(height - bottom - 1) { bottom += 1 }
    guard top + bottom > 3, height - top - bottom >= 80 else { return nil }
    return Insets(top: top, bottom: bottom)
  }
  static func compose(body: CGImage, first: CGImage, latest: CGImage, insets: Insets,
    maxPixels: Int) -> CGImage? {
    let height = body.height + insets.top + insets.bottom
    guard body.width <= maxPixels / max(1, height),
      let context = CGContext(data: nil, width: body.width, height: height,
        bitsPerComponent: 8, bytesPerRow: body.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(body, in: CGRect(x: 0, y: insets.bottom, width: body.width, height: body.height))
    if insets.top > 0, let header = first.cropping(to: CGRect(x: 0, y: 0,
      width: first.width, height: insets.top)) {
      context.draw(header, in: CGRect(x: 0, y: height - insets.top, width: body.width, height: insets.top))
    }
    if insets.bottom > 0, let footer = latest.cropping(to: CGRect(x: 0,
      y: latest.height - insets.bottom, width: latest.width, height: insets.bottom)) {
      context.draw(footer, in: CGRect(x: 0, y: 0, width: body.width, height: insets.bottom))
    }
    return context.makeImage()
  }
  private static func bytes(_ image: CGImage) -> [UInt8]? {
    guard let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let data = context.data else { return nil }
    return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
      count: image.width * image.height * 4))
  }
}
