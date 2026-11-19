import CoreGraphics
import Foundation

/// Continuous tracking and a strip-based document. Full-resolution output is
/// assembled once, on completion, rather than recopied on every video frame.
actor LiveScrollSession {
  enum Update: Sendable, Equatable {
    case ready, advanced(height: Int), reviewing, tracking, uncertain, limit
  }
  private let maxPixels: Int
  private var first: CGImage?
  private var previous: CGImage?
  private var plane: ScrollTileTracker.Plane?
  private var previousSignal: ScrollMotionMatcher.Plane?
  private var edges = ScrollFixedEdges.Insets(top: 0, bottom: 0)
  private var chunks: [CGImage] = []
  private var position = 0.0
  private var furthest = 0
  private var gate = ScrollFrameGate()
  private var latestFooter: CGImage?
  // Keep bounded, spatially distributed matching signals, never full-resolution
  // reference images. Start/extremes alone cannot locate a fast return to the
  // middle of a long captured page; intermediate bookmarks close that gap.
  private struct Reference {
    let position: Double
    let plane: ScrollTileTracker.Plane
    let signal: ScrollMotionMatcher.Plane?
  }
  private var references: [Reference] = []

  init(maxPixels: Int = 40_000_000) { self.maxPixels = maxPixels }

  /// Where the visible viewport lies between the first and furthest one.
  /// Scrolling above the initial selection keeps the preview at its top.
  var reviewedFraction: Double {
    guard furthest > 0 else { return 0 }
    return min(1, max(0, position / Double(furthest)))
  }

  func consume(_ frame: CGImage) -> Update {
    guard !Task.isCancelled else { return .tracking }
    guard frame.width > 0, frame.height >= 80,
      frame.width <= maxPixels / frame.height else { return .limit }
    guard let first, let previous, let plane else {
      guard let initial = ScrollTileTracker.Plane(frame) else { return .uncertain }
      self.first = frame; self.previous = frame; self.plane = initial
      chunks = [frame]
      gate.seed(frame)
      previousSignal = ScrollMotionMatcher.Plane(frame)
      references = [Reference(position: 0, plane: initial, signal: previousSignal)]
      return .ready
    }
    guard frame.width == first.width, frame.height == first.height else { return .uncertain }
    guard gate.shouldAppend(frame) else { return .tracking }

    var oldPlane = plane
    var newEdges = edges
    var cropped = frame
    // Fixed chrome is inferred only before extending the document. Commit it
    // only after independent moving patches establish an actual displacement.
    if furthest == 0, edges.top == 0, edges.bottom == 0,
      let detected = ScrollFixedEdges.detect(previous, frame),
      let oldBody = crop(previous, edges: detected), let newBody = crop(frame, edges: detected),
      let candidateOld = ScrollTileTracker.Plane(oldBody),
      let candidateNew = ScrollTileTracker.Plane(newBody),
      let motion = motion(old: oldBody, new: newBody, a: candidateOld, b: candidateNew), abs(motion) > 0.5 {
      newEdges = detected; oldPlane = candidateOld; cropped = newBody
    } else if edges.top + edges.bottom > 0 {
      guard let body = crop(frame, edges: edges) else { return .uncertain }
      cropped = body
    }
    guard let nextPlane = ScrollTileTracker.Plane(cropped),
      let oldBody = crop(previous, edges: newEdges) else { return .uncertain }
    let nextSignal = ScrollMotionMatcher.Plane(cropped)
    var candidates = references
    if newEdges != edges {
      guard let initialBody = crop(first, edges: newEdges),
        let initialPlane = ScrollTileTracker.Plane(initialBody) else { return .uncertain }
      candidates = [Reference(position: 0, plane: initialPlane,
        signal: ScrollMotionMatcher.Plane(initialBody))]
    }
    let oldSignal = newEdges == edges ? previousSignal : ScrollMotionMatcher.Plane(oldBody)
    let delta = motion(a: oldPlane, b: nextPlane,
      oldSignal: oldSignal, newSignal: nextSignal)
    let frontier = candidates.max { $0.position < $1.position }
    var nextPosition: Double
    if let delta, delta != 0 {
      nextPosition = position + delta
    } else {
      if delta == 0, oldSignal != nil, oldSignal?.values == nextSignal?.values { return .tracking }
      var matches = candidates.compactMap { reference -> Double? in
        guard let displacement = motion(a: reference.plane, b: nextPlane,
          oldSignal: reference.signal, newSignal: nextSignal, strictStationary: true) else { return nil }
        return reference.position + displacement
      }
      if matches.isEmpty, let frontier, let committed = frontier.signal, let nextSignal,
        let advance = ScrollMotionMatcher.narrowFrontierAdvance(from: committed, to: nextSignal) {
        matches.append(frontier.position + advance)
      }
      // Conflicting anchors are ambiguous (for example repeated table rows).
      // Do not silently stitch them or move the trusted reference.
      guard let recovered = matches.first,
        matches.allSatisfy({ abs($0 - recovered) <= max(2, 1 / nextPlane.scale) }) else {
        return delta == 0 ? .tracking : .uncertain
      }
      nextPosition = recovered
    }
    // A loop through a dozen fractional offsets can accumulate phase error.
    // When crossing back into new content, measure against the actual end of
    // the document again so the first appended row follows its old neighbour.
    if let delta, delta > 0, position < Double(furthest) - 0.5,
      nextPosition > Double(furthest), let frontier,
      let advance = motion(a: frontier.plane, b: nextPlane, oldSignal: frontier.signal,
        newSignal: nextSignal, strictStationary: true) {
      nextPosition = frontier.position + advance
    }
    // Keep the reference during subpixel motion to avoid rounding drift.
    guard abs(nextPosition - position) >= 0.5 else { return .tracking }
    let end = max(furthest, Int(nextPosition.rounded()))
    let addition = end - furthest
    guard addition < cropped.height - 20 else { return .uncertain }
    guard first.width <= maxPixels / (first.height + end) else { return .limit }
    var tail: CGImage?
    if addition > 0 {
      // A tight bitmap detaches the strip from the original screen-sized backing.
      guard let slice = cropped.cropping(to: CGRect(x: 0, y: cropped.height - addition,
        width: cropped.width, height: addition)), let owned = copy(slice) else { return .uncertain }
      tail = owned
    }
    guard !Task.isCancelled else { return .tracking }
    if newEdges != edges {
      guard let initialBody = crop(first, edges: newEdges) else { return .uncertain }
      chunks = [initialBody]; edges = newEdges
    }
    self.previous = frame; self.plane = nextPlane; previousSignal = nextSignal; position = nextPosition
    candidates.append(Reference(position: nextPosition, plane: nextPlane, signal: nextSignal))
    references = ScrollRecoveryAnchorPolicy.retainedIndices(
      positions: candidates.map(\.position)).map { candidates[$0] }
    if let tail {
      chunks.append(tail); furthest = end
      if edges.bottom > 0 {
        latestFooter = frame.cropping(to: CGRect(x: 0, y: frame.height - edges.bottom,
          width: frame.width, height: edges.bottom))
      }
      return .advanced(height: first.height + furthest)
    }
    return .reviewing
  }

  func image(previewWidth: Int? = nil) -> CGImage? {
    guard let first, !chunks.isEmpty, !Task.isCancelled else { return nil }
    let totalHeight = first.height + furthest
    let width: Int
    if let previewWidth {
      width = max(1, min(first.width, previewWidth, Int(4096 * Double(first.width) / Double(totalHeight))))
    } else { width = first.width }
    let factor = Double(width) / Double(first.width)
    let height = max(1, Int(ceil(Double(first.height + furthest) * factor)))
    guard let context = CGContext(data: nil, width: width, height: height,
      bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = previewWidth == nil ? .none : .medium
    context.scaleBy(x: factor, y: factor)
    var y = Double(height) / factor
    func draw(_ image: CGImage) {
      y -= Double(image.height)
      context.draw(image, in: CGRect(x: 0, y: y, width: Double(first.width), height: Double(image.height)))
    }
    if edges.top > 0, let header = first.cropping(to: CGRect(x: 0, y: 0,
      width: first.width, height: edges.top)) { draw(header) }
    for chunk in chunks {
      if Task.isCancelled { return nil }
      draw(chunk)
    }
    if edges.bottom > 0, let footer = latestFooter ?? first.cropping(to: CGRect(x: 0,
      y: first.height - edges.bottom, width: first.width, height: edges.bottom)) { draw(footer) }
    return context.makeImage()
  }

  private func crop(_ image: CGImage, edges: ScrollFixedEdges.Insets) -> CGImage? {
    image.cropping(to: CGRect(x: 0, y: edges.top, width: image.width,
      height: image.height - edges.top - edges.bottom))
  }
  private func motion(old: CGImage, new: CGImage, a: ScrollTileTracker.Plane,
    b: ScrollTileTracker.Plane) -> Double? {
    motion(a: a, b: b, oldSignal: ScrollMotionMatcher.Plane(old),
      newSignal: ScrollMotionMatcher.Plane(new))
  }
  private func motion(a: ScrollTileTracker.Plane, b: ScrollTileTracker.Plane,
    oldSignal: ScrollMotionMatcher.Plane?, newSignal: ScrollMotionMatcher.Plane?,
    strictStationary: Bool = false) -> Double? {
    // The row signal also wins when both matchers succeed. Try it first:
    // trackpad reversals can revisit several anchors in one delivered frame.
    // Exhaustive tile searches on every successful row match drop live frames.
    if let oldPlane = oldSignal, let newPlane = newSignal {
      if oldPlane.values == newPlane.values { return 0 }
      let minimum = max(40, oldPlane.height / 4)
      if let down = ScrollMotionMatcher.displacement(old: oldPlane, new: newPlane, minimum: minimum),
        down >= 0.5 { return down }
      if let up = ScrollMotionMatcher.displacement(old: newPlane, new: oldPlane, minimum: minimum),
        up >= 0.5 { return -up }
    }
    let tiled = ScrollTileTracker.displacement(old: a, new: b)
    if let tiled, abs(tiled) >= 0.5 {
      // Require an inverse match too; a few repeated words are not sufficient
      // evidence of a large jump in a mixed stationary/moving selection.
      if let inverse = ScrollTileTracker.displacement(old: b, new: a),
        abs(tiled + inverse) <= max(2, 1 / a.scale) { return tiled }
    }
    // Transparent pages need full vertical glyph detail: a bounded foreground
    // correlation fallback excludes stationary wallpaper instead of weakening
    // the normal tile consensus. This does not assemble or retain full pages.
    if let oldPlane = oldSignal?.highPass(),
      let newPlane = newSignal?.highPass() {
      if let down = ScrollMotionMatcher.displacement(old: oldPlane, new: newPlane,
        minimum: max(40, oldPlane.height / 4), movingOnly: true) { return down }
      if let up = ScrollMotionMatcher.displacement(old: newPlane, new: oldPlane,
        minimum: max(40, oldPlane.height / 4), movingOnly: true) { return -up }
    }
    // Stationary sidebars can vote zero even when the article has moved. That
    // must never relocate us to an anchor unless the complete signal agrees.
    if tiled == 0, !strictStationary || (oldSignal != nil && oldSignal?.values == newSignal?.values) {
      return 0
    }
    return nil
  }
  private func copy(_ image: CGImage) -> CGImage? {
    guard let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }
}

/// Preserve trusted coverage rather than just the last N frames (which all
/// cluster near the current viewport during trackpad inertia). Twelve bounded
/// signals are sufficient to retain intermediate recovery points without
/// retaining extra screen-sized bitmaps or weakening overlap validation.
enum ScrollRecoveryAnchorPolicy {
  static func retainedIndices(positions: [Double], maximumCount: Int = 12) -> [Int] {
    guard !positions.isEmpty, maximumCount > 0 else { return [] }
    let valid = positions.indices.filter { positions[$0].isFinite }
    guard !valid.isEmpty else { return [] }
    var selected: [Int] = []
    func keep(_ index: Int) {
      guard selected.count < maximumCount, !selected.contains(index),
        !selected.contains(where: { abs(positions[$0] - positions[index]) < 0.5 }) else { return }
      selected.append(index)
    }
    keep(valid[0])
    keep(valid.min(by: { positions[$0] < positions[$1] })!)
    keep(valid.max(by: { positions[$0] < positions[$1] })!)
    keep(valid.last!)
    while selected.count < maximumCount {
      let candidate = valid.filter { !selected.contains($0) }.max { a, b in
        let aDistance = selected.map { abs(positions[$0] - positions[a]) }.min() ?? 0
        let bDistance = selected.map { abs(positions[$0] - positions[b]) }.min() ?? 0
        return aDistance < bDistance
      }
      guard let candidate,
        selected.allSatisfy({ abs(positions[$0] - positions[candidate]) >= 0.5 }) else { break }
      keep(candidate)
    }
    // The original baseline remains first even after a reversal above it.
    return selected.sorted()
  }
}
