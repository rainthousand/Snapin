import AppKit
import XCTest
@testable import ScreenPin

final class SelectionEdgeResizeTests: XCTestCase {
  @MainActor
  func testTinySelectionsRetainMovableCenterAndEveryResizeEdge() throws {
    let view = try makeOverlay()
    for size in [CGSize(width: 2, height: 2), CGSize(width: 12, height: 16),
      CGSize(width: 18, height: 100), CGSize(width: 100, height: 18)] {
      let rect = CGRect(origin: CGPoint(x: 100, y: 100), size: size)
      XCTAssertNil(view.selectionResizeHandle(at: CGPoint(x: rect.midX, y: rect.midY), selection: rect))
      for (index, point) in [CGPoint(x: rect.midX, y: rect.minY),
        CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.midY),
        CGPoint(x: rect.maxX, y: rect.midY)].enumerated() {
        XCTAssertEqual(view.selectionResizeHandle(at: point, selection: rect), index + 4)
      }
    }
  }

  @MainActor
  func testExpandedHitBandsDoNotSnapBorderOnInitialDrag() throws {
    let original = CGRect(x: 100, y: 100, width: 400, height: 300)
    for start in [CGPoint(x: 170, y: 92), CGPoint(x: 420, y: 408),
      CGPoint(x: 92, y: 180), CGPoint(x: 508, y: 320),
      CGPoint(x: 92, y: 92), CGPoint(x: 508, y: 92),
      CGPoint(x: 92, y: 408), CGPoint(x: 508, y: 408)] {
      let view = try makeOverlay()
      view.sel = original
      let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
      window.contentView = view
      func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
          clickCount: 1, pressure: 1))
      }
      view.mouseDown(with: try event(.leftMouseDown, start))
      view.mouseDragged(with: try event(.leftMouseDragged, start))
      XCTAssertEqual(view.sel, original, "The border must not jump to an off-border grab point")
      let end = CGPoint(x: start.x + 3, y: start.y + 3)
      view.mouseDragged(with: try event(.leftMouseDragged, end))
      let resized = try XCTUnwrap(view.sel)
      XCTAssertLessThanOrEqual(abs(resized.width - original.width), 3.01)
      XCTAssertLessThanOrEqual(abs(resized.height - original.height), 3.01)
    }
  }

  @MainActor
  private func makeOverlay() throws -> Overlay {
    let size = CGSize(width: 900, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    return Overlay(image: NSImage(cgImage: cg, size: size), cg: cg,
      mode: .capture, done: {})
  }

  @MainActor
  func testEveryEdgePositionAndBothSidesAreResizable() throws {
    let view = try makeOverlay()
    let rect = CGRect(x: 100, y: 100, width: 400, height: 300)
    for offset in [-8.0, 0, 8] {
      for x in stride(from: 111.0, through: 489.0, by: 3) {
        XCTAssertEqual(view.selectionResizeHandle(at: CGPoint(x: x, y: 100 + offset), selection: rect), 4)
        XCTAssertEqual(view.selectionResizeHandle(at: CGPoint(x: x, y: 400 + offset), selection: rect), 5)
      }
      for y in stride(from: 111.0, through: 389.0, by: 3) {
        XCTAssertEqual(view.selectionResizeHandle(at: CGPoint(x: 100 + offset, y: y), selection: rect), 6)
        XCTAssertEqual(view.selectionResizeHandle(at: CGPoint(x: 500 + offset, y: y), selection: rect), 7)
      }
    }
    for (index, point) in [CGPoint(x: 100, y: 100), CGPoint(x: 500, y: 100),
      CGPoint(x: 100, y: 400), CGPoint(x: 500, y: 400)].enumerated() {
      XCTAssertEqual(view.selectionResizeHandle(at: point, selection: rect), index)
    }
    XCTAssertNil(view.selectionResizeHandle(at: CGPoint(x: 300, y: 250), selection: rect))
    XCTAssertNil(view.selectionResizeHandle(at: CGPoint(x: 70, y: 250), selection: rect))
  }

  @MainActor
  func testDraggingOffCenterEdgesExpandsAndShrinksAndSupportsUndo() throws {
    let original = CGRect(x: 100, y: 100, width: 400, height: 300)
    for (start, delta, expected) in [
      (CGPoint(x: 170, y: 100), CGPoint(x: 0, y: -30), CGRect(x: 100, y: 70, width: 400, height: 330)),
      (CGPoint(x: 420, y: 400), CGPoint(x: 0, y: -40), CGRect(x: 100, y: 100, width: 400, height: 260)),
      (CGPoint(x: 100, y: 180), CGPoint(x: -30, y: 0), CGRect(x: 70, y: 100, width: 430, height: 300)),
      (CGPoint(x: 500, y: 320), CGPoint(x: -40, y: 0), CGRect(x: 100, y: 100, width: 360, height: 300)),
    ] {
      let view = try makeOverlay()
      view.sel = original
      let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
      window.contentView = view
      func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
          clickCount: 1, pressure: 1))
      }
      let end = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
      view.mouseDown(with: try event(.leftMouseDown, start))
      view.mouseDragged(with: try event(.leftMouseDragged, end))
      view.mouseUp(with: try event(.leftMouseUp, end))
      XCTAssertEqual(view.sel, expected)
      view.undoMark()
      XCTAssertEqual(view.sel, original)
      view.redoMark()
      XCTAssertEqual(view.sel, expected)
    }
  }
}
