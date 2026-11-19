import AppKit

/// Canvas-only selection geometry. No archive fields or exported selection chrome are added.
@MainActor
enum AnnotationSelection {
  enum Arrangement: String, CaseIterable {
    case left, horizontalCenter, right, top, verticalCenter, bottom
    case horizontalSpacing, verticalSpacing

    var title: String {
      switch self {
      case .left: return "左对齐"
      case .horizontalCenter: return "水平居中"
      case .right: return "右对齐"
      case .top: return "顶部对齐"
      case .verticalCenter: return "垂直居中"
      case .bottom: return "底部对齐"
      case .horizontalSpacing: return "水平等距"
      case .verticalSpacing: return "垂直等距"
      }
    }

    var minimumCount: Int {
      self == .horizontalSpacing || self == .verticalSpacing ? 3 : 2
    }
  }

  static func validIndices(_ selected: Set<Int>, in marks: [Mark]) -> [Int] {
    selected.filter { marks.indices.contains($0) }.sorted()
  }

  static func bounds(of selected: Set<Int>, in marks: [Mark]) -> CGRect? {
    validIndices(selected, in: marks).map { marks[$0].boundingBox }.reduce(Optional<CGRect>.none) { result, box in
      result.map { $0.union(box) } ?? box
    }
  }

  /// Clamp the group as a unit, preserving every relative offset. Oversized imported marks
  /// stay put on an axis rather than jumping to an arbitrary edge on the first drag.
  static func translation(_ requested: CGPoint, for selected: Set<Int>, in marks: [Mark],
    within limit: CGRect) -> CGPoint {
    guard let box = bounds(of: selected, in: marks) else { return .zero }
    let dx = box.width <= limit.width
      ? min(max(requested.x, limit.minX - box.minX), limit.maxX - box.maxX) : 0
    let dy = box.height <= limit.height
      ? min(max(requested.y, limit.minY - box.minY), limit.maxY - box.maxY) : 0
    return CGPoint(x: dx, y: dy)
  }

  static func arranged(_ marks: [Mark], selected: Set<Int>, using action: Arrangement) -> [Mark] {
    let indices = validIndices(selected, in: marks)
    guard indices.count >= action.minimumCount, let group = bounds(of: selected, in: marks)
    else { return marks }
    var result = marks
    if action == .horizontalSpacing || action == .verticalSpacing {
      let horizontal = action == .horizontalSpacing
      let sorted = indices.sorted {
        let a = marks[$0].boundingBox, b = marks[$1].boundingBox
        let first = horizontal ? a.minX : a.minY
        let second = horizontal ? b.minX : b.minY
        return first == second ? $0 < $1 : first < second
      }
      let total = sorted.reduce(CGFloat.zero) {
        $0 + (horizontal ? marks[$1].boundingBox.width : marks[$1].boundingBox.height)
      }
      let gap = ((horizontal ? group.width : group.height) - total) / CGFloat(sorted.count - 1)
      var position = horizontal ? group.minX : group.minY
      for index in sorted {
        let box = marks[index].boundingBox
        let delta = position - (horizontal ? box.minX : box.minY)
        result[index] = marks[index].translated(dx: horizontal ? delta : 0, dy: horizontal ? 0 : delta)
        position += (horizontal ? box.width : box.height) + gap
      }
    } else {
      for index in indices {
        let box = marks[index].boundingBox
        let delta: CGPoint
        switch action {
        case .left: delta = CGPoint(x: group.minX - box.minX, y: 0)
        case .horizontalCenter: delta = CGPoint(x: group.midX - box.midX, y: 0)
        case .right: delta = CGPoint(x: group.maxX - box.maxX, y: 0)
        case .top: delta = CGPoint(x: 0, y: group.maxY - box.maxY)
        case .verticalCenter: delta = CGPoint(x: 0, y: group.midY - box.midY)
        case .bottom: delta = CGPoint(x: 0, y: group.minY - box.minY)
        case .horizontalSpacing, .verticalSpacing: continue
        }
        result[index] = marks[index].translated(dx: delta.x, dy: delta.y)
      }
    }
    return result
  }
}
