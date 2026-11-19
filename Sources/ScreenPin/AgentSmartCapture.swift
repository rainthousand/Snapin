import CoreGraphics
import Foundation
import SnapinAgentProtocol

enum AgentTextMatcher {
  static func find(_ request: FindTextRequest, document: OCRDocument,
    revision: Int?, width: Int, height: Int) throws -> FindTextResult {
    try request.validate()
    let blocks = document.blocks.filter {
      request.match.matches($0.text, query: request.query, caseSensitive: request.caseSensitive)
    }
    return FindTextResult(captureID: request.captureID, revision: revision,
      imageSizePixels: SizeValue(width: Double(width), height: Double(height)),
      matches: Array(blocks.prefix(request.maximumMatches)), totalMatches: blocks.count)
  }
}

/// Retains the immutable output pixels and OCR from a single sample. The broker encodes
/// these pixels directly so an animation or window change cannot invalidate the line boxes.
struct AgentTextSample: Sendable {
  let image: CGImage
  let document: OCRDocument
  let matches: [OCRBlock]

  nonisolated static func recognize(_ source: CGImage, limit: Int?, options: TextCaptureOptions,
    readText: @Sendable (CGImage) throws -> OCRDocument = AgentImageProcessor.recognizeText(in:)
  ) async throws -> Self? {
    try Task.checkCancellation()
    let image = try AgentImageProcessor.outputImage(source, maximumDimension: limit)
    let document = try readText(image)
    try Task.checkCancellation()
    let matches = document.blocks.lazy.filter {
      options.match.matches($0.text, query: options.query, caseSensitive: options.caseSensitive)
    }.prefix(20)
    guard !matches.isEmpty else { return nil }
    return Self(image: image, document: document, matches: Array(matches))
  }
}

/// A bounded thumbnail signal. Anchoring at the start of each quiet run detects accumulated
/// slow changes; consecutive-frame-only comparisons would mislabel slow scrolling as stable.
struct AgentStabilityDetector {
  private var anchor: [UInt8]?
  private var quietSince: TimeInterval?
  private var lastTimestamp: TimeInterval?
  mutating func observe(_ signal: [UInt8], timestamp: TimeInterval,
    quietMilliseconds: Int) -> Bool {
    guard timestamp.isFinite, lastTimestamp.map({ timestamp > $0 }) ?? true,
      !signal.isEmpty else { return false }
    lastTimestamp = timestamp
    defer { if anchor == nil { anchor = signal; quietSince = timestamp } }
    guard let anchor, anchor.count == signal.count, let quietSince else {
      self.anchor = signal; self.quietSince = timestamp; return false
    }
    var changed = 0
    var distance = 0
    for (a, b) in zip(anchor, signal) {
      let delta = abs(Int(a) - Int(b)); distance += delta
      if delta > 8 { changed += 1 }
    }
    if Double(changed) / Double(signal.count) > 0.001
      || Double(distance) / Double(signal.count) > 0.35 {
      self.anchor = signal; self.quietSince = timestamp; return false
    }
    return (timestamp - quietSince) * 1_000 >= Double(quietMilliseconds)
  }

  static func signal(_ image: CGImage) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 128 * 128 * 4)
    let made = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: 128, height: 128,
        bitsPerComponent: 8, bytesPerRow: 128 * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.interpolationQuality = .low
      context.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 128))
      return true
    }
    guard made else { throw AgentImageProcessingError.allocationFailed }
    return bytes
  }
}
