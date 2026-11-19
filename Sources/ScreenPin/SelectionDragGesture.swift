import CoreGraphics

struct SelectionDragGesture {
  let start: CGPoint
  private var anchor: CGPoint
  private var previousPointer: CGPoint
  private var endpointOffset: CGPoint = .zero
  private var rectangle: CGRect
  private(set) var hasDragged = false
  var isPanning = false

  init(start: CGPoint) {
    self.start = start
    anchor = start
    previousPointer = start
    rectangle = CGRect(origin: start, size: .zero)
  }

  mutating func update(at pointer: CGPoint, within bounds: CGRect, aspectRatio: CGFloat?) -> CGRect {
    if hypot(pointer.x - start.x, pointer.y - start.y) >= 3 { hasDragged = true }
    if isPanning {
      let dx = min(max(pointer.x - previousPointer.x, bounds.minX - rectangle.minX),
        bounds.maxX - rectangle.maxX)
      let dy = min(max(pointer.y - previousPointer.y, bounds.minY - rectangle.minY),
        bounds.maxY - rectangle.maxY)
      rectangle = rectangle.offsetBy(dx: dx, dy: dy)
      anchor.x += dx
      anchor.y += dy

      // At an edge, or under an aspect constraint, the pointer can be away from
      // the moving corner. Resume resizing from the visible corner on Space-up.
      let tipX = rectangle.midX >= anchor.x ? rectangle.maxX : rectangle.minX
      let tipY = rectangle.midY >= anchor.y ? rectangle.maxY : rectangle.minY
      endpointOffset = CGPoint(x: tipX - pointer.x, y: tipY - pointer.y)
    } else {
      let tip = CGPoint(x: pointer.x + endpointOffset.x, y: pointer.y + endpointOffset.y)
      rectangle = SelectionConstraint.rectangle(from: anchor, to: tip, within: bounds, aspectRatio: aspectRatio)
    }
    previousPointer = pointer
    return rectangle
  }
}
