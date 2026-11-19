import CoreGraphics
import Foundation

/// A subpixel-tolerant fallback for composited text during smooth scrolling.
/// Correlation removes the influence of large flat backgrounds; a small vertical
/// blur tolerates rasterization phase changes without accepting missing content.
enum ScrollMotionMatcher {
  struct Plane {
    let width: Int
    let height: Int
    let values: [Double]
    private init(width: Int, height: Int, values: [Double]) {
      self.width = width; self.height = height; self.values = values
    }
    func highPass() -> Plane {
      var result = [Double](repeating: 0, count: values.count)
      guard width > 4, height > 4 else { return self }
      for y in 2..<(height - 2) {
        for x in 2..<(width - 2) {
          let i = y * width + x
          result[i] = values[i] - (values[i - 2] + values[i + 2]
            + values[i - 2 * width] + values[i + 2 * width]) / 4
        }
      }
      return Plane(width: width, height: height, values: result)
    }
    init?(_ image: CGImage) {
      width = min(160, image.width)
      height = image.height
      guard let context = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let bytes = context.data else { return nil }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      let data = bytes.assumingMemoryBound(to: UInt8.self)
      var gray = [Double](repeating: 0, count: width * height)
      for i in gray.indices {
        gray[i] = (Double(data[i * 4]) + Double(data[i * 4 + 1]) * 2 + Double(data[i * 4 + 2])) / 4
      }
      var blurred = gray
      if height > 2 {
        for y in 1..<(height - 1) {
          for x in 0..<width {
            let i = y * width + x
            blurred[i] = (gray[i - width] + 2 * gray[i] + gray[i + width]) / 4
          }
        }
      }
      values = blurred
    }
  }

  static func displacement(old: Plane, new: Plane, minimum: Int, movingOnly: Bool = false) -> Double? {
    guard old.width == new.width, old.height == new.height, old.height > minimum else { return nil }
    var candidates: [(overlap: Int, score: Double)] = []
    for overlap in minimum...old.height {
      if overlap % 32 == 0 && Task.isCancelled { return nil }
      if movingOnly && overlap == old.height { continue }
      guard correlation(old, new, overlap: overlap, rows: 24, cols: 32, movingOnly: movingOnly)
        > (movingOnly ? 0.8 : 0.92) else { continue }
      let score = correlation(old, new, overlap: overlap, rows: 160, cols: 160, movingOnly: movingOnly)
      if score > (movingOnly ? 0.88 : 0.975) { candidates.append((overlap, score)) }
    }
    guard let best = candidates.max(by: { $0.score < $1.score }) else { return nil }
    guard !candidates.contains(where: {
      abs($0.overlap - best.overlap) > 2 && $0.score > best.score - (movingOnly ? 0.025 : 0.008)
    }) else { return nil }
    var subpixel = 0.0
    if best.overlap > minimum, best.overlap < old.height {
      let before = correlation(old, new, overlap: best.overlap - 1, rows: 160, cols: 160, movingOnly: movingOnly)
      let after = correlation(old, new, overlap: best.overlap + 1, rows: 160, cols: 160, movingOnly: movingOnly)
      let denominator = 2 * (before - 2 * best.score + after)
      if abs(denominator) > 0.000001 {
        subpixel = max(-0.5, min(0.5, (before - after) / denominator))
      }
    }
    return Double(old.height - best.overlap) - subpixel
  }

  /// A fast forward flick after reviewing can skip most of a viewport. The
  /// normal tracker deliberately requires broad overlap; only the committed
  /// document frontier is eligible for this narrower, unambiguous seam.
  static func narrowFrontierAdvance(from old: Plane, to new: Plane) -> Double? {
    guard old.width == new.width, old.height == new.height else { return nil }
    let minimum = max(48, (old.height + 9) / 10)
    let normalMinimum = max(40, old.height / 4)
    guard minimum < normalMinimum else { return nil }
    // Plane construction vertically filters neighbouring pixels. Omit both
    // viewport boundaries, which have different neighbours after scrolling.
    func bandScore(_ length: Int, oldStart: Int, newStart: Int, fine: Bool = false) -> Double {
      correlation(old, new, overlap: length - 4, rows: fine ? 120 : 24, cols: fine ? 128 : 32,
        oldStart: oldStart + 2, newStart: newStart + 2)
    }
    var best: (overlap: Int, score: Double)?
    var firstCandidate: Int?
    for overlap in minimum..<normalMinimum {
      if Task.isCancelled { return nil }
      let start = old.height - overlap
      guard bandScore(overlap, oldStart: start, newStart: 0) > 0.97 else { continue }
      let score = bandScore(overlap, oldStart: start, newStart: 0, fine: true)
      guard score > 0.994 else { continue }
      if let firstCandidate, overlap - firstCandidate > 2 { return nil }
      firstCandidate = firstCandidate ?? overlap
      if score > (best?.score ?? 0) { best = (overlap, score) }
    }
    guard let overlap = best?.overlap else { return nil }
    let tail = old.height - overlap
    // A repeated banner or table stripe can look perfect at the seam even
    // when whole viewports do not match. The actual band must be unique in
    // BOTH viewports, including positions far from the seam.
    for start in 0...tail {
      if Task.isCancelled { return nil }
      if start < tail - 2, bandScore(overlap, oldStart: start, newStart: 0) > 0.97 { return nil }
      if start > 2, bandScore(overlap, oldStart: tail, newStart: start) > 0.97 { return nil }
    }
    return Double(tail)
  }

  static func correlation(_ a: Plane, _ b: Plane, overlap: Int, rows: Int, cols: Int,
    movingOnly: Bool = false, oldStart: Int? = nil, newStart: Int = 0) -> Double {
    let rows = min(rows, overlap), cols = min(cols, a.width)
    var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0
    var count = 0.0
    var activeRows = 0
    for r in 0..<rows {
      var rowActive = false
      let y = r * (overlap - 1) / max(1, rows - 1)
      for c in 0..<cols {
        let x = c * (a.width - 1) / max(1, cols - 1)
        let ia = ((oldStart ?? a.height - overlap) + y) * a.width + x
        let ib = (newStart + y) * b.width + x
        if movingOnly && (abs(a.values[ia] - b.values[ia]) < 3
          || abs(a.values[ib] - b.values[ib]) < 3) { continue }
        let va = a.values[ia]
        let vb = b.values[ib]
        count += 1
        rowActive = true
        sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb
      }
      if rowActive { activeRows += 1 }
    }
    guard count >= 48, activeRows >= min(8, rows) else { return -1 }
    let varianceA = saa - sa * sa / count, varianceB = sbb - sb * sb / count
    guard varianceA / count > 4, varianceB / count > 4 else { return -1 }
    return (sab - sa * sb / count) / sqrt(varianceA * varianceB)
  }
}
