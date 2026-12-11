import AppKit
import VisionKit
import XCTest

@testable import ScreenPin

final class PinInteractionModeTests: XCTestCase {
  @MainActor private func pin() throws -> (PinView, PinPanel) {
    _ = NSApplication.shared
    let size = CGSize(width: 160, height: 100)
    let pixels = try XCTUnwrap(DemoCapture.image(size: size, scale: 2))
    let view = PinView(image: NSImage(cgImage: pixels, size: size))
    let panel = PinPanel(contentRect: CGRect(origin: CGPoint(x: 150, y: 150), size: size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    XCTAssertTrue(panel.makeFirstResponder(view))
    return (view, panel)
  }

  @MainActor private func key(_ text: String, code: UInt16, in panel: NSWindow,
    modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent
  {
    try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
      timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text,
      charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
  }

  @MainActor private func draw(on editor: NSView, in panel: NSWindow) throws {
    func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
      try XCTUnwrap(NSEvent.mouseEvent(with: type, location: editor.convert(point, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    let start = CGPoint(x: editor.bounds.width * 0.2, y: editor.bounds.height * 0.3)
    let end = CGPoint(x: editor.bounds.width * 0.7, y: editor.bounds.height * 0.8)
    editor.mouseDown(with: try event(.leftMouseDown, at: start))
    editor.mouseDragged(with: try event(.leftMouseDragged, at: end))
    editor.mouseUp(with: try event(.leftMouseUp, at: end))
  }

  @MainActor func testTextModeReservesCopyAndEscapeRestoresNormalPinInput() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text requires compatible hardware")
    let (view, panel) = try pin()
    defer { panel.close() }
    var prepared = 0
    let copied = expectation(description: "normal image copy resumes after leaving text mode")
    view.prepareCopyImage = { _ in prepared += 1; return Data([1]) }
    view.commitCopyImage = { _ in copied.fulfill(); return true }

    view.keyDown(with: try key("t", code: 17, in: panel))
    XCTAssertTrue(view.isSelectingText)
    // Selection is empty, so both the window shortcut and the Edit menu selector must do nothing.
    let copy = try key("c", code: 8, in: panel, modifiers: .command)
    XCTAssertTrue(panel.performKeyEquivalent(with: copy))
    view.copy(nil)
    XCTAssertEqual(prepared, 0)
    panel.cancelOperation(nil)
    XCTAssertFalse(view.isSelectingText)
    XCTAssertTrue(panel.firstResponder === view)
    XCTAssertTrue(view.hitTest(CGPoint(x: 80, y: 50)) === view)
    view.keyDown(with: copy)
    await fulfillment(of: [copied], timeout: 2)
    XCTAssertEqual(prepared, 1)
  }

  @MainActor func testRectangleApplyAndArrowCancelKeepPinWindowZoomAndLastAppliedImage() async throws {
    let (view, panel) = try pin()
    defer { panel.close() }
    view.resize(to: 2)
    let frame = panel.frame
    let original = view.image
    view.keyDown(with: try key("r", code: 15, in: panel))
    let first = try XCTUnwrap(view.annotationEditor)
    XCTAssertTrue(first.window === panel)
    try draw(on: first, in: panel)
    panel.sendEvent(try key("\r", code: 36, in: panel))
    let limit = ContinuousClock.now + .seconds(3)
    while view.annotationEditor != nil && ContinuousClock.now < limit {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertNil(view.annotationEditor)
    XCTAssertFalse(view.image === original)
    XCTAssertEqual(view.image.size, original.size)
    XCTAssertEqual(view.zoom, 2)
    XCTAssertEqual(panel.frame, frame)

    let committed = view.image
    view.keyDown(with: try key("a", code: 0, in: panel))
    let second = try XCTUnwrap(view.annotationEditor)
    try draw(on: second, in: panel)
    panel.cancelOperation(nil)
    XCTAssertNil(view.annotationEditor)
    XCTAssertTrue(view.image === committed)
    XCTAssertTrue(panel.firstResponder === view)
    XCTAssertEqual(panel.frame, frame)
  }

  @MainActor func testContextActionsOnlyAffectTargetPinAndReusingEditorSwitchesTools() throws {
    let (first, firstPanel) = try pin()
    let (second, secondPanel) = try pin()
    defer { firstPanel.close(); secondPanel.close() }
    let original = first.image
    let rect = try XCTUnwrap(first.menu?.items.first { $0.action == #selector(PinView.beginRectangleAnnotation) })
    XCTAssertTrue(rect.target === first)
    XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(rect.action), to: rect.target, from: rect))
    let editor = try XCTUnwrap(first.annotationEditor)
    firstPanel.sendEvent(try key("a", code: 0, in: firstPanel))
    XCTAssertTrue(first.annotationEditor === editor)
    XCTAssertNil(second.annotationEditor)
    XCTAssertFalse(second.isSelectingText)
    XCTAssertTrue(first.exitInteractionMode())
    XCTAssertFalse(first.exitInteractionMode())
    XCTAssertTrue(first.image === original)
  }

  @MainActor func testCroppingPinDiscardsTextOutsideTheNewImage() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    _ = NSApplication.shared
    let size = CGSize(width: 500, height: 100)
    let image = NSImage(size: size, flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 28),
        .foregroundColor: NSColor.black]
      ("Snapin" as NSString).draw(at: CGPoint(x: 16, y: 36), withAttributes: style)
      ("921878" as NSString).draw(at: CGPoint(x: 300, y: 36), withAttributes: style)
      return true
    }
    let view = PinView(image: image)
    let panel = PinPanel(contentRect: CGRect(origin: .zero, size: size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    defer { panel.close() }
    func readText() async throws -> String {
      view.beginTextSelection()
      let overlay = try XCTUnwrap(view.subviews.flatMap(\.subviews)
        .compactMap { $0 as? ImageAnalysisOverlayView }.first)
      let deadline = ContinuousClock.now + .seconds(16)
      while overlay.analysis == nil && ContinuousClock.now < deadline && view.isSelectingText {
        try await Task.sleep(for: .milliseconds(10))
      }
      return try XCTUnwrap(overlay.analysis).transcript
    }
    let before = try await readText()
    XCTAssertTrue(before.contains("921878"))
    view.beginRectangleAnnotation()
    let unmodified = try XCTUnwrap(view.annotationEditor)
    unmodified.apply()
    XCTAssertNil(view.annotationEditor)
    XCTAssertTrue(view.image === image)
    view.beginCrop()
    func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
      try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y),
        modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    view.mouseDown(with: try mouse(.leftMouseDown, x: 2, y: 2))
    view.mouseDragged(with: try mouse(.leftMouseDragged, x: 190, y: 98))
    view.mouseUp(with: try mouse(.leftMouseUp, x: 190, y: 98))
    let cropped = try await readText()
    XCTAssertTrue(cropped.contains("Snapin"))
    XCTAssertFalse(cropped.contains("921878"))
  }
}
