import AppKit
import XCTest
@testable import ScreenPin

final class ToolbarInteractionTests: XCTestCase {
  @MainActor
  func testToolbarMakesMosaicVisibleByNameAndRegistersDetailedHelp() throws {
    let size = CGSize(width: 1100, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let image = NSImage(cgImage: cg, size: size)
    let view = Overlay(image: image, cg: cg, mode: .capture, done: {},
      initialSelection: CGRect(x: 80, y: 260, width: 800, height: 300))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()

    let buttons = descendants(of: view).compactMap { $0 as? NSButton }
    let mosaic = try XCTUnwrap(buttons.first {
      $0.identifier?.rawValue == Tool.mosaic.rawValue
    })
    XCTAssertEqual(mosaic.title, "马赛克", "The title remains available to accessibility and hover help")
    XCTAssertEqual(mosaic.imagePosition, .imageOnly,
      "Mosaic should use the same compact icon-only treatment as the other editing tools")
    XCTAssertEqual(mosaic.frame.width, 32, accuracy: 0.5)
    XCTAssertNil(mosaic.toolTip, "Custom hover help must not stack with the native tooltip")
    XCTAssertTrue(mosaic.accessibilityHelp()?.contains("像素化") == true)
  }

  @MainActor
  func testMosaicHasImmediateVisiblePreviewInsideSelection() throws {
    let size = CGSize(width: 120, height: 80)
    let source = checkerboard(width: 120, height: 80)
    let image = NSImage(cgImage: source, size: size)
    let view = Overlay(image: image, cg: source, mode: .capture, done: {},
      initialSelection: CGRect(origin: .zero, size: size))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    let baseline = try render(view)
    view.marks = [Mark(tool: .mosaic, a: CGPoint(x: 24, y: 16), b: CGPoint(x: 96, y: 64))]
    let preview = try render(view)
    let changedPixels = stride(from: 28, through: 92, by: 3).flatMap { x in
      stride(from: 20, through: 60, by: 3).map { y in
        baseline.colorAt(x: x, y: y) != preview.colorAt(x: x, y: y)
      }
    }.filter { $0 }.count
    XCTAssertGreaterThan(changedPixels, 20,
      "Live mosaic preview should visibly alter a meaningful part of the dragged region")
  }

  @MainActor
  func testBlurHasImmediateVisiblePreviewInsideSelection() throws {
    let size = CGSize(width: 120, height: 80)
    let source = checkerboard(width: 120, height: 80)
    let image = NSImage(cgImage: source, size: size)
    let view = Overlay(image: image, cg: source, mode: .capture, done: {},
      initialSelection: CGRect(origin: .zero, size: size))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    let baseline = try render(view)
    let blurButton = try XCTUnwrap(descendants(of: view).compactMap { $0 as? NSButton }.first {
      $0.identifier?.rawValue == Tool.blur.rawValue
    })
    blurButton.performClick(nil)
    let down = try mouseEvent(.leftMouseDown, at: CGPoint(x: 24, y: 16), window: window)
    let dragged = try mouseEvent(.leftMouseDragged, at: CGPoint(x: 96, y: 64), window: window)
    let up = try mouseEvent(.leftMouseUp, at: CGPoint(x: 96, y: 64), window: window)
    view.mouseDown(with: down)
    view.mouseDragged(with: dragged)
    XCTAssertTrue(view.marks.isEmpty, "The live preview should cover the in-progress draft")
    // Isolate the effect pixels from the independent pointer magnifier overlay.
    view.setPointer(nil)
    let preview = try render(view)
    let changedPixels = stride(from: 28, through: 92, by: 3).flatMap { x in
      stride(from: 20, through: 60, by: 3).map { y in
        baseline.colorAt(x: x, y: y) != preview.colorAt(x: x, y: y)
      }
    }.filter { $0 }.count
    XCTAssertGreaterThan(changedPixels, 20,
      "Live blur preview should visibly alter the dragged region before export")
    XCTAssertEqual(baseline.colorAt(x: 8, y: 8), preview.colorAt(x: 8, y: 8),
      "Live blur preview must not change pixels outside the dragged region")
    view.mouseUp(with: up)
    XCTAssertEqual(view.marks.last?.tool, .blur)
    let committed = try render(view)
    XCTAssertNotEqual(baseline.colorAt(x: 60, y: 40), committed.colorAt(x: 60, y: 40),
      "The blur preview should remain visible after releasing the pointer")
  }

  @MainActor
  func testUndoAndRedoButtonsReturnToRestingStateAfterClick() throws {
    let size = CGSize(width: 1100, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture, done: {},
      initialSelection: CGRect(x: 80, y: 260, width: 800, height: 300))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 100, y: 280), b: CGPoint(x: 180, y: 340))]

    let buttons = descendants(of: view).compactMap { $0 as? NSButton }
    let undo = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "undo" })
    let redo = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "redo" })
    undo.performClick(nil)
    XCTAssertEqual(undo.state, .off, "Undo is a momentary action, not a selected editing tool")
    redo.performClick(nil)
    XCTAssertEqual(redo.state, .off, "Redo is a momentary action, not a selected editing tool")
  }

  @MainActor
  func testWideToolbarUsesTwoSemanticRows() throws {
    let size = CGSize(width: 1100, height: 700)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture, done: {},
      initialSelection: CGRect(x: 80, y: 260, width: 800, height: 300))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()

    let toolbar = try XCTUnwrap(view.subviews.compactMap { $0 as? ChromeStackView }.first {
      $0.arrangedSubviews.contains { $0 is NSStackView }
    })
    let rows = toolbar.arrangedSubviews.compactMap { $0 as? NSStackView }
    XCTAssertEqual(rows.count, 2, "A normal-width screenshot should keep the toolbar at two rows")

    let firstRowIDs = rows[0].arrangedSubviews.compactMap { ($0 as? NSButton)?.identifier?.rawValue }
    let secondRowIDs = rows[1].arrangedSubviews.compactMap { ($0 as? NSButton)?.identifier?.rawValue }
    XCTAssertEqual(firstRowIDs.last, "picker")
    XCTAssertEqual(secondRowIDs.first, "delete")
    XCTAssertEqual(secondRowIDs.last, "cancel")
  }

  @MainActor
  private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants(of:))
  }

  @MainActor
  private func render(_ view: NSView) throws -> NSBitmapImageRep {
    let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
      pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height), bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0))
    let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    return rep
  }

  private func checkerboard(width: Int, height: Int) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for y in 0..<height {
      for x in 0..<width {
        let white = (x + y).isMultiple(of: 2)
        context.setFillColor(CGColor(gray: white ? 1 : 0, alpha: 1))
        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
      }
    }
    return context.makeImage()!
  }

  @MainActor
  private func mouseEvent(_ type: NSEvent.EventType, at point: CGPoint, window: NSWindow) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(
      with: type, location: point, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 1,
      clickCount: 1, pressure: 1))
  }
}
