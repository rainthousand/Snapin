// Frozen-frame geometry for point-and-click selection. All public coordinates are AppKit points.
import CoreGraphics
import Foundation

struct PanelSelectionIndex: Sendable {
  private struct Entry: Sendable {
    let window: CGRect
    let panels: [CGRect]
  }

  private var entries: [Entry] = []

  func panel(at point: CGPoint, in window: CGRect) -> CGRect? {
    guard window.contains(point) else { return nil }
    return entries.first { $0.window == window }?.panels.first { $0.contains(point) }
  }

  /// Build off the event thread. Windows must be ordered front to back, as used by overlay hit testing.
  static func build(image: CGImage, bounds: CGRect, windows: [CGRect]) -> Self {
    var index = Self()
    guard !windows.isEmpty, bounds.width > 0, bounds.height > 0, !Task.isCancelled else { return index }
    // Work stays bounded on Retina and large external displays. The full-resolution capture is untouched.
    let scale = min(1, 900 / max(bounds.width, bounds.height))
    let width = max(1, Int((bounds.width * scale).rounded()))
    let height = max(1, Int((bounds.height * scale).rounded()))
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        | CGBitmapInfo.byteOrder32Big.rawValue), let data = context.data
    else { return index }
    context.interpolationQuality = .low
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let pixels = data.assumingMemoryBound(to: UInt8.self)
    let minWidth = max(12, Int(88 * scale))
    let minHeight = max(10, Int(60 * scale))
    let horizontal = edges(pixels, lines: height, length: width, lineStride: width * 4,
      sampleStride: 4, minimum: minWidth)
    let vertical = edges(pixels, lines: width, length: height, lineStride: 4,
      sampleStride: width * 4, minimum: minHeight)
    withExtendedLifetime(context) {} // data is owned by this context

    let sx = CGFloat(width) / bounds.width
    let sy = CGFloat(height) / bounds.height
    var covered: [CGRect] = []
    for window in windows.prefix(40) {
      guard !Task.isCancelled else { return Self() }
      let visible = bounds.intersection(window)
      guard !visible.isNull, !covered.contains(where: { $0.contains(visible) }) else { continue }
      defer { covered.append(visible) }
      guard visible.width >= 88, visible.height >= 60 else { continue }
      let left = Int(((visible.minX - bounds.minX) * sx).rounded())
      let right = Int(((visible.maxX - bounds.minX) * sx).rounded())
      let top = Int(((bounds.maxY - visible.maxY) * sy).rounded())
      let bottom = Int(((bounds.maxY - visible.minY) * sy).rounded())
      let xs = rails(vertical, normal: left...right, along: top...bottom, minimum: minHeight)
      let ys = rails(horizontal, normal: top...bottom, along: left...right, minimum: minWidth)
      let tolerance = max(2, Int((14 * scale).rounded()))
      var panels: [CGRect] = []
      func add(_ x1: Int, _ x2: Int, _ y1: Int, _ y2: Int) {
        let box = CGRect(x: bounds.minX + CGFloat(x1) / sx, y: bounds.maxY - CGFloat(y2) / sy,
          width: CGFloat(x2 - x1) / sx, height: CGFloat(y2 - y1) / sy).intersection(visible)
        let inner = box.insetBy(dx: 2, dy: 2)
        guard panels.count < 96, box.width >= 87, box.height >= 59,
          box.width * box.height < 0.975 * visible.width * visible.height,
          !covered.contains(where: { $0.intersects(inner) }),
          !panels.contains(where: { abs($0.minX - box.minX) <= 3 && abs($0.maxX - box.maxX) <= 3
            && abs($0.minY - box.minY) <= 3 && abs($0.maxY - box.maxY) <= 3 })
        else { return }
        panels.append(box)
      }
      match(xs, across: ys, bounds: left...right, along: top...bottom,
        minimum: minWidth, tolerance: tolerance, emit: add)
      match(ys, across: xs, bounds: top...bottom, along: left...right,
        minimum: minHeight, tolerance: tolerance) { y1, y2, x1, x2 in add(x1, x2, y1, y2) }
      if !panels.isEmpty {
        index.entries.append(Entry(window: window, panels: panels.sorted {
          $0.width * $0.height < $1.width * $1.height
        }))
      }
    }
    return index
  }

  /// A continuous color boundary at a fixed row or column, with a half-open span along the other axis.
  private struct Edge {
    let position: Int
    let start: Int
    let end: Int
  }

  private static func edges(_ pixels: UnsafePointer<UInt8>, lines: Int, length: Int,
    lineStride: Int, sampleStride: Int, minimum: Int) -> [Edge]
  {
    var result: [Edge] = []
    for line in 1..<lines {
      if line.isMultiple(of: 32), Task.isCancelled { return [] }
      let currentLine = pixels.advanced(by: line * lineStride)
      let previousLine = currentLine.advanced(by: -lineStride)
      var start = 0
      var last = -4
      var positive = false
      for offset in 0..<length {
        let current = currentLine.advanced(by: offset * sampleStride)
        let previous = previousLine.advanced(by: offset * sampleStride)
        var difference = Int(current[0]) - Int(previous[0])
        if abs(difference) < 9 { difference = Int(current[1]) - Int(previous[1]) }
        if abs(difference) < 9 { difference = Int(current[2]) - Int(previous[2]) }
        if abs(difference) >= 9 {
          // Alternating contrast in a photograph or text is not a continuous structural edge.
          if offset - last > 3 || (difference > 0) != positive {
            if last - start + 1 >= minimum { result.append(Edge(position: line, start: start, end: last + 1)) }
            start = offset
          }
          last = offset
          positive = difference > 0
        }
      }
      if last - start + 1 >= minimum { result.append(Edge(position: line, start: start, end: last + 1)) }
      // High-frequency photographic content: this axis has no reliable structural signal.
      if result.count > 12_000 { return [] }
    }
    return result
  }

  private static func rails(_ edges: [Edge], normal: ClosedRange<Int>, along: ClosedRange<Int>,
    minimum: Int) -> [Edge]
  {
    let clipped = edges.compactMap { edge -> Edge? in
      guard edge.position > normal.lowerBound + 1, edge.position < normal.upperBound - 1 else { return nil }
      let start = max(edge.start, along.lowerBound)
      let end = min(edge.end, along.upperBound)
      return end - start >= minimum ? Edge(position: edge.position, start: start, end: end) : nil
    }
    // Grids, text and photographs may contribute hundreds of segments and are poor snap targets.
    guard clipped.count <= 220 else { return [] }
    let span = along.upperBound - along.lowerBound
    let nearlyFull = clipped.filter { ($0.end - $0.start) * 10 >= span * 9 }
    var distinct = 0
    var previous = -10
    for edge in nearlyFull {
      if edge.position - previous > 3 { distinct += 1 }
      previous = edge.position
    }
    return distinct > 8 ? clipped.filter { ($0.end - $0.start) * 10 < span * 9 } : clipped
  }

  /// Use the ends of an observed edge as corners. The three other sides must be visible
  /// color boundaries or actual window edges. A full-height divider can thus describe a sidebar.
  private static func match(_ edges: [Edge], across: [Edge], bounds: ClosedRange<Int>,
    along: ClosedRange<Int>, minimum: Int, tolerance: Int, emit: (Int, Int, Int, Int) -> Void)
  {
    for edge in edges {
      if Task.isCancelled { return }
      for direction in [-1, 1] {
        let outer = direction < 0 ? bounds.lowerBound : bounds.upperBound
        var partner = outer
        for candidate in edges where candidate.start <= edge.start + tolerance && candidate.end >= edge.end - tolerance {
          let distance = (candidate.position - edge.position) * direction
          // Stop at the adjacent divider even if that interval is too small to qualify.
          // Skipping over it would turn several short table rows into one invented panel.
          if distance > tolerance / 2, distance < abs(partner - edge.position) { partner = candidate.position }
        }
        let low = min(partner, edge.position)
        let high = max(partner, edge.position)
        guard high - low >= minimum else { continue }
        func cap(_ coordinate: Int, outerEdge: Int) -> Int? {
          if abs(coordinate - outerEdge) <= 1 { return outerEdge }
          var nearest: Int?
          for border in across where border.start <= low + tolerance && border.end >= high - tolerance
            && abs(border.position - coordinate) <= tolerance
          {
            if nearest.map({ abs($0 - coordinate) > abs(border.position - coordinate) }) ?? true {
              nearest = border.position
            }
          }
          // Rounded cards can be inset close to a window edge. Prefer their actual outline.
          return nearest ?? (abs(coordinate - outerEdge) <= tolerance / 2 ? outerEdge : nil)
        }
        if let start = cap(edge.start, outerEdge: along.lowerBound),
          let end = cap(edge.end, outerEdge: along.upperBound), end > start
        {
          emit(low, high, start, end)
        }
      }
    }
  }
}
