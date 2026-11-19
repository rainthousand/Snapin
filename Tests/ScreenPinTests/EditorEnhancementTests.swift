import AppKit
import XCTest

@testable import ScreenPin

final class EditorEnhancementTests: XCTestCase {
  @MainActor
  private func view(
    candidates: [CGRect] = [], selection: CGRect? = nil,
    commit: @escaping (CGRect) -> Void = { _ in }
  ) throws -> Overlay {
    let cg = try fixtureImage()
    return Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 450, height: 120)), cg: cg, mode: .capture,
      done: {}, windowCandidates: candidates, initialSelection: selection,
      onSelectionCommitted: commit)
  }
  private func event(
    _ type: NSEvent.EventType, _ point: CGPoint, modifiers: NSEvent.ModifierFlags = []
  ) throws -> NSEvent {
    try XCTUnwrap(
      NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
  }
  func testSquareSelectionClampsWithoutLosingAspectRatio() {
    let box = SelectionGeometry.constrainedRectangle(
      from: CGPoint(x: 90, y: 10), to: CGPoint(x: 200, y: 200),
      within: CGRect(x: 0, y: 0, width: 100, height: 100), square: true)
    XCTAssertEqual(box, CGRect(x: 90, y: 10, width: 10, height: 10))
    let reverse = SelectionGeometry.constrainedRectangle(
      from: CGPoint(x: 80, y: 80), to: CGPoint(x: 30, y: 60),
      within: CGRect(x: 0, y: 0, width: 100, height: 100), square: true)
    XCTAssertEqual(reverse, CGRect(x: 30, y: 30, width: 50, height: 50))
  }
  @MainActor func testShapeHitTestingDoesNotSelectEmptyInterior() {
    let rect = Mark(tool: .rect, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 110, y: 110))
    XCTAssertTrue(rect.hitTest(CGPoint(x: 10, y: 60)))
    XCTAssertFalse(rect.hitTest(CGPoint(x: 60, y: 60)))
    var ellipse = rect
    ellipse.tool = .ellipse
    XCTAssertTrue(ellipse.hitTest(CGPoint(x: 60, y: 110)))
    XCTAssertFalse(ellipse.hitTest(CGPoint(x: 10, y: 10)))
    var arrow = rect
    arrow.tool = .arrow
    XCTAssertTrue(arrow.hitTest(CGPoint(x: 60, y: 60)))
    XCTAssertFalse(arrow.hitTest(CGPoint(x: 20, y: 100)))
  }
  @MainActor func testPenMoveResizePreservesAllPoints() {
    let mark = Mark(
      tool: .pen, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 30, y: 30),
      points: [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 30), CGPoint(x: 30, y: 20)])
    XCTAssertEqual(mark.translated(dx: 5, dy: 7).points[1], CGPoint(x: 25, y: 37))
    let resized = mark.resized(to: CGRect(x: 100, y: 100, width: 40, height: 60))
    XCTAssertEqual(
      resized.points, [CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 160), CGPoint(x: 140, y: 130)])
  }
  @MainActor func testSelectedStyleDeleteAndMoveAreUndoable() throws {
    let view = try view(selection: CGRect(x: 0, y: 0, width: 400, height: 120))
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 80, y: 80))]
    view.selectAnnotation(at: CGPoint(x: 20, y: 50))
    XCTAssertEqual(view.selectedMark, 0)
    view.applySelectedStyle(MarkStyle(color: .systemBlue, lineWidth: 8, fontSize: 24))
    XCTAssertEqual(view.marks[0].style.lineWidth, 8)
    view.undoMark()
    XCTAssertEqual(view.marks[0].style.lineWidth, 3)
    view.redoMark()
    XCTAssertEqual(view.marks[0].style.lineWidth, 8)
    view.selectAnnotation(at: CGPoint(x: 20, y: 50))
    view.nudge(keyCode: 124, fast: false, resize: false)
    XCTAssertEqual(view.marks[0].a.x, 20.5)
    XCTAssertEqual(view.sel?.minX, 0)
    view.undoMark()
    XCTAssertEqual(view.marks[0].a.x, 20)
    view.selectAnnotation(at: CGPoint(x: 20, y: 50))
    view.deleteSelectedMark()
    XCTAssertTrue(view.marks.isEmpty)
    view.undoMark()
    XCTAssertEqual(view.marks.count, 1)
  }
  @MainActor func testSingleClickSelectsFrontmostCandidateButDragRemainsFreeform() throws {
    let front = CGRect(x: 20, y: 20, width: 100, height: 80)
    var committed: CGRect?
    let view = try view(
      candidates: [front, CGRect(x: 0, y: 0, width: 300, height: 120)], commit: { committed = $0 })
    try view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 50, y: 50)))
    try view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 50, y: 50)))
    XCTAssertEqual(view.sel, front)
    XCTAssertEqual(committed, front)
    let free = try self.view(candidates: [front])
    try free.mouseDown(with: event(.leftMouseDown, CGPoint(x: 50, y: 50)))
    try free.mouseUp(with: event(.leftMouseUp, CGPoint(x: 90, y: 80)))
    XCTAssertEqual(free.sel, CGRect(x: 50, y: 50, width: 40, height: 30))
  }
  @MainActor func testInitialSelectionClippedToCurrentScreen() throws {
    let view = try view(selection: CGRect(x: 400, y: 100, width: 100, height: 100))
    XCTAssertEqual(view.sel, CGRect(x: 400, y: 100, width: 50, height: 20))
  }
  @MainActor func testSelectionDragAndAnnotationResizeUndo() throws {
    let view = try view(selection: CGRect(x: 0, y: 0, width: 400, height: 120))
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 30, y: 30), b: CGPoint(x: 80, y: 80))]
    view.selectAnnotation(at: CGPoint(x: 30, y: 50))
    try view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 80, y: 80)))
    try view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 100, y: 90)))
    XCTAssertEqual(view.marks[0].b, CGPoint(x: 100, y: 90))
    view.undoMark()
    XCTAssertEqual(view.marks[0].b, CGPoint(x: 80, y: 80))
  }
  @MainActor func testNewDrawingToolsRenderAtRetinaDimensions() throws {
    let cg = try fixtureImage()
    for tool in [Tool.ellipse, .pen, .number] {
      let mark = Mark(
        tool: tool, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 70, y: 70), text: "1",
        style: MarkStyle(color: .systemBlue, lineWidth: 5, fontSize: 24),
        points: [CGPoint(x: 20, y: 20), CGPoint(x: 70, y: 70)])
      let result = try XCTUnwrap(
        CaptureRenderer.render(
          source: cg, selection: CGRect(x: 0, y: 0, width: 100, height: 100),
          bounds: CGRect(x: 0, y: 0, width: 450, height: 120), marks: [mark]))
      XCTAssertEqual(result.width, 200)
      XCTAssertEqual(result.height, 200)
    }
  }

  @MainActor func testTextEditingFeelsInlineAndMatchesFinalAnnotationStyle() throws {
    let overlay = try view(selection: CGRect(x: 0, y: 0, width: 400, height: 120))
    let window = NSWindow(contentRect: overlay.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = overlay
    let buttons = descendants(of: overlay).compactMap { $0 as? NSButton }
    try XCTUnwrap(buttons.first { $0.identifier?.rawValue == Tool.text.rawValue }).performClick(nil)
    try overlay.mouseDown(with: event(.leftMouseDown, CGPoint(x: 40, y: 40)))

    let editor = try XCTUnwrap(descendants(of: overlay).compactMap { $0 as? NSTextField }
      .first(where: \.isEditable))
    let inlineEditor = try XCTUnwrap(editor as? InlineTextField)
    XCTAssertFalse(editor.isBezeled)
    XCTAssertFalse(editor.isBordered)
    XCTAssertFalse(editor.drawsBackground)
    XCTAssertEqual(editor.focusRingType, .none)
    XCTAssertNil(editor.placeholderString, "The text tool already explains intent; focus should start with a caret")
    XCTAssertEqual(editor.textColor, .systemRed)
    XCTAssertEqual(editor.font?.pointSize, 18)
    let fieldEditor = try XCTUnwrap(editor.currentEditor() as? NSTextView)
    XCTAssertTrue(window.firstResponder === fieldEditor, "Clicking the canvas should immediately focus the caret")
    XCTAssertEqual(inlineEditor.annotationOrigin.x, 40, accuracy: 0.01)
    XCTAssertEqual(inlineEditor.annotationOrigin.y, 40, accuracy: 0.01)
    let font = try XCTUnwrap(editor.font)
    let lineHeight = ceil(font.ascender - font.descender + font.leading)
    XCTAssertEqual(editor.frame.height - lineHeight, ChromeMetrics.textVerticalPadding * 2,
      accuracy: 0.01, "The text should have balanced vertical breathing room")

    let scrollUp = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
      wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0))
    overlay.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: scrollUp)))
    XCTAssertEqual(editor.font?.pointSize, 24, "Scrolling up should enlarge the active text")
    let scrollDown = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
      wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0))
    overlay.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: scrollDown)))
    XCTAssertEqual(editor.font?.pointSize, 18, "Scrolling down should reduce the active text")

    // All wheel sizes must also exist in the visible picker (80/96 used to be missing).
    for expected in [24, 32, 48, 64, 80, 96] {
      overlay.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: scrollUp)))
      XCTAssertEqual(editor.font?.pointSize, CGFloat(expected))
      let picker = descendants(of: overlay).compactMap { $0 as? NSPopUpButton }.first {
        $0.accessibilityLabel() == "标注字号"
      }
      XCTAssertEqual(picker?.titleOfSelectedItem, String(expected))
    }

    fieldEditor.string = "正在输入"
    overlay.applySelectedStyle(MarkStyle(color: .systemBlue, lineWidth: 3, fontSize: 32))
    XCTAssertEqual(editor.textColor, .systemBlue, "Color changes should update the active text in place")
    XCTAssertEqual(editor.font?.pointSize, 32, "Font changes should update the active text in place")
    XCTAssertEqual(fieldEditor.textColor, .systemBlue, "The active AppKit field editor must change color too")
    XCTAssertEqual(fieldEditor.typingAttributes[.foregroundColor] as? NSColor, .systemBlue,
      "Characters typed after a color change must use the new color")
    XCTAssertEqual(fieldEditor.textStorage?.attribute(
      .foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBlue,
      "Characters already typed must update immediately")

    let initialWidth = editor.frame.width
    editor.stringValue = "这是一段会自然展开的截图文字"
    overlay.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: editor))
    XCTAssertGreaterThan(editor.frame.width, initialWidth)
    try XCTUnwrap(buttons.first { $0.identifier?.rawValue == Tool.none.rawValue }).performClick(nil)
    let committed = try XCTUnwrap(overlay.marks.last)
    XCTAssertEqual(committed.text, "这是一段会自然展开的截图文字")
    XCTAssertEqual(committed.style.color, .systemBlue)
    XCTAssertEqual(committed.style.fontSize, 32)
    XCTAssertEqual(committed.a.x, 40, accuracy: 0.01)
    XCTAssertEqual(committed.a.y, 40, accuracy: 0.01,
      "Committing text must not jump away from its in-field baseline")
  }

  @MainActor func testInlineTextEditorSupportsStandardEditingShortcuts() throws {
    let application = NSApplication.shared
    StandardEditMenu.install(in: application)
    let overlay = try view(selection: CGRect(x: 0, y: 0, width: 400, height: 120))
    let window = CaptureWindow(screenFrame: overlay.bounds, overlay: overlay)
    let buttons = descendants(of: overlay).compactMap { $0 as? NSButton }
    try XCTUnwrap(buttons.first { $0.identifier?.rawValue == Tool.text.rawValue }).performClick(nil)
    try overlay.mouseDown(with: event(.leftMouseDown, CGPoint(x: 40, y: 40)))

    let editor = try XCTUnwrap(
      descendants(of: overlay).compactMap { $0 as? NSTextField }.first(where: \.isEditable))
    let fieldEditor = try XCTUnwrap(editor.currentEditor() as? NSTextView)
    XCTAssertTrue(window.firstResponder === fieldEditor)
    fieldEditor.allowsUndo = true

    fieldEditor.string = "ScreenPin text"
    fieldEditor.setSelectedRange(NSRange(location: fieldEditor.string.utf16.count, length: 0))
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("a", keyCode: 0)))
    XCTAssertEqual(
      fieldEditor.selectedRange(), NSRange(location: 0, length: fieldEditor.string.utf16.count),
      "Command-A should select all text in the active inline editor")

    let pasteboard = NSPasteboard.general
    let originalClipboardText = pasteboard.string(forType: .string)
    defer {
      pasteboard.clearContents()
      if let originalClipboardText { pasteboard.setString(originalClipboardText, forType: .string) }
    }
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("c", keyCode: 8)))
    XCTAssertEqual(pasteboard.string(forType: .string), "ScreenPin text")
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("x", keyCode: 7)))
    XCTAssertEqual(fieldEditor.string, "", "Command-X should cut the selected text")

    pasteboard.clearContents()
    pasteboard.setString("Pasted text", forType: .string)
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("v", keyCode: 9)))
    XCTAssertEqual(fieldEditor.string, "Pasted text", "Command-V should paste into the active editor")

    // Isolate the undo assertion from the preceding cut operation: AppKit may group adjacent
    // clipboard edits, but a fresh paste must always create a reversible text edit.
    fieldEditor.string = ""
    fieldEditor.undoManager?.removeAllActions()
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("v", keyCode: 9)))
    XCTAssertEqual(fieldEditor.string, "Pasted text")
    XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("z", keyCode: 6)))
    XCTAssertEqual(fieldEditor.string, "", "Command-Z should undo the latest text edit, not canvas marks")
    XCTAssertTrue(
      window.performKeyEquivalent(with: try commandKey("z", keyCode: 6, shift: true)))
    XCTAssertEqual(fieldEditor.string, "Pasted text", "Shift-Command-Z should redo the text edit")
  }

  @MainActor func testHorizontalArrowEndpointCanChangeAngleAndUndo() throws {
    let view = try view(selection: CGRect(x: 0, y: 0, width: 400, height: 120))
    view.marks = [Mark(tool: .arrow, a: CGPoint(x: 30, y: 30), b: CGPoint(x: 100, y: 30))]
    view.selectAnnotation(at: CGPoint(x: 60, y: 30))
    try view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 100, y: 30)))
    try view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 100, y: 90)))
    XCTAssertEqual(view.marks[0].a, CGPoint(x: 30, y: 30))
    XCTAssertEqual(view.marks[0].b, CGPoint(x: 100, y: 90))
    view.undoMark()
    XCTAssertEqual(view.marks[0].b, CGPoint(x: 100, y: 30))
  }

  @MainActor func testToolbarsStayInsideNarrowScreen() throws {
    let view = try view(selection: CGRect(x: 410, y: 100, width: 30, height: 15))
    let stacks = view.subviews.compactMap { $0 as? NSStackView }.filter { !$0.isHidden }
    XCTAssertFalse(stacks.isEmpty)
    for stack in stacks {
      XCTAssertGreaterThanOrEqual(stack.frame.minX, 0)
      XCTAssertLessThanOrEqual(stack.frame.maxX, view.bounds.maxX)
      XCTAssertGreaterThanOrEqual(stack.frame.minY, 0)
      XCTAssertLessThanOrEqual(stack.frame.maxY, view.bounds.maxY)
    }
  }

  @MainActor func testScrollCaptureClosesOverlayBeforeStartingFlow() throws {
    let cg = try fixtureImage()
    var events: [String] = []
    let view = Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 450, height: 120)), cg: cg, mode: .scroll,
      done: { events.append("closed") }, onSelectionCommitted: { _ in events.append("selection") },
      onScrollCapture: { _ in events.append("scroll") })
    try view.mouseDown(with: event(.leftMouseDown, CGPoint(x: 20, y: 20)))
    try view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 120, y: 100)))
    XCTAssertTrue(view.closed)
    XCTAssertEqual(events, ["selection", "closed", "scroll"])
    try view.mouseUp(with: event(.leftMouseUp, CGPoint(x: 120, y: 100)))
    XCTAssertEqual(events.count, 3)
  }

  @MainActor private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants(of:))
  }

  private func commandKey(_ character: String, keyCode: UInt16, shift: Bool = false) throws
    -> NSEvent
  {
    var modifiers: NSEvent.ModifierFlags = .command
    if shift { modifiers.insert(.shift) }
    return try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
      windowNumber: 0, context: nil, characters: character,
      charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode))
  }
}
