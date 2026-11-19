import AppKit
import XCTest
@testable import ScreenPin

final class SelectionSpaceDragTests: XCTestCase {
  func testReverseDragResumesAtVisibleCornerAfterPanHitsTwoEdges() {
    let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
    var gesture = SelectionDragGesture(start: CGPoint(x: 80, y: 70))
    XCTAssertEqual(gesture.update(at: CGPoint(x: 53, y: 60), within: bounds, aspectRatio: 2),
      CGRect(x: 53, y: 56.5, width: 27, height: 13.5))

    gesture.isPanning = true
    let atEdge = gesture.update(at: CGPoint(x: 100, y: 100), within: bounds, aspectRatio: 2)
    XCTAssertEqual(atEdge, CGRect(x: 73, y: 86.5, width: 27, height: 13.5))
    gesture.isPanning = false
    XCTAssertEqual(gesture.update(at: CGPoint(x: 100, y: 100), within: bounds, aspectRatio: 2), atEdge)
    XCTAssertEqual(gesture.update(at: CGPoint(x: 90, y: 95), within: bounds, aspectRatio: 2),
      CGRect(x: 63, y: 81.5, width: 37, height: 18.5))
  }

  @MainActor
  func testSpaceDuringDragMovesSelectionAndNeverPinsOnKeyRepeatOrMouseUp() throws {
    let size = CGSize(width: 360, height: 280)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    var commits: [CGRect] = []
    var closed = false
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg,
      mode: .capture, done: { closed = true }, windowCandidates: [CGRect(origin: .zero, size: size)],
      onSelectionCommitted: { commits.append($0) })
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
      try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
        pressure: 1))
    }
    func space(_ type: NSEvent.EventType, repeatKey: Bool = false) throws -> NSEvent {
      try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
        isARepeat: repeatKey, keyCode: 49))
    }
    view.mouseDown(with: try mouse(.leftMouseDown, 120, 110))
    view.mouseDragged(with: try mouse(.leftMouseDragged, 150, 130))
    view.keyDown(with: try space(.keyDown))
    view.mouseDragged(with: try mouse(.leftMouseDragged, 170, 150))
    XCTAssertEqual(view.sel, CGRect(x: 140, y: 130, width: 30, height: 20))
    view.keyUp(with: try space(.keyUp))
    view.mouseDragged(with: try mouse(.leftMouseDragged, 180, 160))
    XCTAssertEqual(view.sel, CGRect(x: 140, y: 130, width: 40, height: 30))

    // Finish exactly where the drag began, with Space still held. The click-to-select
    // window shortcut and post-selection Space-to-pin must both leave this rectangle alone.
    view.keyDown(with: try space(.keyDown))
    view.mouseUp(with: try mouse(.leftMouseUp, 120, 110))
    view.keyDown(with: try space(.keyDown, repeatKey: true))
    view.keyUp(with: try space(.keyUp))
    XCTAssertEqual(commits, [CGRect(x: 80, y: 80, width: 40, height: 30)])
    XCTAssertEqual(view.sel, commits.first)
    XCTAssertFalse(closed)
  }
}
