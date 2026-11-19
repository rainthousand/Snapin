import CoreGraphics
import Foundation

/// Track independently textured patches rather than correlating the whole screen.
/// Stationary browser chrome/sidebars vote for zero; they cannot drown out a
/// smaller scrolling article. Signed motion also handles trackpad backtracking.
enum ScrollTileTracker {
  struct Plane: Sendable {
    let width: Int
    let height: Int
    let scale: Double
    let pixels: [Double]

    private init(width: Int, height: Int, scale: Double, pixels: [Double]) {
      self.width = width; self.height = height; self.scale = scale; self.pixels = pixels
    }
    func highPass() -> Plane {
      var result = [Double](repeating: 0, count: pixels.count)
      guard width > 4, height > 4 else { return self }
      for y in 2..<(height - 2) {
        for x in 2..<(width - 2) {
          let i = y * width + x
          result[i] = pixels[i] - (pixels[i - 2] + pixels[i + 2]
            + pixels[i - 2 * width] + pixels[i + 2 * width]) / 4
        }
      }
      return Plane(width: width, height: height, scale: scale, pixels: result)
    }

    init?(_ image: CGImage) {
      scale = min(1, 480 / Double(image.width), 960 / Double(image.height))
      width = max(1, Int(Double(image.width) * scale))
      height = max(1, Int(Double(image.height) * scale))
      guard let context = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return nil }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      let bytes = data.assumingMemoryBound(to: UInt8.self)
      pixels = (0..<(width * height)).map {
        (Double(bytes[$0 * 4]) + 2 * Double(bytes[$0 * 4 + 1]) + Double(bytes[$0 * 4 + 2])) / 4
      }
    }
  }

  static func displacement(old: Plane, new: Plane, movingOnly: Bool = false) -> Double? {
    guard old.width == new.width, old.height == new.height,
      old.width >= 16, old.height >= 40 else { return nil }
    let patchWidth = min(24, old.width / 4)
    let patchHeight = min(18, old.height / 6)
    let search = Int(Double(old.height) * 0.72)
    var votes: [(delta: Double, row: Int)] = []
    var stationary = 0
    for row in 0..<7 {
      let y = row * (old.height - patchHeight) / 6
      for column in 0..<7 {
        if Task.isCancelled { return nil }
        let x = column * (old.width - patchWidth) / 6
        let lower = max(-search, -y), upper = min(search, old.height - patchHeight - y)
        var scores: [(Int, Double)] = []
        for delta in lower...upper {
          if movingOnly && delta == 0 { continue }
          let score = correlation(old, new, x: x, oldY: y + delta, newY: y,
            width: patchWidth, height: patchHeight, movingOnly: movingOnly)
          if score > 0.86 { scores.append((delta, score)) }
        }
        guard let best = scores.max(by: { $0.1 < $1.1 }), best.1 > (movingOnly ? 0.90 : 0.92),
          !scores.contains(where: { abs($0.0 - best.0) > 2 && $0.1 > best.1 - 0.035 }) else { continue }
        if best.0 == 0 { stationary += 1; continue }
        var fraction = 0.0
        if best.0 > lower, best.0 < upper {
          let before = correlation(old, new, x: x, oldY: y + best.0 - 1, newY: y,
            width: patchWidth, height: patchHeight, movingOnly: movingOnly)
          let after = correlation(old, new, x: x, oldY: y + best.0 + 1, newY: y,
            width: patchWidth, height: patchHeight, movingOnly: movingOnly)
          let denominator = 2 * (before - 2 * best.1 + after)
          if abs(denominator) > 0.00001 {
            fraction = max(-0.5, min(0.5, (before - after) / denominator))
          }
        }
        votes.append((Double(best.0) + fraction, row))
      }
    }
    let groups = votes.map { vote in votes.filter { abs($0.delta - vote.delta) < 1.5 } }
    if let consensus = groups.max(by: { $0.count < $1.count }), consensus.count >= 3,
      Set(consensus.map(\.row)).count >= 2 {
      let sorted = consensus.map(\.delta).sorted()
      let median = sorted[sorted.count / 2]
      // Two independently moving panes are not one document.
      if groups.contains(where: { group in
        group.count >= max(3, consensus.count / 2) && abs(group[0].delta - median) > 3
      }) { return nil }
      return median / old.scale
    }
    if !movingOnly {
      if let moving = displacement(old: old.highPass(), new: new.highPass(), movingOnly: true) {
        return moving
      }
    }
    return stationary >= 5 ? 0 : nil
  }

  private static func correlation(_ a: Plane, _ b: Plane, x: Int, oldY: Int,
    newY: Int, width: Int, height: Int, movingOnly: Bool) -> Double {
    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
    for r in stride(from: 0, to: height, by: 2) {
      for c in stride(from: 0, to: width, by: 2) {
        let ia = (oldY + r) * a.width + x + c
        let ib = (newY + r) * b.width + x + c
        if movingOnly && (abs(a.pixels[ia] - b.pixels[ia]) < 3
          || abs(a.pixels[ib] - b.pixels[ib]) < 3) { continue }
        let va = a.pixels[ia]
        let vb = b.pixels[ib]
        sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb; n += 1
      }
    }
    guard n >= 16 else { return -1 }
    let av = saa - sa * sa / n, bv = sbb - sb * sb / n
    guard av / n > 16, bv / n > 16 else { return -1 }
    return (sab - sa * sb / n) / sqrt(av * bv)
  }
}
