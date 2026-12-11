import AppKit
import XCTest

@testable import ScreenPin

final class PinZoomTests: XCTestCase {
  @MainActor private func makePin() throws -> (PinView, PinPanel) {
    let size = CGSize(width: 160, height: 100)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 2))
    let view = PinView(image: NSImage(cgImage: cg, size: size))
    let panel = PinPanel(contentRect: CGRect(origin: CGPoint(x: 100, y: 100), size: size),
      styleMask: .borderless, backing: .buffered, defer: false)
    panel.contentView = view
    return (view, panel)
  }

  private func wheel(_ delta: Int32, units: CGScrollEventUnit, shift: Bool = false) throws -> NSEvent {
    let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1,
      wheel1: delta, wheel2: 0, wheel3: 0))
    if shift { event.flags = .maskShift }
    return try XCTUnwrap(NSEvent(cgEvent: event))
  }

  @MainActor func testWheelReachesFiveTimesWithMatchingWindowAndBadge() throws {
    let (view, panel) = try makePin()
    let outward = try wheel(1, units: .line)
    view.scrollWheel(with: outward)
    XCTAssertGreaterThan(view.zoom, 1, "A fresh pin at 100% can immediately grow")
    for _ in 0..<60 where view.zoom < 5 { view.scrollWheel(with: outward) }
    view.scrollWheel(with: outward)
    XCTAssertEqual(view.zoom, 5)
    XCTAssertEqual(panel.frame.size, CGSize(width: 800, height: 500))
    let badge = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first)
    XCTAssertFalse(badge.isHidden)
    XCTAssertEqual(badge.stringValue, "500%")
    view.scrollWheel(with: try wheel(-1, units: .line))
    XCTAssertLessThan(view.zoom, 5, "Reversing a wheel tick leaves the upper limit immediately")
  }

  @MainActor func testPreciseScrollSnapsFromBothSidesAndContinuesThroughOriginalSize() throws {
    let (view, panel) = try makePin()
    for direction: Int32 in [1, -1] {
      view.resize(to: direction > 0 ? 0.96 : 1.04)
      view.scrollWheel(with: try wheel(3 * direction, units: .pixel))
      XCTAssertEqual(view.zoom, 1)
      XCTAssertEqual(panel.frame.size, view.image.size)
      let smallInput = try wheel(direction, units: .pixel)
      view.scrollWheel(with: smallInput)
      XCTAssertEqual(view.zoom, 1, "A small overshoot settles at exactly 100%")
      for _ in 0..<24 { view.scrollWheel(with: smallInput) }
      XCTAssertGreaterThan((view.zoom - 1) * CGFloat(direction), 0,
        "Continued input in either direction leaves the snap point")
    }
  }

  @MainActor func testMomentumAndReversalDoNotSpendThePreviousSnapIntent() throws {
    let (view, panel) = try makePin()
    view.resize(to: 0.8)
    view.applyZoomInput(logDelta: 0.4)
    XCTAssertEqual(view.zoom, 1, "An input crossing over 100% must land on it")
    view.applyZoomInput(logDelta: 0.4, momentum: true)
    XCTAssertEqual(view.zoom, 1)
    view.applyZoomInput(logDelta: 0.045)
    view.applyZoomInput(logDelta: -0.04)
    XCTAssertEqual(view.zoom, 1)
    view.applyZoomInput(logDelta: -0.04)
    XCTAssertLessThan(view.zoom, 1)
    XCTAssertLessThan(panel.frame.width, view.image.size.width)
  }

  private final class Pinch: NSEvent {
    override var type: EventType { .magnify }
    override var phase: Phase { .changed }
    override var magnification: CGFloat { 0.25 }
    override var locationInWindow: NSPoint { .zero }
  }

  @MainActor func testPinchUsesZoomAndShiftWheelOnlyChangesOpacity() throws {
    let (view, panel) = try makePin()
    view.magnify(with: Pinch())
    XCTAssertEqual(view.zoom, 1.25, accuracy: 0.0001)
    view.scrollWheel(with: try wheel(-20, units: .pixel, shift: true))
    XCTAssertLessThan(panel.alphaValue, 1)
    XCTAssertEqual(view.zoom, 1.25, accuracy: 0.0001)
    view.toggleLock()
    view.magnify(with: Pinch())
    view.scrollWheel(with: try wheel(10, units: .pixel))
    XCTAssertEqual(view.zoom, 1.25, accuracy: 0.0001)
  }

  @MainActor func testCroppingAtFiveTimesPreservesOriginalRetinaScaleAndZoomLimit() throws {
    let (view, panel) = try makePin()
    view.resize(to: 5)
    view.beginCrop()
    func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
      try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 50, y: 50)))
    view.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 250, y: 200)))
    view.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 250, y: 200)))
    XCTAssertFalse(view.isCropping)
    XCTAssertEqual(view.zoom, 5)
    XCTAssertEqual(panel.frame.size, CGSize(width: 200, height: 150))
    XCTAssertEqual(view.image.size, CGSize(width: 40, height: 30))
    let cg = try XCTUnwrap(view.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    XCTAssertEqual(cg.width, 80)
    XCTAssertEqual(cg.height, 60)
    view.scrollWheel(with: try wheel(20, units: .pixel))
    XCTAssertEqual(panel.frame.size, CGSize(width: 200, height: 150))
    view.resetSize()
    XCTAssertEqual(view.zoom, 1)
    XCTAssertEqual(panel.frame.size, view.image.size)
  }
}
