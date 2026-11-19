import CoreGraphics
import Foundation

/// Downward-only scrolling. Call from UI with immutable capture frames.
/// The actor owns the expensive pixel work, keeping it off the main actor.
actor ScrollStitcher {
  struct Config: Sendable {
    var trimTop = 0
    var trimBottom = 0
    var maxFrames = 30
    var maxPixels = 80_000_000
    var minOverlap = 40
  }
  enum Failure: Error, Equatable, Sendable {
    case invalidCrop, dimensionsChanged, noOverlap, ambiguousOverlap, limitReached, rendering,
      cancelled
    var message: String {
      switch self {
      case .invalidCrop: "固定区域裁剪过大，或图片尺寸无效"
      case .dimensionsChanged: "截图尺寸已变化，请保持选区与页面缩放不变"
      case .noOverlap: "未找到重叠内容，请向下少滚动一些，避免横向移动或动态内容"
      case .ambiguousOverlap: "重复或空白内容无法可靠对齐，请换一个滚动位置"
      case .limitReached: "已达到长截图帧数或像素上限，请先完成当前截图"
      case .rendering: "无法处理截图像素"
      case .cancelled: "已取消拼接"
      }
    }
  }
  enum Outcome: Sendable {
    case appended(image: CGImage, frameCount: Int, overlap: Int)
    case duplicate
    /// Visible content changed, but no whole pixel of downward motion is available.
    case noMovement
    case rejected(Failure)
  }
  private let config: Config
  private var previous: Pixels?
  private var combined: CGImage?
  private var frameCount = 0
  private var motionRemainder = 0.0
  // One-level undo retains one source frame, not a full history of long bitmaps.
  private var undoState: (previous: Pixels, height: Int, count: Int, remainder: Double)?
  init(config: Config = Config()) { self.config = config }

  func undo() -> Outcome? {
    guard let undoState, let combined,
      let image = combined.cropping(to: CGRect(x: 0, y: 0,
        width: combined.width, height: undoState.height)) else { return nil }
    previous = undoState.previous
    self.combined = image
    frameCount = undoState.count
    motionRemainder = undoState.remainder
    self.undoState = nil
    return .appended(image: image, frameCount: frameCount, overlap: 0)
  }

  func append(_ frame: CGImage) -> Outcome {
    guard !Task.isCancelled else { return .rejected(.cancelled) }
    guard config.trimTop >= 0, config.trimBottom >= 0,
      config.trimBottom < frame.height,
      config.trimTop < frame.height - config.trimBottom,
      frame.width > 0, frame.height > 0,
      frame.width <= config.maxPixels / frame.height
    else { return .rejected(.invalidCrop) }
    let height = frame.height - config.trimTop - config.trimBottom
    guard
      let crop = frame.cropping(
        to: CGRect(x: 0, y: config.trimTop, width: frame.width, height: height)),
      let pixels = Pixels(crop)
    else { return .rejected(.rendering) }
    guard let previous, let combined else {
      guard config.maxFrames > 0 else { return .rejected(.limitReached) }
      self.previous = pixels
      self.combined = crop
      frameCount = 1
      return .appended(image: crop, frameCount: 1, overlap: 0)
    }
    guard previous.width == pixels.width, previous.height == pixels.height else {
      return .rejected(.dimensionsChanged)
    }
    // A sparse/average comparison can miss a new line or a small changed control.
    // Only byte-identical frames are duplicates; uncertain matches must be rejected.
    if previous.bytes == pixels.bytes { return .duplicate }
    guard frameCount < config.maxFrames else { return .rejected(.limitReached) }
    let minimum = max(8, config.minOverlap)
    guard height > minimum else { return .rejected(.noOverlap) }
    var candidates: [(Int, Double)] = []
    for overlap in minimum..<height {
      if overlap % 64 == 0 && Task.isCancelled { return .rejected(.cancelled) }
      guard difference(previous, pixels, overlap: overlap, coarse: true) < 10 else { continue }
      let score = difference(previous, pixels, overlap: overlap)
      if score < 2.5 { candidates.append((overlap, score)) }
    }
    var displacement: Double?
    var failure = Failure.noOverlap
    if let exact = candidates.min(by: { $0.1 < $1.1 }) {
      if candidates.contains(where: { abs($0.0 - exact.0) > 2 && $0.1 < exact.1 + 0.3 }) {
        failure = .ambiguousOverlap
      } else if difference(previous, pixels, overlap: exact.0, verification: true) < 2.5 {
        displacement = Double(height - exact.0)
      }
    }
    // Smooth scrolling changes glyph rasterization even when the same content
    // overlaps. Do not require byte-aligned text to become stationary first.
    if displacement == nil, let oldPlane = ScrollMotionMatcher.Plane(previous.image),
      let newPlane = ScrollMotionMatcher.Plane(crop) {
      displacement = ScrollMotionMatcher.displacement(old: oldPlane, new: newPlane, minimum: minimum)
      if displacement == nil || displacement! < 0.5 {
        if let moving = ScrollMotionMatcher.displacement(old: oldPlane.highPass(),
          new: newPlane.highPass(), minimum: minimum, movingOnly: true) {
          displacement = moving
        }
      }
    }
    guard let displacement else { return .rejected(failure) }
    let addition = Int((displacement + motionRemainder).rounded())
    guard addition > 0 else { return .noMovement }
    let overlap = height - addition
    guard overlap >= minimum else { return .rejected(.noOverlap) }
    let outputHeight = combined.height + addition
    guard outputHeight > 0, pixels.width <= config.maxPixels / outputHeight else {
      return .rejected(.limitReached)
    }
    guard
      let tail = crop.cropping(to: CGRect(x: 0, y: overlap, width: pixels.width, height: addition)),
      let context = CGContext(
        data: nil, width: pixels.width, height: outputHeight, bitsPerComponent: 8,
        bytesPerRow: pixels.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return .rejected(.rendering) }
    context.draw(
      combined, in: CGRect(x: 0, y: addition, width: pixels.width, height: combined.height))
    context.draw(tail, in: CGRect(x: 0, y: 0, width: pixels.width, height: addition))
    guard let result = context.makeImage() else { return .rejected(.rendering) }
    guard !Task.isCancelled else { return .rejected(.cancelled) }
    undoState = (previous, combined.height, frameCount, motionRemainder)
    motionRemainder += displacement - Double(addition)
    self.previous = pixels
    self.combined = result
    frameCount += 1
    return .appended(image: result, frameCount: frameCount, overlap: overlap)
  }

  private struct Pixels {
    let image: CGImage
    let width: Int
    let height: Int
    let bytes: [UInt8]
    init?(_ image: CGImage) {
      self.image = image
      width = image.width
      height = image.height
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return nil }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      guard let data = context.data else { return nil }
      bytes = Array(
        UnsafeBufferPointer(
          start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }
  }
  private func difference(_ old: Pixels, _ new: Pixels, overlap: Int, verification: Bool = false,
    coarse: Bool = false)
    -> Double
  {
    let rows = min(coarse ? 6 : verification ? 256 : 32, overlap)
    let cols = min(coarse ? 12 : verification ? 320 : 80, old.width)
    var total = 0
    for sampleY in 0..<rows {
      let y = sampleY * (overlap - 1) / max(1, rows - 1)
      for sampleX in 0..<cols {
        let x = sampleX * (old.width - 1) / max(1, cols - 1)
        let a = ((old.height - overlap + y) * old.width + x) * 4
        let b = (y * new.width + x) * 4
        for c in 0..<3 { total += abs(Int(old.bytes[a + c]) - Int(new.bytes[b + c])) }
      }
    }
    return Double(total) / Double(rows * cols * 3)
  }
}
