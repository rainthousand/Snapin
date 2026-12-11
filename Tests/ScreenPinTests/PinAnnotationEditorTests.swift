import AppKit
import XCTest
@testable import ScreenPin

final class PinAnnotationEditorTests: XCTestCase {
  @MainActor private func fixture() throws -> (NSWindow, NSView, NSImage) {
    let size = CGSize(width: 120, height: 80)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 2))
    let view = NSView(frame: CGRect(origin: .zero, size: CGSize(width: 600, height: 400)))
    let window = NSPanel(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    return (window, view, NSImage(cgImage: cg, size: size))
  }

  @MainActor private func stroke(_ editor: PinAnnotationEditor, from a: CGPoint, to b: CGPoint) throws {
    let window = try XCTUnwrap(editor.window)
    func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
      try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(point, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    editor.mouseDown(with: try event(.leftMouseDown, a))
    editor.mouseDragged(with: try event(.leftMouseDragged, b))
    editor.mouseUp(with: try event(.leftMouseUp, b))
  }

  @MainActor func testReopenAtDifferentZoomResizesExistingVectorWithoutDuplicatingIt() async throws {
    let (window, pin, image) = try fixture()
    var first: PinAnnotationResult?
    let applied = expectation(description: "First rectangle committed")
    let editor = try XCTUnwrap(PinAnnotationEditor(image: image, document: nil, tool: .rect) {
      first = $0; applied.fulfill()
    })
    editor.attach(to: pin)
    XCTAssertEqual(editor.frame, pin.bounds)
    XCTAssertEqual(editor.bounds.size, image.size)
    XCTAssertTrue(window.firstResponder === editor)
    try stroke(editor, from: CGPoint(x: 12, y: 10), to: CGPoint(x: 62, y: 55))
    editor.apply()
    await fulfillment(of: [applied], timeout: 5)
    let result = try XCTUnwrap(first)
    XCTAssertEqual(result.document.marks.map(\.tool), [.rect])
    XCTAssertEqual(result.image.size, image.size)
    let bitmap = try XCTUnwrap(result.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    XCTAssertEqual(bitmap.width, 240)
    XCTAssertEqual(bitmap.height, 160)

    window.setContentSize(CGSize(width: 240, height: 160))
    let frame = window.frame
    let finished = expectation(description: "Reopened edit committed")
    var second: PinAnnotationResult?
    let reopened = try XCTUnwrap(PinAnnotationEditor(image: result.image, document: result.document, tool: .arrow) {
      second = $0; finished.fulfill()
    })
    reopened.attach(to: pin)
    try stroke(reopened, from: CGPoint(x: 62, y: 35), to: CGPoint(x: 82, y: 35))
    try stroke(reopened, from: CGPoint(x: 25, y: 22), to: CGPoint(x: 65, y: 40))
    XCTAssertTrue(NSApplication.shared.sendAction(#selector(UndoManager.undo), to: reopened, from: nil))
    XCTAssertTrue(NSApplication.shared.sendAction(#selector(UndoManager.redo), to: reopened, from: nil))
    reopened.apply()
    await fulfillment(of: [finished], timeout: 5)
    let document = try XCTUnwrap(second).document
    XCTAssertTrue(document.base === result.document.base)
    XCTAssertEqual(document.marks.map(\.tool), [.rect, .arrow])
    XCTAssertEqual(document.marks[0].b, CGPoint(x: 82, y: 55))
    XCTAssertEqual(document.marks[1].b, CGPoint(x: 65, y: 40))
    XCTAssertEqual(window.frame, frame)
  }

  @MainActor func testCancellingQueuedRenderCannotMutatePinOrCompleteTwice() async throws {
    let (window, pin, image) = try fixture()
    var calls = 0
    let editor = try XCTUnwrap(PinAnnotationEditor(image: image, document: nil, tool: .arrow) {
      XCTAssertNil($0); calls += 1
    })
    editor.attach(to: pin)
    try stroke(editor, from: CGPoint(x: 11, y: 12), to: CGPoint(x: 52, y: 44))
    editor.apply()
    editor.cancel()
    editor.cancel()
    await Task.yield()
    XCTAssertEqual(calls, 1)
    XCTAssertNil(editor.superview)
    XCTAssertTrue(window.contentView === pin)
  }
}
