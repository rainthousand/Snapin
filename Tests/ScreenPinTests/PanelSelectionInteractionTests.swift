import AppKit
import XCTest
@testable import ScreenPin

final class PanelSelectionInteractionTests: XCTestCase {
  private let size = CGSize(width: 600, height: 400)
  private let front = CGRect(x: 80, y: 50, width: 420, height: 300)
  private let panel = CGRect(x: 90, y: 60, width: 150, height: 250)
  private let point = CGPoint(x: 150, y: 160)

  @MainActor private func fixture(_ candidates: [CGRect]) throws -> (Overlay, NSWindow) {
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let overlay = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, windowCandidates: candidates)
    let window = NSWindow(contentRect: overlay.bounds, styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = overlay
    return (overlay, window)
  }

  @MainActor private func event(_ type: NSEvent.EventType, at point: CGPoint, in window: NSWindow) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
      clickCount: 1, pressure: 1))
  }

  @MainActor func testStationaryHoverRefinesToPanelAndSingleClickCommitsPreview() throws {
    let (overlay, window) = try fixture([front])
    overlay.setPointer(point)
    XCTAssertEqual(overlay.hoveredWindow, front)
    overlay.installPanelLookup { [panel] point, _ in panel.contains(point) ? panel : nil }
    XCTAssertEqual(overlay.hoveredWindow, panel)
    overlay.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
    overlay.mouseUp(with: try event(.leftMouseUp, at: point, in: window))
    XCTAssertEqual(overlay.sel, panel)
    overlay.undoMark()
    XCTAssertNil(overlay.sel)
    XCTAssertEqual(overlay.hoveredWindow, panel)
  }

  @MainActor func testPanelResultArrivingDuringClickPreservesMouseDownPreview() throws {
    let (overlay, window) = try fixture([front])
    overlay.setPointer(point)
    XCTAssertEqual(overlay.hoveredWindow, front)
    overlay.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
    overlay.installPanelLookup { [panel] _, _ in panel }
    overlay.mouseUp(with: try event(.leftMouseUp, at: point, in: window))
    XCTAssertEqual(overlay.sel, front)
  }

  @MainActor func testDragStartingInsideSuggestedPanelKeepsHandDrawnBounds() throws {
    let (overlay, window) = try fixture([front])
    overlay.installPanelLookup { [panel] point, _ in panel.contains(point) ? panel : nil }
    overlay.setPointer(point)
    XCTAssertEqual(overlay.hoveredWindow, panel)
    let end = CGPoint(x: 320, y: 235)
    overlay.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
    overlay.mouseDragged(with: try event(.leftMouseDragged, at: end, in: window))
    overlay.mouseUp(with: try event(.leftMouseUp, at: end, in: window))
    XCTAssertEqual(overlay.sel, CGRect(x: 150, y: 160, width: 170, height: 75))
  }

  @MainActor func testNoPanelInFrontWindowFallsBackToFrontWindowOverBackgroundPanel() throws {
    let background = CGRect(origin: .zero, size: size)
    let (overlay, window) = try fixture([front, background])
    overlay.installPanelLookup { [panel] _, window in window == background ? panel : nil }
    overlay.setPointer(point)
    XCTAssertEqual(overlay.hoveredWindow, front)
    overlay.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
    overlay.mouseUp(with: try event(.leftMouseUp, at: point, in: window))
    XCTAssertEqual(overlay.sel, front)
  }

  @MainActor func testDifferentDisplaysKeepIndependentPanelLookupsAndOneHover() throws {
    let controller = CaptureController()
    defer { controller.cancel() }
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let leftFrame = CGRect(origin: CGPoint(x: -size.width, y: 90), size: size)
    let rightFrame = CGRect(origin: .zero, size: size)
    for frame in [leftFrame, rightFrame] {
      controller.present(cg, frame: frame, mode: .capture, candidates: [front], show: false)
    }
    let left = try XCTUnwrap(controller.captureWindows.first?.contentView as? Overlay)
    let right = try XCTUnwrap(controller.captureWindows.last?.contentView as? Overlay)
    let rightPanel = CGRect(x: 120, y: 90, width: 180, height: 150)
    left.installPanelLookup { [panel] p, _ in panel.contains(p) ? panel : nil }
    right.installPanelLookup { p, _ in rightPanel.contains(p) ? rightPanel : nil }

    controller.synchronizePointer(at: CGPoint(x: leftFrame.minX + point.x, y: leftFrame.minY + point.y))
    XCTAssertEqual(left.hoveredWindow, panel)
    XCTAssertNil(right.hoveredWindow)
    controller.synchronizePointer(at: point)
    XCTAssertNil(left.hoveredWindow)
    XCTAssertEqual(right.hoveredWindow, rightPanel)
  }

  @MainActor func testControllerDetectsSidebarInFrozenPixelsAndCommitsStationaryPreview() async throws {
    let frame = CGRect(x: 0, y: 0, width: 640, height: 400)
    let sidebar = CGRect(x: 0, y: 0, width: 160, height: 400)
    let frozen = try XCTUnwrap(CGContext(data: nil, width: 640, height: 400,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    frozen.setFillColor(gray: 0.97, alpha: 1)
    frozen.fill(frame)
    frozen.setFillColor(gray: 0.8, alpha: 1)
    frozen.fill(sidebar)

    let controller = CaptureController()
    let memory = SelectionMemory(defaults: .standard)
    let previous = memory.rectangle
    defer {
      memory.rectangle = previous
      controller.cancel()
    }
    controller.present(try XCTUnwrap(frozen.makeImage()), frame: frame, mode: .capture,
      candidates: [frame], show: false)
    let window = try XCTUnwrap(controller.captureWindows.first)
    let overlay = try XCTUnwrap(window.contentView as? Overlay)
    overlay.mouseMoved(with: try event(.mouseMoved, at: point, in: window))
    XCTAssertEqual(overlay.hoveredWindow, frame)

    for _ in 0..<300 where overlay.hoveredWindow == frame {
      try await Task.sleep(for: .milliseconds(10))
    }
    let preview = try XCTUnwrap(overlay.hoveredWindow)
    XCTAssertEqual(preview, sidebar)
    overlay.mouseDown(with: try event(.leftMouseDown, at: point, in: window))
    overlay.mouseUp(with: try event(.leftMouseUp, at: point, in: window))
    XCTAssertEqual(overlay.sel, preview)
  }
}
