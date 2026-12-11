import AppKit
import XCTest

@testable import ScreenPin

final class PinPolishTests: XCTestCase {
  @MainActor
  func testZoomPercentageRemainsOnScreenForOversizedPin() throws {
    _ = NSApplication.shared
    let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
      ?? NSScreen.main).visibleFrame
    let size = CGSize(width: screen.width / 3, height: screen.height / 3)
    let center = CGPoint(x: screen.midX, y: screen.midY)
    let window = PinPanel(contentRect: CGRect(
      x: center.x - size.width / 2, y: center.y - size.height / 2,
      width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
    let view = PinView(image: NSImage(size: size))
    window.contentView = view
    view.resize(to: 5, anchor: center)
    view.layoutSubtreeIfNeeded()

    XCTAssertLessThan(window.frame.minX, screen.minX)
    XCTAssertLessThan(window.frame.minY, screen.minY)
    let badge = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first)
    XCTAssertEqual(badge.stringValue, "500%")
    XCTAssertTrue(screen.contains(window.convertToScreen(view.convert(badge.frame, to: nil))))
  }

  @MainActor
  func testTinyPinUsesWholeSurfaceForDraggingAndKeepsCloseMenuAvailable() {
    _ = NSApplication.shared
    let view = PinView(image: NSImage(size: CGSize(width: 200, height: 200)))
    let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 24, height: 24),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()
    XCTAssertTrue(view.subviews.compactMap { $0 as? NSButton }.isEmpty)
    XCTAssertTrue(view.hitTest(CGPoint(x: 12, y: 12)) === view)
    XCTAssertTrue(view.menu!.items.contains { $0.title == "关闭贴图" })
    window.setContentSize(CGSize(width: 100, height: 100))
    view.layoutSubtreeIfNeeded()
    XCTAssertTrue(view.subviews.compactMap { $0 as? NSButton }.isEmpty)
  }

  @MainActor
  func testResetSizeKeepsTallImageTopControlsReachable() throws {
    _ = NSApplication.shared
    let screen = try XCTUnwrap(NSScreen.main).visibleFrame
    let originalSize = CGSize(width: 200, height: screen.height * 4)
    let view = PinView(image: NSImage(size: originalSize))
    let window = NSPanel(contentRect: CGRect(x: screen.midX, y: screen.midY, width: 50, height: 200),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    view.setInitialZoom(0.25)
    view.resetSize()
    XCTAssertEqual(window.frame.size.width, originalSize.width, accuracy: 1)
    XCTAssertEqual(window.frame.size.height, originalSize.height, accuracy: 1)
    let topPoint = CGPoint(x: window.frame.minX + 1, y: window.frame.maxY - 1)
    XCTAssertTrue(NSScreen.screens.contains { $0.visibleFrame.contains(topPoint) })
  }

  @MainActor
  func testClickThroughKeepsPinChromelessAndCloseMenuAvailable() {
    _ = NSApplication.shared
    let view = PinView(image: NSImage(size: CGSize(width: 200, height: 150)))
    let window = NSPanel(
      contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    view.refreshControls()
    XCTAssertTrue(view.subviews.compactMap { $0 as? NSButton }.isEmpty)
    window.ignoresMouseEvents = true
    view.refreshControls()
    window.ignoresMouseEvents = false
    view.refreshControls()
    XCTAssertTrue(view.subviews.compactMap { $0 as? NSButton }.isEmpty)
    XCTAssertTrue(view.menu!.items.contains { $0.title.contains("穿透") })
    XCTAssertTrue(view.menu!.items.contains { $0.title == "关闭贴图" })
  }

  @MainActor
  func testPinPreferencesAreOptInAndPositionIsMetadataOnly() {
    let suite = "ScreenPin.PinPolish.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = AppPreferences(defaults: defaults)
    XCTAssertFalse(preferences.rememberPinPosition)
    preferences.lastPinOrigin = CGPoint(x: -100, y: 30)
    XCTAssertNil(preferences.lastPinOrigin)
    preferences.rememberPinPosition = true
    preferences.lastPinOrigin = CGPoint(x: -100, y: 30)
    XCTAssertEqual(AppPreferences(defaults: defaults).lastPinOrigin, CGPoint(x: -100, y: 30))
    preferences.rememberPinPosition = false
    XCTAssertNil(defaults.object(forKey: "lastPinOrigin"))
  }

  @MainActor
  func testInvalidSavedPositionIsIgnored() {
    let suite = "ScreenPin.PinPolish.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = AppPreferences(defaults: defaults)
    preferences.rememberPinPosition = true
    defaults.set([1.0], forKey: "lastPinOrigin")
    XCTAssertNil(preferences.lastPinOrigin)
    preferences.lastPinOrigin = CGPoint(x: CGFloat.infinity, y: 0)
    XCTAssertNil(preferences.lastPinOrigin)
  }

  func testDisconnectedDisplayPositionRecoversWithoutResizingImage() {
    let frame = CGRect(x: -1500, y: 200, width: 300, height: 240)
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let result = PinGeometry.visibleFrame(frame, screens: [screen])
    XCTAssertEqual(result.size, frame.size)
    XCTAssertTrue(screen.contains(result))
  }

  func testNegativeOriginDisplayRemainsSupported() {
    let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
    let frame = CGRect(x: -1300, y: 200, width: 300, height: 240)
    XCTAssertEqual(PinGeometry.visibleFrame(frame, screens: [screen]), frame)
  }
  func testVeryTallRestoredPinKeepsTopEdgeOnScreen() {
    let screen = CGRect(x: 0, y: 30, width: 1440, height: 870)
    let frame = CGRect(x: 100, y: 100, width: 300, height: 12000)
    let result = PinGeometry.visibleFrame(frame, screens: [screen])
    XCTAssertEqual(result.size, frame.size)
    XCTAssertEqual(result.maxY, screen.maxY)
    XCTAssertTrue(screen.contains(CGPoint(x: result.minX + 26, y: result.maxY - 26)))
  }
}
