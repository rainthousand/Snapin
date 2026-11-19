import AppKit
import Carbon
import XCTest

@testable import ScreenPin

final class PreferencesPinTests: XCTestCase {
  @MainActor
  func testShortcutsPersistAndRejectDuplicateWithoutMutation() throws {
    let name = "ScreenPinTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    XCTAssertEqual(preferences.captureShortcut, .capture)
    let value = KeyboardShortcut(keyCode: 18, modifiers: UInt32(cmdKey | optionKey))
    try preferences.updateShortcuts(capture: value, ocr: .ocr)
    XCTAssertEqual(AppPreferences(defaults: defaults).captureShortcut, value)
    XCTAssertThrowsError(try preferences.updateShortcuts(capture: value, ocr: value))
    XCTAssertEqual(preferences.ocrShortcut, .ocr)
  }
  func testShortcutValidationAndDisplay() {
    XCTAssertFalse(KeyboardShortcut(keyCode: 19, modifiers: UInt32(shiftKey)).isValid)
    XCTAssertFalse(KeyboardShortcut(keyCode: 999, modifiers: UInt32(cmdKey)).isValid)
    XCTAssertEqual(KeyboardShortcut.capture.displayName, "⇧⌘2")
    XCTAssertTrue(KeyboardShortcut.ocr.isValid)
  }
  @MainActor
  func testCorruptOrUnsupportedStoredShortcutFallsBackSafely() throws {
    let name = "ScreenPinTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(Data("broken".utf8), forKey: "captureShortcut")
    defaults.set(
      try JSONEncoder().encode(KeyboardShortcut(keyCode: 999, modifiers: UInt32(cmdKey))),
      forKey: "ocrShortcut")
    let preferences = AppPreferences(defaults: defaults)
    XCTAssertEqual(preferences.captureShortcut, .capture)
    XCTAssertEqual(preferences.ocrShortcut, .ocr)
  }
  func testZoomKeepsCursorAnchorAtSameRelativeLocation() {
    let frame = CGRect(x: 100, y: 200, width: 400, height: 200)
    let anchor = CGPoint(x: 200, y: 350)
    let result = PinGeometry.scaledFrame(
      frame, size: CGSize(width: 800, height: 400), anchor: anchor)
    XCTAssertEqual((anchor.x - result.minX) / result.width, 0.25, accuracy: 0.0001)
    XCTAssertEqual((anchor.y - result.minY) / result.height, 0.75, accuracy: 0.0001)
  }
  @MainActor
  func testLockTogglesAndOpacityClamps() throws {
    let cg = try fixtureImage()
    let view = PinView(image: NSImage(cgImage: cg, size: CGSize(width: 900, height: 240)))
    let panel = PinPanel(
      contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.contentView = view
    XCTAssertFalse(view.isLocked)
    view.toggleLock()
    XCTAssertTrue(view.isLocked)
    view.adjustOpacity(by: -10)
    XCTAssertEqual(panel.alphaValue, 0.2, accuracy: 0.01)
    view.adjustOpacity(by: 10)
    XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
    view.toggleLock()
    XCTAssertFalse(view.isLocked)
  }

  @MainActor
  func testLongImagePreviewSizeDoesNotReduceSavedPixelsAndResetRestoresImageSize() throws {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 400, height: 8000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 400, height: 8000))
    let cg = try XCTUnwrap(context.makeImage())
    let image = NSImage(cgImage: cg, size: CGSize(width: 200, height: 4000))
    let view = PinView(image: image)
    let panel = PinPanel(
      contentRect: CGRect(x: 0, y: 0, width: 20, height: 400), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.contentView = view
    view.setInitialZoom(0.1)
    let exportedCG = try XCTUnwrap(
      view.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let data = try XCTUnwrap(
      NSBitmapImageRep(cgImage: exportedCG).representation(using: .png, properties: [:]))
    let saved = try XCTUnwrap(NSBitmapImageRep(data: data))
    XCTAssertEqual(saved.pixelsWide, 400)
    XCTAssertEqual(saved.pixelsHigh, 8000)
    view.toggleLock()
    view.resetSize()
    XCTAssertEqual(panel.frame.size, CGSize(width: 20, height: 400))
    view.toggleLock()
    view.resetSize()
    XCTAssertEqual(panel.frame.size, image.size)
  }

  @MainActor
  func testPinsCanHideRestoreAndCloseWithoutLosingWindow() throws {
    let image = NSImage(cgImage: try fixtureImage(), size: CGSize(width: 180, height: 48))
    Pin.show(image, size: image.size, origin: CGPoint(x: 50, y: 50))
    let panel = try XCTUnwrap(
      NSApplication.shared.windows.first { ($0.contentView as? PinView)?.image === image })
    defer { panel.close() }
    XCTAssertTrue(panel.isVisible)
    let originalFrame = panel.frame
    Pin.toggleAllVisibility()
    XCTAssertFalse(panel.isVisible)
    Pin.toggleAllVisibility()
    XCTAssertTrue(panel.isVisible)
    XCTAssertEqual(panel.frame, originalFrame)
    panel.close()
    XCTAssertFalse(panel.isVisible)
  }
  @MainActor
  func testLongPinFirstZoomIsContinuousBelowTwentyPercent() throws {
    let image = NSImage(cgImage: try fixtureImage(), size: CGSize(width: 400, height: 12000))
    let view = PinView(image: image)
    let initial: CGFloat = 0.05
    let panel = PinPanel(
      contentRect: CGRect(x: 0, y: 0, width: 20, height: 600), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.contentView = view
    view.setInitialZoom(initial)
    view.resize(to: initial * 1.01)
    // AppKit rounds window frames to screen coordinates.
    XCTAssertEqual(panel.frame.width, 20.2, accuracy: 1)
    XCTAssertEqual(panel.frame.height, 606, accuracy: 0.01)
    view.resize(to: 0)
    XCTAssertEqual(panel.frame.width, 20, accuracy: 0.01)
    XCTAssertEqual(panel.frame.height, 600, accuracy: 0.01)
  }
}
