import AppKit
import XCTest

@testable import ScreenPin

final class ContinuousShapeDrawingTests: XCTestCase {
  @MainActor
  private func withCanvas(
    tool: Tool, _ body: (Overlay, NSWindow, NSButton) throws -> Void
  ) throws {
    let size = CGSize(width: 900, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, initialSelection: CGRect(x: 30, y: 30, width: 800, height: 600))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer { window.close() }
    func descendants(_ parent: NSView) -> [NSView] {
      parent.subviews.flatMap { [$0] + descendants($0) }
    }
    let button = try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }
      .first { $0.identifier?.rawValue == tool.rawValue })
    button.performClick(nil)
    try body(view, window, button)
  }

  @MainActor
  private func event(
    _ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow
  ) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
      clickCount: 1, pressure: 1))
  }

  @MainActor
  private func drag(
    _ view: Overlay, in window: NSWindow, from start: CGPoint, to end: CGPoint
  ) throws {
    view.mouseDown(with: try event(.leftMouseDown, at: start, in: window))
    view.mouseDragged(with: try event(.leftMouseDragged,
      at: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2), in: window))
    view.mouseUp(with: try event(.leftMouseUp, at: end, in: window))
  }

  @MainActor
  func testShapeToolStaysActiveForBlankSpaceAndNestedShapes() throws {
    for tool in [Tool.rect, .roundedRect, .ellipse] {
      try withCanvas(tool: tool) { view, window, button in
        let selection = view.sel
        try drag(view, in: window, from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 300))
        XCTAssertEqual(button.state, .on, "Drawing must keep \(tool) selected")
        XCTAssertEqual(view.selectedMark, 0)
        let first = view.marks

        try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 650, y: 520))
        XCTAssertEqual(view.marks.count, 2, "Blank space must start another shape without a toolbar click")
        XCTAssertEqual(Array(view.marks.prefix(1)), first)
        XCTAssertEqual(button.state, .on)

        try drag(view, in: window, from: CGPoint(x: 210, y: 190), to: CGPoint(x: 280, y: 250))
        XCTAssertEqual(view.marks.count, 3, "An old shape's empty interior must allow a nested shape")
        XCTAssertTrue(view.marks.allSatisfy { $0.tool == tool })
        XCTAssertEqual(Array(view.marks.prefix(1)), first)
        XCTAssertEqual(button.state, .on)
        XCTAssertEqual(view.sel, selection)
      }
    }
  }

  @MainActor
  func testUnselectedOlderShapeCanResizeFromEveryEdgeAndCorner() throws {
    let starts = [
      CGPoint(x: 150, y: 150), CGPoint(x: 350, y: 150),
      CGPoint(x: 150, y: 300), CGPoint(x: 350, y: 300),
      CGPoint(x: 210, y: 150), CGPoint(x: 270, y: 300),
      CGPoint(x: 150, y: 190), CGPoint(x: 350, y: 250),
    ]
    for tool in [Tool.rect, .roundedRect, .ellipse] {
      for start in starts {
        try withCanvas(tool: tool) { view, window, button in
          try drag(view, in: window, from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 300))
          try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 650, y: 520))
          XCTAssertEqual(view.selectedMark, 1)
          let before = view.marks
          let selection = view.sel

          view.mouseDown(with: try event(.leftMouseDown, at: start, in: window))
          view.mouseDragged(with: try event(.leftMouseDragged, at: start, in: window))
          XCTAssertEqual(view.marks, before, "Grabbing an expanded edge target must not jump")
          view.mouseUp(with: try event(.leftMouseUp,
            at: CGPoint(x: start.x + 18, y: start.y + 14), in: window))

          XCTAssertEqual(view.marks.count, 2, "An old edge must resize instead of adding another shape")
          XCTAssertNotEqual(view.marks[0], before[0])
          XCTAssertEqual(view.marks[1], before[1])
          XCTAssertEqual(view.sel, selection, "Shape resizing must leave the screenshot region intact")
          XCTAssertEqual(button.state, .on)
        }
      }
    }
  }

  @MainActor
  func testEveryNewShapeAndResizeIsOneSeparateUndoStep() throws {
    try withCanvas(tool: .rect) { view, window, button in
      let selection = view.sel
      var states: [[Mark]] = [view.marks]
      try drag(view, in: window, from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 300))
      states.append(view.marks)
      try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 650, y: 520))
      states.append(view.marks)
      try drag(view, in: window, from: CGPoint(x: 350, y: 225), to: CGPoint(x: 390, y: 225))
      states.append(view.marks)
      try drag(view, in: window, from: CGPoint(x: 500, y: 180), to: CGPoint(x: 650, y: 300))
      states.append(view.marks)
      XCTAssertEqual(view.marks.count, 3)
      XCTAssertEqual(states[2].count, states[3].count)
      XCTAssertNotEqual(states[2][0], states[3][0])

      for state in states.dropLast().reversed() {
        view.undoMark()
        XCTAssertEqual(view.marks, state)
        XCTAssertEqual(view.sel, selection)
      }
      for state in states.dropFirst() {
        view.redoMark()
        XCTAssertEqual(view.marks, state)
      }
      XCTAssertEqual(button.state, .on, "Undo and redo must not force the user to reselect the shape tool")
    }
  }

  @MainActor
  func testSingleClickDoesNotCreateAnInvisibleShapeOrStopDrawing() throws {
    for tool in [Tool.rect, .roundedRect, .ellipse] {
      try withCanvas(tool: tool) { view, window, button in
        let selection = view.sel
        let point = CGPoint(x: 200, y: 200)
        view.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
        view.mouseUp(with: try event(.leftMouseUp, at: point, in: window))
        XCTAssertTrue(view.marks.isEmpty)
        XCTAssertEqual(button.state, .on)
        try drag(view, in: window, from: CGPoint(x: 300, y: 200), to: CGPoint(x: 450, y: 320))
        XCTAssertEqual(view.marks.count, 1)
        view.undoMark()
        XCTAssertTrue(view.marks.isEmpty, "An accidental click must not leave an extra undo entry")
        XCTAssertEqual(view.sel, selection)
      }
    }
  }

  @MainActor
  func testNearestEdgeWinsAndEqualDistanceUsesTopmostShape() throws {
    try withCanvas(tool: .rect) { view, window, button in
      let bottom = Mark(tool: .rect, a: CGPoint(x: 150, y: 160), b: CGPoint(x: 350, y: 320))
      let top = Mark(tool: .rect, a: CGPoint(x: 155, y: 190), b: CGPoint(x: 450, y: 370))
      view.marks = [bottom, top]
      let selection = view.sel
      try drag(view, in: window, from: CGPoint(x: 150, y: 250), to: CGPoint(x: 130, y: 250))
      XCTAssertNotEqual(view.marks[0], bottom, "The edge directly under the pointer must beat a nearby edge")
      XCTAssertEqual(view.marks[1], top)
      XCTAssertEqual(view.marks.count, 2)

      let alignedTop = Mark(tool: .rect, a: CGPoint(x: 150, y: 190), b: CGPoint(x: 450, y: 370))
      view.marks = [bottom, alignedTop]
      try drag(view, in: window, from: CGPoint(x: 150, y: 250), to: CGPoint(x: 130, y: 250))
      XCTAssertEqual(view.marks[0], bottom)
      XCTAssertNotEqual(view.marks[1], alignedTop, "Equal edge distances must select the visible topmost shape")
      XCTAssertEqual(view.marks.count, 2)
      XCTAssertEqual(view.sel, selection)
      XCTAssertEqual(button.state, .on)
    }
  }

  @MainActor
  func testShapeOnCropBoundaryCanResizeFromExactEdgeAndOutsideHitSlop() throws {
    for start in [CGPoint(x: 830, y: 300), CGPoint(x: 835, y: 300),
      CGPoint(x: 650, y: 630), CGPoint(x: 650, y: 635)] {
      try withCanvas(tool: .rect) { view, window, button in
        let shape = Mark(tool: .rect, a: CGPoint(x: 500, y: 200), b: CGPoint(x: 830, y: 630))
        view.marks = [shape]
        let selection = view.sel
        let end = CGPoint(x: start.x > 800 ? start.x - 30 : start.x,
          y: start.y > 600 ? start.y - 30 : start.y)
        try drag(view, in: window, from: start, to: end)
        XCTAssertEqual(view.marks.count, 1)
        XCTAssertNotEqual(view.marks[0], shape)
        XCTAssertEqual(view.sel, selection)
        XCTAssertEqual(button.state, .on)
      }
    }
  }
}
