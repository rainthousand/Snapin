import AppKit
import XCTest

@testable import ScreenPin

final class VisualLayoutTests: XCTestCase {
  @MainActor
  func testControlsNeverOverlapCanvasCursorRegionsInAnyTool() throws {
    let size = CGSize(width: 420, height: 500)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture,
      done: {}, initialSelection: CGRect(x: 20, y: 200, width: 370, height: 200))
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    for key in ["v", "r", "t", "p", "b"] {
      view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)))
      view.layoutSubtreeIfNeeded()
      XCTAssertFalse(view.controlFrames.isEmpty)
      for control in view.controlFrames {
        XCTAssertTrue(view.bounds.contains(control))
        for region in view.canvasCursorRegions(in: view.bounds) {
          XCTAssertTrue(region.intersection(control).isEmpty)
        }
      }
    }
  }

  @MainActor
  func testSelectionTintStaysInsideCandidateAndCrop() throws {
    let size = CGSize(width: 600, height: 400)
    let image = NSImage(size: size, flipped: false) { rect in
      NSColor.white.setFill(); rect.fill(); return true
    }
    let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let view = Overlay(image: image, cg: cg, mode: .capture, done: {},
      windowCandidates: [CGRect(x: 20, y: 20, width: 560, height: 360)])
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    view.mouseMoved(with: try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved,
      location: CGPoint(x: 50, y: 50), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(color.redComponent, color.greenComponent, accuracy: 0.01)
    XCTAssertEqual(color.greenComponent, color.blueComponent, accuracy: 0.01)
    XCTAssertGreaterThan(color.redComponent, 0.80)
    XCTAssertLessThan(color.redComponent, 0.95)
    let outside = try XCTUnwrap(bitmap.colorAt(x: 3, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(outside.redComponent, outside.greenComponent, accuracy: 0.01)
    XCTAssertEqual(outside.greenComponent, outside.blueComponent, accuracy: 0.01)
    XCTAssertGreaterThan(outside.redComponent, 0.98)
    // Explicit crop and window hover use the same selection-only tint.
    view.sel = CGRect(x: 100, y: 100, width: 300, height: 200)
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let selected = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
    XCTAssertGreaterThan(selected.redComponent, 0.80)
    XCTAssertLessThan(selected.redComponent, 0.95)
    let unselected = try XCTUnwrap(bitmap.colorAt(x: 3, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
    XCTAssertGreaterThan(unselected.redComponent, 0.98)
  }

  @MainActor
  func testPinHasNoOverlayCloseControlAndEscapeClosesIt() throws {
    let size = CGSize(width: 480, height: 300)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = PinView(image: NSImage(cgImage: cg, size: size))
    let window = PinPanel(
      contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()
    XCTAssertTrue(view.subviews.compactMap { $0 as? NSButton }.isEmpty)
    let closed = expectation(
      forNotification: NSWindow.willCloseNotification, object: window)
    window.orderFront(nil)
    view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
    wait(for: [closed], timeout: 1)
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("pin.png"))
    }
  }

  @MainActor
  func testEditorCanRenderOffscreenWithAllToolControls() throws {
    let size = CGSize(width: 1366, height: 768)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(
      image: NSImage(cgImage: cg, size: size), cg: cg, mode: .capture, done: {},
      initialSelection: CGRect(x: 70, y: 330, width: 950, height: 320))
    view.marks = [
      Mark(tool: .rect, a: CGPoint(x: 90, y: 530), b: CGPoint(x: 580, y: 625)),
      Mark(tool: .arrow, a: CGPoint(x: 800, y: 430), b: CGPoint(x: 590, y: 560)),
      Mark(tool: .number, a: CGPoint(x: 850, y: 600), b: .zero, text: "1"),
    ]
    let window = NSWindow(
      contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered,
      defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    XCTAssertGreaterThan(bitmap.pixelsWide, 0)
    XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("editor.png"))
      let key = try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "r",
          charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
      view.keyDown(with: key)
      view.layoutSubtreeIfNeeded()
      view.cacheDisplay(in: view.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("editor-style.png"))
      view.appearance = NSAppearance(named: .darkAqua)
      view.needsDisplay = true
      view.cacheDisplay(in: view.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("editor-dark.png"))
    }
  }
}
