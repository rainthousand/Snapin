import AppKit
import XCTest

@testable import ScreenPin

final class AnnotationConsistencyTests: XCTestCase {
  @MainActor
  private func withCanvas(_ body: (Overlay, NSWindow) throws -> Void) throws {
    let size = CGSize(width: 900, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, initialSelection: CGRect(x: 30, y: 30, width: 800, height: 600))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    defer { window.close() }
    // Deliberately never order this test window onto the user's desktop.
    try body(view, window)
  }

  @MainActor
  private func button(_ tool: Tool, in view: NSView) throws -> NSButton {
    func descendants(_ parent: NSView) -> [NSView] {
      parent.subviews.flatMap { [$0] + descendants($0) }
    }
    return try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }
      .first { $0.identifier?.rawValue == tool.rawValue })
  }

  @MainActor
  private func event(_ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow,
    clicks: Int = 1) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
  }

  @MainActor
  private func drag(_ view: Overlay, in window: NSWindow, from start: CGPoint, to end: CGPoint) throws {
    view.mouseDown(with: try event(.leftMouseDown, start, in: window))
    view.mouseDragged(with: try event(.leftMouseDragged, start, in: window))
    view.mouseUp(with: try event(.leftMouseUp, end, in: window))
  }

  @MainActor
  func testLinesAndArrowsDrawContinuouslyAndEachGestureHasOneUndoStep() throws {
    for tool in [Tool.line, .arrow] {
      try withCanvas { view, window in
        let active = try button(tool, in: view)
        active.performClick(nil)
        let crop = view.sel
        try drag(view, in: window, from: CGPoint(x: 150, y: 180), to: CGPoint(x: 340, y: 260))
        let first = view.marks
        XCTAssertEqual(active.state, .on)
        try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 680, y: 480))
        let both = view.marks
        XCTAssertEqual(both.count, 2)
        XCTAssertTrue(both.allSatisfy { $0.tool == tool })
        XCTAssertEqual(active.state, .on)
        view.undoMark()
        XCTAssertEqual(view.marks, first)
        view.undoMark()
        XCTAssertTrue(view.marks.isEmpty)
        view.redoMark()
        view.redoMark()
        XCTAssertEqual(view.marks, both)
        XCTAssertEqual(view.sel, crop)
        XCTAssertEqual(active.state, .on)
      }
    }
  }

  @MainActor
  func testOldLineEndpointEditsDirectlyWithoutJumpOrCropChange() throws {
    for tool in [Tool.line, .arrow] {
      try withCanvas { view, window in
        let active = try button(tool, in: view)
        active.performClick(nil)
        try drag(view, in: window, from: CGPoint(x: 150, y: 180), to: CGPoint(x: 340, y: 260))
        try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 680, y: 480))
        let before = view.marks
        let crop = view.sel
        let grab = CGPoint(x: 344, y: 263)
        view.mouseDown(with: try event(.leftMouseDown, grab, in: window))
        view.mouseDragged(with: try event(.leftMouseDragged, grab, in: window))
        XCTAssertEqual(view.marks, before, "Expanded endpoint hit targets must not snap")
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 374, y: 293), in: window))
        XCTAssertEqual(view.marks.count, 2)
        XCTAssertEqual(view.marks[0].b, CGPoint(x: 370, y: 290))
        XCTAssertEqual(view.marks[1], before[1])
        XCTAssertEqual(view.sel, crop)
        XCTAssertEqual(active.state, .on)
        view.undoMark()
        XCTAssertEqual(view.marks, before)
      }
    }
  }

  @MainActor
  func testLineBodyMovesWithoutCreatingAnotherLine() throws {
    for tool in [Tool.line, .arrow] {
      try withCanvas { view, window in
        try button(tool, in: view).performClick(nil)
        try drag(view, in: window, from: CGPoint(x: 150, y: 180), to: CGPoint(x: 350, y: 280))
        let before = view.marks
        try drag(view, in: window, from: CGPoint(x: 250, y: 230), to: CGPoint(x: 280, y: 250))
        XCTAssertEqual(view.marks.count, 1)
        XCTAssertEqual(view.marks[0], before[0].translated(dx: 30, dy: 20))
        view.undoMark()
        XCTAssertEqual(view.marks, before)
      }
    }
  }

  @MainActor
  func testClickDoesNotCreateInvisibleLineOrPolluteUndo() throws {
    for tool in [Tool.line, .arrow] {
      try withCanvas { view, window in
        try button(tool, in: view).performClick(nil)
        try drag(view, in: window, from: CGPoint(x: 150, y: 180), to: CGPoint(x: 350, y: 280))
        try drag(view, in: window, from: CGPoint(x: 500, y: 400), to: CGPoint(x: 500, y: 400))
        XCTAssertEqual(view.marks.count, 1)
        view.undoMark()
        XCTAssertTrue(view.marks.isEmpty)
      }
    }
  }

  @MainActor
  func testSelectionModeCanAdjustUnselectedArrowEndpointImmediately() throws {
    try withCanvas { view, window in
      let original = Mark(tool: .arrow, a: CGPoint(x: 150, y: 180), b: CGPoint(x: 350, y: 280))
      view.marks = [original]
      XCTAssertNil(view.selectedMark)
      try drag(view, in: window, from: original.b, to: CGPoint(x: 400, y: 320))
      XCTAssertEqual(view.marks.count, 1)
      XCTAssertEqual(view.marks[0].b, CGPoint(x: 400, y: 320))
      view.undoMark()
      XCTAssertEqual(view.marks, [original])
    }
  }

  @MainActor
  func testReapplyingSameStyleDoesNotConsumeUndoOrDiscardRedo() throws {
    try withCanvas { view, _ in
      let mark = Mark(tool: .rect, a: CGPoint(x: 150, y: 180), b: CGPoint(x: 350, y: 280))
      view.marks = [mark]
      view.selectAnnotation(at: mark.a)
      view.applySelectedStyle(MarkStyle(color: .systemBlue))
      let changed = view.marks
      view.applySelectedStyle(changed[0].style)
      view.undoMark()
      XCTAssertEqual(view.marks, [mark], "An unchanged style is not an edit")
      view.selectAnnotation(at: mark.a)
      view.applySelectedStyle(mark.style)
      view.redoMark()
      XCTAssertEqual(view.marks, changed, "An unchanged style must preserve pending redo")
    }
  }

  @MainActor
  func testTextToolDoubleClickEditsExistingTextAndUnchangedCommitPreservesUndo() throws {
    try withCanvas { view, window in
      try button(.text, in: view).performClick(nil)
      let original = Mark(tool: .text, a: CGPoint(x: 150, y: 180), b: CGPoint(x: 150, y: 180), text: "Snapin")
      view.marks = [original]
      view.selectAnnotation(at: original.a)
      view.nudge(keyCode: 124, fast: false, resize: false)
      let moved = view.marks
      view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 155, y: 185), in: window, clicks: 2))
      let editor = try XCTUnwrap(view.subviews.compactMap { $0 as? InlineTextField }.first)
      XCTAssertEqual(editor.stringValue, "Snapin")
      try button(.none, in: view).performClick(nil)
      XCTAssertEqual(view.marks, moved)
      view.undoMark()
      XCTAssertEqual(view.marks, [original], "Opening and leaving text unchanged must not consume undo")
    }
  }

  @MainActor
  func testClearingExistingTextDeletesItWithUndoRecovery() throws {
    try withCanvas { view, window in
      try button(.text, in: view).performClick(nil)
      let original = Mark(tool: .text, a: CGPoint(x: 150, y: 180), b: CGPoint(x: 150, y: 180), text: "Snapin")
      view.marks = [original]
      view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 155, y: 185), in: window, clicks: 2))
      let editor = try XCTUnwrap(view.subviews.compactMap { $0 as? InlineTextField }.first)
      editor.stringValue = ""
      try button(.none, in: view).performClick(nil)
      XCTAssertTrue(view.marks.isEmpty)
      view.undoMark()
      XCTAssertEqual(view.marks, [original])
    }
  }

  @MainActor
  func testLongGestureSessionHasBoundedAtomicUndoAndRedoWithoutDeletingOldContent() throws {
    try withCanvas { view, window in
      try button(.line, in: view).performClick(nil)
      let original = Mark(tool: .line, a: CGPoint(x: 150, y: 180), b: CGPoint(x: 350, y: 280))
      view.marks = [original]
      let crop = view.sel
      for _ in 0..<105 {
        let mark = view.marks[0]
        let middle = CGPoint(x: (mark.a.x + mark.b.x) / 2, y: (mark.a.y + mark.b.y) / 2)
        try drag(view, in: window, from: middle, to: CGPoint(x: middle.x + 1, y: middle.y))
      }
      let final = view.marks
      XCTAssertEqual(final, [original.translated(dx: 105, dy: 0)])
      for _ in 0..<100 { view.undoMark() }
      let boundary = [original.translated(dx: 5, dy: 0)]
      XCTAssertEqual(view.marks, boundary, "Keep the latest 100 complete gestures")
      view.undoMark()
      XCTAssertEqual(view.marks, boundary, "Exhausting bounded history must not synthesize deletion")
      for _ in 0..<100 { view.redoMark() }
      XCTAssertEqual(view.marks, final)
      XCTAssertEqual(view.sel, crop)
      for _ in 0..<100 { view.undoMark() }
      XCTAssertEqual(view.marks, boundary, "Redo must use the same bounded history policy")
    }
  }

  @MainActor
  func testStationaryGestureAfterUndoDoesNotDiscardRedo() throws {
    try withCanvas { view, window in
      try button(.line, in: view).performClick(nil)
      try drag(view, in: window, from: CGPoint(x: 150, y: 180), to: CGPoint(x: 350, y: 280))
      let before = view.marks
      try drag(view, in: window, from: CGPoint(x: 250, y: 230), to: CGPoint(x: 270, y: 240))
      let moved = view.marks
      view.undoMark()
      XCTAssertEqual(view.marks, before)
      try drag(view, in: window, from: CGPoint(x: 250, y: 230), to: CGPoint(x: 250, y: 230))
      view.redoMark()
      XCTAssertEqual(view.marks, moved, "An unmodified gesture must leave redo available")
      view.undoMark()
      XCTAssertEqual(view.marks, before, "A drag, regardless of event count, is one edit")
    }
  }
}
