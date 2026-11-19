import AppKit
import XCTest
@testable import ScreenPin

final class ShapeEditingTests: XCTestCase {
  @MainActor
  func testSelectingShapeDoesNotAddVisibleOutlineOrCornerDots() throws {
    let size = CGSize(width: 500, height: 400)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, initialSelection: CGRect(x: 20, y: 20, width: 460, height: 360))
    func render() throws -> Data {
      let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 500,
        pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 2000, bitsPerPixel: 32))
      let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      view.draw(view.bounds)
      NSGraphicsContext.restoreGraphicsState()
      return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    for tool in [Tool.rect, .roundedRect, .ellipse] {
      view.marks = [Mark(tool: tool, a: CGPoint(x: 100, y: 100), b: CGPoint(x: 300, y: 250))]
      view.selectAnnotation(at: CGPoint(x: 40, y: 40))
      let before = try render()
      view.selectAnnotation(at: CGPoint(x: 100, y: 175))
      XCTAssertEqual(view.selectedMark, 0)
      XCTAssertEqual(try render(), before, "Selected shapes must not gain any extra decoration")
      XCTAssertGreaterThan(Set(before).count, 2, "The canvas must actually render")
    }
  }
  @MainActor
  func testDrawThenResizeWithoutChangingToolsAndUndoRedo() throws {
    for key in ["r", "e"] {
      for start in [CGPoint(x: 150, y: 150), CGPoint(x: 350, y: 150),
        CGPoint(x: 150, y: 300), CGPoint(x: 350, y: 300),
        CGPoint(x: 250, y: 150), CGPoint(x: 250, y: 300),
        CGPoint(x: 150, y: 225), CGPoint(x: 350, y: 225)] {
        let size = CGSize(width: 900, height: 700)
        let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
        let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
          done: {}, initialSelection: CGRect(x: 30, y: 30, width: 800, height: 600))
        let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
          try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
          modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
          characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)))
        view.mouseDown(with: try event(.leftMouseDown, CGPoint(x: 150, y: 150)))
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: 350, y: 300)))
        XCTAssertEqual(view.selectedMark, 0)
        let before = view.marks
        let crop = view.sel
        view.mouseDown(with: try event(.leftMouseDown, start))
        view.mouseDragged(with: try event(.leftMouseDragged, start))
        XCTAssertEqual(view.marks, before, "Grabbing a resize handle must not jump")
        view.mouseUp(with: try event(.leftMouseUp, CGPoint(x: start.x + 20, y: start.y + 20)))
        XCTAssertEqual(view.marks.count, 1, "Resize must not draw a second shape")
        XCTAssertNotEqual(view.marks, before)
        XCTAssertEqual(view.sel, crop, "Annotation resize must not resize the screenshot")
        let after = view.marks
        view.undoMark(); XCTAssertEqual(view.marks, before)
        view.redoMark(); XCTAssertEqual(view.marks, after)
      }
    }
  }
}
