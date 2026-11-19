import CoreGraphics
import Foundation
import SnapinAgentProtocol

enum AgentImageComposition {
  static func detached(_ image: CGImage, maximumBytes: Int) throws -> CGImage {
    let ctx = try context(image.width, image.height, maximumBytes: maximumBytes)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let result = ctx.makeImage() else { throw AgentError(code: .internalError, message: "Could not detach crop pixels.") }
    return result
  }
  static func validate(_ r: RectValue, width: Int, height: Int) throws {
    guard [r.x, r.y, r.width, r.height].allSatisfy(\.isFinite), r.x >= 0, r.y >= 0,
      r.width > 0, r.height > 0, r.x + r.width <= Double(width), r.y + r.height <= Double(height) else {
      throw AgentError(code: .invalidRequest, message: "Region must be inside the returned image, in top-left pixels.")
    }
  }

  private static func context(_ width: Int, _ height: Int, maximumBytes: Int) throws -> CGContext {
    guard width > 0, height > 0, max(width, height) <= 16_384,
      Double(width) * Double(height) <= min(6_000_000, Double(maximumBytes / 4)),
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      throw AgentError(code: .limitExceeded, message: "Composite image exceeds the memory budget.")
    }
    return context
  }

  static func combine(_ images: [CGImage], horizontal: Bool, gap: Int, maximumBytes: Int) throws -> CGImage {
    guard (2...3).contains(images.count), (0...128).contains(gap) else {
      throw AgentError(code: .invalidRequest, message: "Combine accepts 2–3 images and a gap of 0–128 pixels.")
    }
    let width = horizontal ? images.reduce(0) { $0 + $1.width } + gap * (images.count - 1) : images.map(\.width).max()!
    let height = horizontal ? images.map(\.height).max()! : images.reduce(0) { $0 + $1.height } + gap * (images.count - 1)
    let ctx = try context(width, height, maximumBytes: maximumBytes)
    ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    var offset = 0
    for image in images {
      try Task.checkCancellation()
      ctx.draw(image, in: CGRect(x: horizontal ? offset : 0,
        y: height - image.height - (horizontal ? 0 : offset), width: image.width, height: image.height))
      offset += (horizontal ? image.width : image.height) + gap
    }
    guard let result = ctx.makeImage() else { throw AgentError(code: .internalError, message: "Composition failed.") }
    return result
  }

  static func compare(_ before: CGImage, _ after: CGImage, threshold: Int,
    ignoreRegions: [RectValue], maximumBytes: Int) throws -> (CGImage, CaptureComparison) {
    guard before.width == after.width, before.height == after.height, (0...255).contains(threshold) else {
      throw AgentError(code: .invalidRequest, message: "Comparison requires equal image dimensions and threshold 0–255.")
    }
    let w = before.width, h = before.height
    for r in ignoreRegions { try validate(r, width: w, height: h) }
    let left = try context(w, h, maximumBytes: maximumBytes)
    let right = try context(w, h, maximumBytes: maximumBytes)
    left.draw(before, in: CGRect(x: 0, y: 0, width: w, height: h))
    right.draw(after, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let a = left.data?.assumingMemoryBound(to: UInt8.self),
      let b = right.data?.assumingMemoryBound(to: UInt8.self) else {
      throw AgentError(code: .internalError, message: "Could not compare pixels.")
    }
    // Row intervals avoid a per-pixel scan of every ignored region.
    var changed = 0, eligible = 0, minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
      if y % 64 == 0 { try Task.checkCancellation() }
      let intervals = ignoreRegions.filter { Double(y) >= floor($0.y) && Double(y) < ceil($0.y + $0.height) }
        .map { Int(floor($0.x))..<Int(ceil($0.x + $0.width)) }
        .sorted { $0.lowerBound < $1.lowerBound }
      var intervalIndex = 0
      for x in 0..<w {
        while intervalIndex < intervals.count && intervals[intervalIndex].upperBound <= x { intervalIndex += 1 }
        if intervalIndex < intervals.count && intervals[intervalIndex].contains(x) { continue }
        eligible += 1
        let i = y * w * 4 + x * 4
        let delta = max(max(abs(Int(a[i]) - Int(b[i])), abs(Int(a[i + 1]) - Int(b[i + 1]))),
          max(abs(Int(a[i + 2]) - Int(b[i + 2])), abs(Int(a[i + 3]) - Int(b[i + 3]))))
        guard delta > threshold else { continue }
        changed += 1; minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
        b[i] = 255; b[i + 1] = UInt8(Int(b[i + 1]) / 3); b[i + 2] = UInt8(Int(b[i + 2]) / 3); b[i + 3] = 255
      }
    }
    guard let image = right.makeImage() else { throw AgentError(code: .internalError, message: "Comparison rendering failed.") }
    let bounds: RectValue? = changed == 0 ? nil : .init(x: Double(minX), y: Double(minY),
      width: Double(maxX - minX + 1), height: Double(maxY - minY + 1))
    return (image, CaptureComparison(changedFraction: eligible == 0 ? 0 : Double(changed) / Double(eligible),
      changedBounds: bounds, threshold: threshold))
  }
}
