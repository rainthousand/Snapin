import AppKit
import XCTest
@testable import ScreenPin

final class SelectionPolishTests: XCTestCase {
  @MainActor
  private final class FocusProbeWindow: NSWindow {
    var keyRequests = 0
    var cursorInvalidations = 0
    override func makeKey() { keyRequests += 1 }
    override func invalidateCursorRects(for view: NSView) { cursorInvalidations += 1 }
  }
  @MainActor
  private func overlay() throws -> Overlay {
    let size = CGSize(width: 600, height: 400)
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 1200, height: 1200), scale: 1))
    return Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, initialSelection: CGRect(x: 100, y: 100, width: 200, height: 120))
  }

  @MainActor func testNudgeUsesIndependentPixelScaleOnEachAxisAndUndo() throws {
    let view = try overlay()
    view.nudge(keyCode: 124, fast: false, resize: false)
    XCTAssertEqual(try XCTUnwrap(view.sel).minX, 100.5)
    view.nudge(keyCode: 126, fast: false, resize: false)
    XCTAssertEqual(try XCTUnwrap(view.sel).minY, 100 + 1.0 / 3, accuracy: 0.00001)
    view.nudge(keyCode: 126, fast: true, resize: true)
    XCTAssertEqual(try XCTUnwrap(view.sel).height, 120 + 10.0 / 3, accuracy: 0.00001)
    view.undoMark()
    XCTAssertEqual(try XCTUnwrap(view.sel).height, 120)
  }

  @MainActor func testClampedNudgeDoesNotConsumeUndoOrEraseRedo() throws {
    let view = try overlay()
    view.sel = CGRect(x: 0, y: 0, width: 200, height: 120)
    view.nudge(keyCode: 124, fast: false, resize: false)
    view.undoMark()
    view.nudge(keyCode: 123, fast: false, resize: false)
    view.redoMark()
    XCTAssertEqual(try XCTUnwrap(view.sel).minX, 0.5)
  }

  @MainActor func testMovingAnnotationRefreshesHandleCursorRegions() throws {
    let view = try overlay()
    let window = FocusProbeWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 120, y: 120), b: CGPoint(x: 180, y: 180))]
    view.selectAnnotation(at: CGPoint(x: 120, y: 150))
    let before = window.cursorInvalidations
    view.nudge(keyCode: 124, fast: false, resize: false)
    XCTAssertGreaterThan(window.cursorInvalidations, before)
  }

  @MainActor func testHoverFocusPolicyDoesNotBlockPointerUpdates() throws {
    let view = try overlay()
    let window = FocusProbeWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    var pointerUpdates = 0
    view.onPointerMoved = { _ in pointerUpdates += 1 }
    view.shouldTakeKeyboardFocus = { false }
    let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered,
      location: CGPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
      userData: nil))
    view.mouseEntered(with: event)
    XCTAssertEqual(window.keyRequests, 0)
    XCTAssertEqual(pointerUpdates, 1)
    view.shouldTakeKeyboardFocus = { true }
    view.mouseEntered(with: event)
    XCTAssertEqual(window.keyRequests, 1)
    XCTAssertEqual(pointerUpdates, 2)
  }

  @MainActor func testPeerResetClearsEditorStateButKeepsSessionCallbacks() throws {
    let view = try overlay()
    var selected = 0
    var pointers = 0
    view.onSelectionStarted = { selected += 1 }
    view.onPointerMoved = { _ in pointers += 1 }
    view.marks = [Mark(tool: .rect, a: .zero, b: CGPoint(x: 30, y: 30))]
    view.nudge(keyCode: 124, fast: false, resize: false)
    view.resetSelectionForPeer()
    XCTAssertNil(view.sel)
    XCTAssertTrue(view.marks.isEmpty)
    XCTAssertTrue(view.controlFrames.isEmpty)
    XCTAssertFalse(view.closed)
    view.undoMark()
    XCTAssertNil(view.sel)
    view.onSelectionStarted?()
    view.onPointerMoved?(.zero)
    XCTAssertEqual(selected, 1)
    XCTAssertEqual(pointers, 1)
  }

  func testToolbarMovesToSideWhenTopAndBottomAreOccupied() {
    let bounds = CGRect(x: 0, y: 0, width: 1400, height: 600)
    let selection = CGRect(x: 20, y: 10, width: 500, height: 580)
    let frame = ChromeGeometry.toolbarFrame(size: CGSize(width: 600, height: 100),
      selection: selection, bounds: bounds)
    XCTAssertTrue(bounds.contains(frame))
    XCTAssertTrue(frame.intersection(selection).isEmpty)
    XCTAssertGreaterThan(frame.minX, selection.maxX)
  }

  @MainActor func testToolbarsRemainSeparatedWhenStyleIsVisible() throws {
    let view = try overlay()
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
      characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 0)))
    view.layoutSubtreeIfNeeded()
    XCTAssertEqual(view.controlFrames.count, 2)
    XCTAssertTrue(view.controlFrames[0].intersection(view.controlFrames[1]).isEmpty)
    for frame in view.controlFrames { XCTAssertTrue(view.bounds.contains(frame)) }
  }
}
