import CoreGraphics
import Foundation

enum CaptureScope: String, CaseIterable, Sendable {
  case region
  case window
  case currentDisplay
  case allDisplays

  var title: String {
    switch self {
    case .region: "区域"
    case .window: "窗口"
    case .currentDisplay: "当前显示器"
    case .allDisplays: "全部显示器"
    }
  }
}

struct CaptureOptions: Equatable, Sendable {
  var scope: CaptureScope = .region
  var delaySeconds = 0
  var includeCursor = false
  var aspectRatio: CGFloat?
  var exactPixelSize: CGSize?

  static let standard = CaptureOptions()

  init(
    scope: CaptureScope = .region, delaySeconds: Int = 0, includeCursor: Bool = false,
    aspectRatio: CGFloat? = nil, exactPixelSize: CGSize? = nil
  ) {
    self.scope = scope
    self.delaySeconds = [0, 3, 5, 10].contains(delaySeconds) ? delaySeconds : 0
    self.includeCursor = includeCursor
    self.aspectRatio = aspectRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    self.exactPixelSize = exactPixelSize.flatMap {
      $0.width.isFinite && $0.height.isFinite && $0.width >= 2 && $0.height >= 2 ? $0 : nil
    }
  }
}

enum SelectionConstraint {
  static func points(forPixels pixels: CGSize, imagePixels: CGSize, canvas: CGSize) -> CGSize {
    guard imagePixels.width > 0, imagePixels.height > 0 else { return .zero }
    return CGSize(
      width: pixels.width * canvas.width / imagePixels.width,
      height: pixels.height * canvas.height / imagePixels.height)
  }

  static func exactRectangle(
    pixels: CGSize, anchoredAt anchor: CGPoint, imagePixels: CGSize, within bounds: CGRect
  ) -> CGRect? {
    let size = points(forPixels: pixels, imagePixels: imagePixels, canvas: bounds.size)
    guard size.width >= 2, size.height >= 2, size.width <= bounds.width, size.height <= bounds.height
    else { return nil }
    return CGRect(
      x: min(max(anchor.x, bounds.minX), bounds.maxX - size.width),
      y: min(max(anchor.y, bounds.minY), bounds.maxY - size.height),
      width: size.width, height: size.height)
  }

  static func rectangle(
    from anchor: CGPoint, to point: CGPoint, within bounds: CGRect, aspectRatio: CGFloat?
  ) -> CGRect {
    guard let ratio = aspectRatio, ratio.isFinite, ratio > 0 else {
      return SelectionGeometry.constrainedRectangle(from: anchor, to: point, within: bounds, square: false)
    }
    let dx = point.x - anchor.x
    let dy = point.y - anchor.y
    let signX: CGFloat = dx < 0 ? -1 : 1
    let signY: CGFloat = dy < 0 ? -1 : 1
    var width = abs(dx)
    var height = abs(dy)
    if width / max(height, 0.0001) > ratio { height = width / ratio }
    else { width = height * ratio }
    width = min(width, signX > 0 ? bounds.maxX - anchor.x : anchor.x - bounds.minX)
    height = min(height, signY > 0 ? bounds.maxY - anchor.y : anchor.y - bounds.minY)
    if width / max(height, 0.0001) > ratio { width = height * ratio }
    else { height = width / ratio }
    let end = CGPoint(x: anchor.x + signX * width, y: anchor.y + signY * height)
    return CGRect(x: min(anchor.x, end.x), y: min(anchor.y, end.y), width: width, height: height)
  }
}
