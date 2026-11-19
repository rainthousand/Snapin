import AppKit
import XCTest

@testable import ScreenPin

final class CaptureWindowTests: XCTestCase {
  @MainActor
  func testWindowIDConversionIgnoresPrivateAppKitWindowNumbers() {
    XCTAssertEqual(DesktopCapture.validWindowID(42), 42)
    XCTAssertNil(DesktopCapture.validWindowID(-1))
    XCTAssertNil(DesktopCapture.validWindowID(Int(UInt32.max) + 1))
    XCTAssertNil(DesktopCapture.validWindowID(Int.max))
  }

  @MainActor
  func testPinnedWindowsRemainCapturableWhileInternalChromeIsExcluded() {
    _ = NSApplication.shared
    let pin = PinPanel(
      contentRect: CGRect(x: 20, y: 20, width: 120, height: 80),
      styleMask: .borderless, backing: .buffered, defer: false)
    let internalWindow = NSPanel(
      contentRect: CGRect(x: 160, y: 20, width: 120, height: 80),
      styleMask: .borderless, backing: .buffered, defer: false)
    pin.orderFront(nil)
    internalWindow.orderFront(nil)
    defer { pin.close(); internalWindow.close() }

    let excluded = DesktopCapture.excludedOwnWindowIDs([pin, internalWindow])
    XCTAssertFalse(excluded.contains(CGWindowID(pin.windowNumber)))
    XCTAssertTrue(excluded.contains(CGWindowID(internalWindow.windowNumber)))
  }

  @MainActor
  func testConfiguredPinActionConsumesCurrentScreenshotWithoutClipboard() throws {
    Pin.closeAll()
    defer { Pin.closeAll() }
    let originalPinCount = Pin.count
    let app = App()
    let size = CGSize(width: 400, height: 300)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    app.capture.present(cg, frame: CGRect(origin: .zero, size: size), mode: .capture,
      candidates: [], show: false)
    let overlay = try XCTUnwrap(app.capture.captureWindows.first?.contentView as? Overlay)
    overlay.sel = CGRect(x: 30, y: 40, width: 160, height: 90)

    app.pastePin()
    XCTAssertTrue(overlay.closed)
    XCTAssertTrue(app.capture.captureWindows.isEmpty)
    XCTAssertEqual(Pin.count, originalPinCount + 1)
  }

  @MainActor
  func testPinShortcutFallsBackOnlyWhenNoCaptureExists() {
    let controller = CaptureController()
    XCTAssertFalse(controller.handlePinShortcut())
  }

  @MainActor
  func testMagnifierHasOneOwnerWithoutMouseExitEvents() throws {
    let controller = CaptureController()
    let size = CGSize(width: 400, height: 300)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let frames = [CGRect(x: -400, y: 0, width: 400, height: 300),
      CGRect(x: 0, y: 0, width: 400, height: 300),
      CGRect(x: 0, y: 300, width: 400, height: 300)]
    for frame in frames {
      controller.present(cg, frame: frame, mode: .capture, candidates: [], show: false)
    }
    let views = try controller.captureWindows.map { try XCTUnwrap($0.contentView as? Overlay) }
    // Intentionally omit mouseExited: independent windows can miss exit tracking.
    for index in [0, 1, 2, 1, 0, 2] {
      let window = controller.captureWindows[index]
      views[index].mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
        location: CGPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
      XCTAssertEqual(views.filter(\.isMagnifierVisible).count, 1)
      XCTAssertEqual(views[index].pointer, CGPoint(x: 100, y: 100))
      for sibling in views where sibling !== views[index] { XCTAssertNil(sibling.pointer) }
    }
    // A drag is still delivered to its source window after crossing a screen edge.
    views[0].mouseDragged(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged,
      location: CGPoint(x: 500, y: 100), modifierFlags: [], timestamp: 0,
      windowNumber: controller.captureWindows[0].windowNumber, context: nil,
      eventNumber: 0, clickCount: 0, pressure: 0)))
    XCTAssertNil(views[0].pointer)
    XCTAssertEqual(views[1].pointer, CGPoint(x: 100, y: 100))
    XCTAssertEqual(views.filter(\.isMagnifierVisible).count, 1)
    controller.synchronizePointer(at: CGPoint(x: -100, y: 500))
    XCTAssertTrue(views.allSatisfy { !$0.isMagnifierVisible })
    controller.synchronizePointer(at: CGPoint(x: 100, y: 100))
    controller.cancel()
    XCTAssertTrue(views.allSatisfy { $0.pointer == nil })
  }

  @MainActor
  func testPointerMotionWithCompletedSelectionDoesNotInvalidateFullScreen() throws {
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 800, height: 600), scale: 1))
    let overlay = Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 800, height: 600)), cg: cg,
      mode: .capture, done: {})
    overlay.sel = CGRect(x: 50, y: 50, width: 300, height: 200)
    overlay.needsDisplay = false
    overlay.setPointer(CGPoint(x: 200, y: 200))
    XCTAssertFalse(overlay.needsDisplay,
      "A hidden magnifier must not trigger a full-screen repaint on every mouse move")
  }

  @MainActor
  func testIndependentDisplaySurfacesAcceptFirstClickAndCancelTogether() throws {
    let controller = CaptureController()
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 400, height: 300), scale: 1))
    let frames = [CGRect(x: -400, y: 120, width: 400, height: 300),
      CGRect(x: 0, y: 0, width: 400, height: 300),
      CGRect(x: 0, y: 300, width: 400, height: 300)]
    for frame in frames {
      controller.present(cg, frame: frame, mode: .capture, candidates: [], show: false)
    }
    XCTAssertEqual(controller.captureWindows.map(\.frame), frames)
    let surfaces = controller.captureWindows
    for surface in surfaces {
      let view = try XCTUnwrap(surface.contentView as? Overlay)
      XCTAssertTrue(view.acceptsFirstMouse(for: nil))
      XCTAssertEqual(view.bounds.size, CGSize(width: 400, height: 300))
    }
    let secondary = try XCTUnwrap(surfaces.first?.contentView as? Overlay)
    secondary.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown,
      location: .zero, modifierFlags: [], timestamp: 0, windowNumber: surfaces[0].windowNumber,
      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
      isARepeat: false, keyCode: 53)))
    XCTAssertTrue(controller.captureWindows.isEmpty)
    XCTAssertNil(controller.window)
    XCTAssertTrue(surfaces.allSatisfy { !$0.isVisible })
  }

  @MainActor
  func testCompletedSelectionCanBeDraggedToAnotherDisplay() throws {
    let controller = CaptureController()
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 400, height: 300), scale: 1))
    let frames = [
      CGRect(x: -400, y: 0, width: 400, height: 300),
      CGRect(x: 0, y: 0, width: 400, height: 300),
    ]
    for frame in frames {
      controller.present(cg, frame: frame, mode: .capture, candidates: [], show: false)
    }
    let source = try XCTUnwrap(controller.captureWindows[0].contentView as? Overlay)
    let target = try XCTUnwrap(controller.captureWindows[1].contentView as? Overlay)
    source.sel = CGRect(x: 100, y: 80, width: 120, height: 90)
    source.marks = [Mark(tool: .arrow, a: CGPoint(x: 120, y: 100), b: CGPoint(x: 180, y: 140))]

    source.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
      // Start inside the selection, outside the new continuous 10pt border resize band.
      with: .leftMouseDown, location: CGPoint(x: 125, y: 150), modifierFlags: [], timestamp: 0,
      windowNumber: controller.captureWindows[0].windowNumber, context: nil, eventNumber: 0,
      clickCount: 1, pressure: 1)))
    let crossed = try XCTUnwrap(NSEvent.mouseEvent(
      with: .leftMouseDragged, location: CGPoint(x: 525, y: 150), modifierFlags: [], timestamp: 0,
      windowNumber: controller.captureWindows[0].windowNumber, context: nil, eventNumber: 0,
      clickCount: 1, pressure: 1))
    source.mouseDragged(with: crossed)

    XCTAssertNil(source.sel)
    XCTAssertEqual(target.sel, CGRect(x: 100, y: 80, width: 120, height: 90))
    XCTAssertEqual(target.marks.first?.a, CGPoint(x: 120, y: 100))
    XCTAssertTrue(controller.window === controller.captureWindows[1])

    source.mouseUp(with: crossed)
    XCTAssertFalse(target.controlFrames.isEmpty)
    XCTAssertNil(source.sel)
    XCTAssertEqual(target.sel, CGRect(x: 100, y: 80, width: 120, height: 90))
    controller.cancel()
  }

  @MainActor
  func testStockBorderlessWindowRejectsKeyStatus() {
    _ = NSApplication.shared
    let oldWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
      styleMask: .borderless, backing: .buffered, defer: false)
    oldWindow.isReleasedWhenClosed = false
    XCTAssertFalse(oldWindow.canBecomeKey, "Reproduce the old window's focus failure")
    oldWindow.close()
  }

  @MainActor
  func testCaptureWindowAcceptsKeyboardAndKeepsFullScreenFrame() {
    _ = NSApplication.shared
    let frame = NSRect(x: -1440, y: 120, width: 1440, height: 900)
    let overlay = NSView(frame: .zero)
    let window = CaptureWindow(screenFrame: frame, overlay: overlay)
    XCTAssertTrue(window.canBecomeKey)
    XCTAssertTrue(window.canBecomeMain)
    XCTAssertEqual(window.frame, frame)
    XCTAssertEqual(overlay.bounds, NSRect(origin: .zero, size: frame.size))
    XCTAssertEqual(window.level, .screenSaver)
    window.close()
  }

  @MainActor
  func testActualSelectionViewHasNonzeroBoundsAndAcceptsFirstResponder() throws {
    _ = NSApplication.shared
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 800, height: 600,
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let cg = try XCTUnwrap(context.makeImage())
    let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
    let overlay = Overlay(
      image: NSImage(cgImage: cg, size: frame.size), cg: cg,
      mode: .capture, done: {})
    let window = CaptureWindow(screenFrame: frame, overlay: overlay)
    XCTAssertTrue(overlay.acceptsFirstResponder)
    XCTAssertEqual(overlay.bounds.size, frame.size)
    XCTAssertTrue(window.makeFirstResponder(overlay))
    XCTAssertTrue(window.firstResponder === overlay)
    window.close()
  }
}
