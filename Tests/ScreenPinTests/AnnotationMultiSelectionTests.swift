import AppKit
import XCTest

@testable import ScreenPin

final class AnnotationMultiSelectionTests: XCTestCase {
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
    // Deliberately never show a test surface or read/write the real clipboard.
    try body(view, window)
  }

  private func rect(_ x: CGFloat, _ y: CGFloat, width: CGFloat = 80, height: CGFloat = 60,
    style: MarkStyle = MarkStyle()) -> Mark {
    Mark(tool: .rect, a: CGPoint(x: x, y: y), b: CGPoint(x: x + width, y: y + height), style: style)
  }

  @MainActor
  private func event(_ type: NSEvent.EventType, _ point: CGPoint, in window: NSWindow,
    shift: Bool = false) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
      modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: window.windowNumber,
      context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
  }

  @MainActor
  private func drag(_ view: Overlay, window: NSWindow, from start: CGPoint, to end: CGPoint) throws {
    view.mouseDown(with: try event(.leftMouseDown, start, in: window))
    view.mouseDragged(with: try event(.leftMouseDragged, start, in: window))
    view.mouseUp(with: try event(.leftMouseUp, end, in: window))
  }

  @MainActor
  private func button(_ identifier: String, in parent: NSView) -> NSButton? {
    for child in parent.subviews {
      if let button = child as? NSButton, button.identifier?.rawValue == identifier { return button }
      if let result = button(identifier, in: child) { return result }
    }
    return nil
  }

  @MainActor
  func testShiftClickTogglesTopmostAnnotationWithoutDrawingOrChangingCrop() throws {
    try withCanvas { view, window in
      let first = rect(120, 150), second = rect(400, 350)
      view.marks = [first, second, second]
      view.selectAnnotation(at: first.a)
      let crop = view.sel
      try XCTUnwrap(button(Tool.rect.rawValue, in: view)).performClick(nil)
      // The drawing tool remains active, but Shift-click is an explicit selection gesture.
      for (point, expected) in [(first.a, Set([0])), (second.a, Set([0, 2])), (second.a, Set([0]))] {
        view.mouseDown(with: try event(.leftMouseDown, point, in: window, shift: true))
        view.mouseUp(with: try event(.leftMouseUp, point, in: window, shift: true))
        XCTAssertEqual(view.selectedMarks, expected)
      }
      XCTAssertEqual(view.marks, [first, second, second])
      XCTAssertEqual(view.sel, crop)
      XCTAssertEqual(button(Tool.rect.rawValue, in: view)?.state, .on)
    }
  }

  @MainActor
  func testGroupDragOnShapeCornerMovesAllAndHasOneUndoStep() throws {
    try withCanvas { view, window in
      view.marks = [rect(120, 150), rect(400, 350), rect(600, 450)]
      try XCTUnwrap(button(Tool.rect.rawValue, in: view)).performClick(nil)
      view.selectAnnotation(at: view.marks[0].a)
      view.selectAnnotation(at: view.marks[1].a, extending: true)
      XCTAssertNil(view.selectedMark, "A group must not expose a single resize target")
      let before = view.marks, crop = view.sel
      try drag(view, window: window, from: before[0].a,
        to: CGPoint(x: before[0].a.x + 40, y: before[0].a.y + 30))
      XCTAssertEqual(view.marks[0], before[0].translated(dx: 40, dy: 30))
      XCTAssertEqual(view.marks[1], before[1].translated(dx: 40, dy: 30))
      XCTAssertEqual(view.marks[2], before[2])
      XCTAssertEqual(view.sel, crop)
      let moved = view.marks
      view.undoMark()
      XCTAssertEqual(view.marks, before)
      view.redoMark()
      XCTAssertEqual(view.marks, moved)
    }
  }

  @MainActor
  func testGroupDragClampsTogetherWithoutChangingRelativeOffsets() throws {
    try withCanvas { view, window in
      view.marks = [rect(120, 150), rect(650, 500)]
      view.selectAll(nil)
      let before = view.marks
      try drag(view, window: window, from: before[0].a, to: CGPoint(x: 1500, y: 1500))
      let delta = CGPoint(x: view.marks[0].a.x - before[0].a.x, y: view.marks[0].a.y - before[0].a.y)
      XCTAssertEqual(view.marks[1], before[1].translated(dx: delta.x, dy: delta.y))
      XCTAssertEqual(AnnotationSelection.bounds(of: view.selectedMarks, in: view.marks)?.maxX, view.sel?.maxX)
      XCTAssertEqual(AnnotationSelection.bounds(of: view.selectedMarks, in: view.marks)?.maxY, view.sel?.maxY)
    }
  }

  @MainActor
  func testGroupNudgeAndDeleteAreAtomicAndDoNotChangeUnselectedAnnotations() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350), rect(600, 450)]
      view.selectAnnotation(at: view.marks[0].a)
      view.selectAnnotation(at: view.marks[1].a, extending: true)
      let before = view.marks
      view.nudge(keyCode: 124, fast: true, resize: false)
      XCTAssertEqual(view.marks[0], before[0].translated(dx: 10, dy: 0))
      XCTAssertEqual(view.marks[1], before[1].translated(dx: 10, dy: 0))
      XCTAssertEqual(view.marks[2], before[2])
      view.deleteSelectedMark()
      XCTAssertEqual(view.marks, [before[2]])
      XCTAssertTrue(view.selectedMarks.isEmpty)
      view.undoMark()
      XCTAssertEqual(view.marks.count, 3)
      view.undoMark()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testGroupStyleIsOneUndoAndUnchangedStylePreservesRedo() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350)]
      view.selectAll(nil)
      let before = view.marks
      let style = MarkStyle(color: .systemBlue, lineWidth: 5)
      view.applySelectedStyle(style)
      let after = view.marks
      XCTAssertTrue(after.allSatisfy { $0.style == style })
      view.applySelectedStyle(style)
      view.undoMark()
      XCTAssertEqual(view.marks, before)
      view.selectAll(nil)
      view.applySelectedStyle(before[0].style)
      view.redoMark()
      XCTAssertEqual(view.marks, after)
    }
  }

  @MainActor
  func testToolbarColorChangePreservesEachAnnotationsOtherStyleProperties() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150, style: MarkStyle(lineWidth: 2)),
        rect(400, 350, style: MarkStyle(lineWidth: 8, dashed: true))]
      view.selectAll(nil)
      try XCTUnwrap(button("蓝", in: view)).performClick(nil)
      XCTAssertTrue(view.marks.allSatisfy { $0.style.color == .systemBlue })
      XCTAssertEqual(view.marks[0].style.lineWidth, 2)
      XCTAssertEqual(view.marks[1].style.lineWidth, 8)
      XCTAssertTrue(view.marks[1].style.dashed)
    }
  }

  @MainActor
  func testDuplicateSelectedPreservesPaintOrderSelectsCopiesAndUndoesTogether() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350), rect(600, 450)]
      view.selectAnnotation(at: view.marks[0].a)
      view.selectAnnotation(at: view.marks[2].a, extending: true)
      let before = view.marks
      view.duplicateSelectedMarks()
      XCTAssertEqual(view.marks.count, 5)
      XCTAssertEqual(Array(view.marks.prefix(3)), before)
      XCTAssertEqual(view.marks[3], before[0].translated(dx: 12, dy: -12))
      XCTAssertEqual(view.marks[4], before[2].translated(dx: 12, dy: -12))
      XCTAssertEqual(view.selectedMarks, [3, 4])
      view.undoMark()
      XCTAssertEqual(view.marks, before)
      view.redoMark()
      XCTAssertEqual(view.marks.count, 5)
    }
  }

  @MainActor
  func testDuplicateRespectsAnnotationLimit() throws {
    try withCanvas { view, _ in
      view.marks = Array(repeating: rect(120, 150), count: ImportedContentLimits.maximumMarks)
      view.selectAnnotation(at: view.marks[0].a)
      view.duplicateSelectedMarks()
      XCTAssertEqual(view.marks.count, ImportedContentLimits.maximumMarks)
    }
  }

  @MainActor
  func testAlignIsAtomicKeepsCropAndDoesNotMoveUnselectedMarks() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350), rect(600, 450)]
      view.selectAnnotation(at: view.marks[0].a)
      view.selectAnnotation(at: view.marks[1].a, extending: true)
      let before = view.marks, crop = view.sel
      view.arrangeSelectedMarks(.left)
      XCTAssertEqual(view.marks[0].a.x, 120)
      XCTAssertEqual(view.marks[1].a.x, 120)
      XCTAssertEqual(view.marks[2], before[2])
      XCTAssertEqual(view.sel, crop)
      view.undoMark()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testStyleCopyPasteUsesSelectionAndOneUndo() throws {
    try withCanvas { view, _ in
      let style = MarkStyle(color: .systemBlue, lineWidth: 8, dashed: true)
      view.marks = [rect(120, 150, style: style), rect(400, 350), rect(600, 450)]
      view.selectAnnotation(at: view.marks[0].a)
      view.copySelectedStyle()
      view.selectAnnotation(at: view.marks[1].a)
      view.selectAnnotation(at: view.marks[2].a, extending: true)
      let before = view.marks
      view.pasteSelectedStyle()
      XCTAssertTrue(view.marks.allSatisfy { $0.style == style })
      view.undoMark()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testContextMenuOnlyEnablesValidOperations() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350)]
      view.selectAll(nil)
      let menu = view.annotationMenu()
      XCTAssertEqual(menu.items.map(\.title).filter { !$0.isEmpty },
        ["复制所选", "删除所选", "复制样式", "粘贴样式", "对齐与分布"])
      XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.title == "粘贴样式" }).isEnabled)
      let align = try XCTUnwrap(menu.items.last?.submenu)
      XCTAssertTrue(try XCTUnwrap(align.items.first { $0.title == "左对齐" }).isEnabled)
      XCTAssertFalse(try XCTUnwrap(align.items.first { $0.title == "水平等距" }).isEnabled)
    }
  }

  @MainActor
  func testArrangementGeometrySupportsAllEdgesAndSpacingWithStableExtents() {
    let marks = [rect(300, 400, width: 40, height: 30), rect(100, 100, width: 50, height: 40),
      rect(180, 250, width: 20, height: 50)]
    let selected: Set<Int> = [0, 1, 2]
    let group = AnnotationSelection.bounds(of: selected, in: marks)!
    for action in AnnotationSelection.Arrangement.allCases {
      let after = AnnotationSelection.arranged(marks, selected: selected, using: action)
      let boxes = after.map(\.boundingBox)
      for index in marks.indices { XCTAssertEqual(boxes[index].size, marks[index].boundingBox.size) }
      switch action {
      case .left: XCTAssertTrue(boxes.allSatisfy { $0.minX == group.minX })
      case .horizontalCenter: XCTAssertTrue(boxes.allSatisfy { $0.midX == group.midX })
      case .right: XCTAssertTrue(boxes.allSatisfy { $0.maxX == group.maxX })
      case .top: XCTAssertTrue(boxes.allSatisfy { $0.maxY == group.maxY })
      case .verticalCenter: XCTAssertTrue(boxes.allSatisfy { $0.midY == group.midY })
      case .bottom: XCTAssertTrue(boxes.allSatisfy { $0.minY == group.minY })
      case .horizontalSpacing:
        let sorted = boxes.sorted { $0.minX < $1.minX }
        XCTAssertEqual(sorted[0].minX, group.minX)
        XCTAssertEqual(sorted[2].maxX, group.maxX)
        XCTAssertEqual(sorted[1].minX - sorted[0].maxX, sorted[2].minX - sorted[1].maxX)
      case .verticalSpacing:
        let sorted = boxes.sorted { $0.minY < $1.minY }
        XCTAssertEqual(sorted[0].minY, group.minY)
        XCTAssertEqual(sorted[2].maxY, group.maxY)
        XCTAssertEqual(sorted[1].minY - sorted[0].maxY, sorted[2].minY - sorted[1].maxY)
      }
    }
    XCTAssertEqual(AnnotationSelection.arranged(marks, selected: [0], using: .left), marks)
    XCTAssertEqual(AnnotationSelection.arranged(marks, selected: [0, 1], using: .horizontalSpacing), marks)
    XCTAssertEqual(AnnotationSelection.validIndices([-1, 0, 99], in: marks), [0])
  }

  @MainActor
  func testEmptySelectionOperationsDoNotMutateCanvas() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150)]
      let before = view.marks
      view.duplicateSelectedMarks()
      view.deleteSelectedMark()
      view.arrangeSelectedMarks(.top)
      view.copySelectedStyle()
      view.pasteSelectedStyle()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testCommandAAndDOperateOnCanvasWithoutChangingCaptureClipboardShortcut() throws {
    try withCanvas { view, window in
      view.marks = [rect(120, 150), rect(400, 350)]
      @MainActor func command(_ key: String, code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
      }
      view.keyDown(with: try command("a", code: 0))
      XCTAssertEqual(view.selectedMarks, [0, 1])
      view.keyDown(with: try command("d", code: 2))
      XCTAssertEqual(view.marks.count, 4)
      XCTAssertEqual(view.selectedMarks, [2, 3])
      // Command-C intentionally remains the existing image-copy operation, not mark serialization.
      XCTAssertTrue(view.responds(to: #selector(NSText.copy(_:))))
    }
  }

  @MainActor
  func testSelectAllDuringInlineTextEditingSelectsOnlyTextAndDuplicateIsIgnored() throws {
    try withCanvas { view, window in
      view.marks = [rect(120, 150), rect(400, 350)]
      try XCTUnwrap(button(Tool.text.rawValue, in: view)).performClick(nil)
      view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 250, y: 280), in: window))
      let editor = try XCTUnwrap(view.subviews.compactMap { $0 as? InlineTextField }.first)
      let fieldEditor = try XCTUnwrap(editor.currentEditor() as? NSTextView)
      fieldEditor.string = "Snapin text"
      fieldEditor.setSelectedRange(NSRange(location: fieldEditor.string.utf16.count, length: 0))
      let before = view.marks
      view.selectAll(nil)
      XCTAssertEqual(fieldEditor.selectedRange(), NSRange(location: 0, length: fieldEditor.string.utf16.count))
      XCTAssertTrue(view.selectedMarks.isEmpty)
      view.duplicateSelectedMarks()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testContinuousShapeToolStartsAnotherShapeOutsideSelectedGroup() throws {
    try withCanvas { view, window in
      try XCTUnwrap(button(Tool.rect.rawValue, in: view)).performClick(nil)
      view.marks = [rect(120, 150), rect(400, 350)]
      view.selectAll(nil)
      let before = view.marks
      try drag(view, window: window, from: CGPoint(x: 560, y: 450), to: CGPoint(x: 700, y: 540))
      XCTAssertEqual(view.marks.count, 3)
      XCTAssertEqual(Array(view.marks.prefix(2)), before)
      XCTAssertEqual(view.selectedMarks, [2])
      XCTAssertEqual(button(Tool.rect.rawValue, in: view)?.state, .on)
      view.undoMark()
      XCTAssertEqual(view.marks, before)
    }
  }

  @MainActor
  func testGroupSelectionChromeNeverChangesRenderedPixels() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350)]
      let before = try ImageEncoding.png(XCTUnwrap(view.rendered()))
      view.selectAll(nil)
      let selected = try ImageEncoding.png(XCTUnwrap(view.rendered()))
      XCTAssertEqual(selected, before)
    }
  }

  @MainActor
  func testDuplicationAlsoRespectsTotalPathPointBudget() throws {
    try withCanvas { view, _ in
      let points = Array(repeating: CGPoint(x: 120, y: 150), count: ImportedContentLimits.maximumTotalPoints)
      view.marks = [Mark(tool: .pen, a: points[0], b: points[0], points: points)]
      view.selectAll(nil)
      view.duplicateSelectedMarks()
      XCTAssertEqual(view.marks.count, 1)
    }
  }

  @MainActor
  func testContextPreparationPreservesGroupEvenInEmptyInteriorAndNeverClearsCrop() throws {
    try withCanvas { view, _ in
      view.marks = [rect(120, 150), rect(400, 350), rect(600, 450)]
      view.selectAnnotation(at: view.marks[0].a)
      view.selectAnnotation(at: view.marks[1].a, extending: true)
      let before = view.marks, crop = view.sel
      XCTAssertTrue(view.prepareAnnotationContext(at: CGPoint(x: 300, y: 280)))
      XCTAssertEqual(view.selectedMarks, [0, 1])
      XCTAssertEqual(view.marks, before)
      XCTAssertEqual(view.sel, crop)
      XCTAssertTrue(view.prepareAnnotationContext(at: view.marks[1].a))
      XCTAssertEqual(view.selectedMarks, [0, 1])
      XCTAssertTrue(view.prepareAnnotationContext(at: view.marks[2].a))
      XCTAssertEqual(view.selectedMarks, [2])
      XCTAssertEqual(view.sel, crop)
      XCTAssertFalse(view.prepareAnnotationContext(at: CGPoint(x: 780, y: 580)))
      XCTAssertEqual(view.sel, crop)
    }
  }
}
