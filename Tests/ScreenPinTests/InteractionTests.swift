import AppKit
import XCTest

@testable import ScreenPin

final class InteractionTests: XCTestCase {
  @MainActor
  private func overlay() throws -> Overlay {
    let cg = try fixtureImage()
    return Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 450, height: 120)), cg: cg, mode: .capture,
      done: {})
  }
  @MainActor
  func testRetinaArrowMovesOneSourcePixelAndShiftMovesTen() throws {
    let view = try overlay()
    view.sel = CGRect(x: 20, y: 20, width: 100, height: 50)
    view.nudge(keyCode: 124, fast: false, resize: false)
    XCTAssertEqual(view.sel?.minX, 20.5)
    view.nudge(keyCode: 126, fast: true, resize: false)
    XCTAssertEqual(view.sel?.minY, 25)
  }
  @MainActor
  func testMovingSelectionClampsAndMovesUndoneAnnotations() throws {
    let view = try overlay()
    view.sel = CGRect(x: 20, y: 20, width: 100, height: 50)
    view.marks = [Mark(tool: .arrow, a: CGPoint(x: 30, y: 30), b: CGPoint(x: 50, y: 40))]
    view.undoMark()
    view.moveSelection(dx: -100, dy: 1000)
    XCTAssertEqual(view.sel, CGRect(x: 0, y: 70, width: 100, height: 50))
    view.redoMark()
    XCTAssertEqual(view.marks[0].a, CGPoint(x: 10, y: 80))
    XCTAssertEqual(view.marks[0].b, CGPoint(x: 30, y: 90))
  }
  @MainActor
  func testKeyboardResizePreservesOriginAndStaysInsideScreen() throws {
    let view = try overlay()
    view.sel = CGRect(x: 440, y: 110, width: 10, height: 10)
    view.nudge(keyCode: 124, fast: true, resize: true)
    XCTAssertEqual(view.sel?.width, 10)
    view.nudge(keyCode: 123, fast: true, resize: true)
    view.nudge(keyCode: 123, fast: true, resize: true)
    XCTAssertEqual(view.sel?.width, 2)
    XCTAssertEqual(view.sel?.origin, CGPoint(x: 440, y: 110))
  }
  @MainActor
  func testRightClickClearsSelectionBeforeExiting() throws {
    let view = try overlay()
    view.sel = CGRect(x: 20, y: 20, width: 100, height: 50)
    let event = try XCTUnwrap(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    view.rightMouseDown(with: event)
    XCTAssertNil(view.sel)
    XCTAssertFalse(view.closed)
    view.rightMouseDown(with: event)
    XCTAssertTrue(view.closed)
  }
  @MainActor
  func testPinOpacityCannotBecomeInvisible() throws {
    let cg = try fixtureImage()
    let view = PinView(image: NSImage(cgImage: cg, size: CGSize(width: 450, height: 120)))
    let panel = PinPanel(
      contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.contentView = view
    view.adjustOpacity(by: -10)
    XCTAssertEqual(panel.alphaValue, 0.2, accuracy: 0.001)
    view.adjustOpacity(by: 10)
    XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.001)
  }
}
