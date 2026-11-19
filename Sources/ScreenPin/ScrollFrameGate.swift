import CoreGraphics
import Foundation
import OSLog

/// Runs on the capture worker, never the UI thread. Changed frames are processed
/// immediately, including during motion. A rejected/undone frame is not retried until
/// the visible content changes, so an idle screen cannot spin the stitcher.
struct ScrollFrameGate {
  private var attempted: Data?

  mutating func seed(_ image: CGImage) {
    attempted = signature(image)
  }

  mutating func shouldAppend(_ image: CGImage) -> Bool {
    guard let current = signature(image) else { return false }
    guard current != attempted else { return false }
    attempted = current
    return true
  }

  private func signature(_ image: CGImage) -> Data? {
    // Small enough to compare frequently; includes the entire selection.
    let width = min(192, image.width), height = min(192, image.height)
    guard width > 0, height > 0,
      let context = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .low
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = context.data else { return nil }
    var result = Data(bytes: data, count: width * height * 4)
    withUnsafeBytes(of: image.width) { result.append(contentsOf: $0) }
    withUnsafeBytes(of: image.height) { result.append(contentsOf: $0) }
    return result
  }
}

actor AutomaticScrollSession {
  private var stitcher: ScrollStitcher
  private let maxPixels: Int
  private var first: CGImage?
  private var latest: CGImage?
  private var fixedEdges: ScrollFixedEdges.Insets?
  private var acceptedCount = 0
  private var gate = ScrollFrameGate()
  init(maxPixels: Int = 40_000_000) {
    self.maxPixels = maxPixels
    stitcher = ScrollStitcher(config: .init(maxFrames: 6000, maxPixels: maxPixels, minOverlap: 40))
  }
  func seed(_ image: CGImage) async -> ScrollStitcher.Outcome {
    gate.seed(image)
    let outcome = await stitcher.append(image)
    if case .appended = outcome { first = image; latest = image; acceptedCount = 1 }
    return outcome
  }
  func observe(_ image: CGImage) async -> ScrollStitcher.Outcome? {
    guard !Task.isCancelled, gate.shouldAppend(image) else { return nil }
    var probedOutcome: ScrollStitcher.Outcome?
    if fixedEdges == nil, acceptedCount == 1, let first,
      let edges = ScrollFixedEdges.detect(first, image) {
      // Probe a separate worker: an unproven guess cannot mutate the live result.
      let bodyBudget = maxPixels - image.width * (edges.top + edges.bottom)
      let candidate = ScrollStitcher(config: .init(trimTop: edges.top, trimBottom: edges.bottom,
        maxFrames: 6000, maxPixels: bodyBudget, minOverlap: 40))
      _ = await candidate.append(first)
      let probe = await candidate.append(image)
      if case .appended = probe, !Task.isCancelled {
        stitcher = candidate
        fixedEdges = edges
        probedOutcome = probe
        Logger(subsystem: "local.screenpin.app", category: "ScrollCapture").info(
          "stationaryEdges top=\(edges.top) bottom=\(edges.bottom)")
      }
    }
    let outcome: ScrollStitcher.Outcome
    if let probedOutcome { outcome = probedOutcome }
    else { outcome = await stitcher.append(image) }
    if case .appended(_, let count, _) = outcome { latest = image; acceptedCount = count }
    return composed(outcome)
  }
  func undo() async -> ScrollStitcher.Outcome? {
    guard let outcome = await stitcher.undo() else { return nil }
    if case .appended(_, let count, _) = outcome { acceptedCount = count }
    return composed(outcome)
  }
  private func composed(_ outcome: ScrollStitcher.Outcome) -> ScrollStitcher.Outcome {
    guard let fixedEdges, let first, let latest,
      case .appended(let body, let count, let overlap) = outcome else { return outcome }
    guard let image = ScrollFixedEdges.compose(body: body, first: first, latest: latest,
      insets: fixedEdges, maxPixels: maxPixels) else { return .rejected(.rendering) }
    return .appended(image: image, frameCount: count, overlap: overlap)
  }
}
