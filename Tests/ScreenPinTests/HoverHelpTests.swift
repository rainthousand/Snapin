import AppKit
import XCTest
@testable import ScreenPin

final class HoverHelpTests: XCTestCase {
  func testHelpDelayIsDeliberateButQuick() {
    XCTAssertEqual(HoverHelpLayout.delay, 0.5, accuracy: 0.001)
  }

  func testHelpFramePrefersBelowAnchor() {
    let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
    let anchor = CGRect(x: 370, y: 300, width: 40, height: 30)
    let frame = HoverHelpLayout.panelFrame(
      anchor: anchor, contentSize: CGSize(width: 100, height: 18), visibleFrame: visible)
    XCTAssertLessThan(frame.maxY, anchor.minY)
    XCTAssertEqual(frame.midX, anchor.midX, accuracy: 0.001)
  }

  func testHelpFrameMovesAboveAndStaysWithinVisibleScreen() {
    let visible = CGRect(x: -1440, y: 20, width: 1440, height: 900)
    let anchor = CGRect(x: -80, y: 24, width: 30, height: 28)
    let frame = HoverHelpLayout.panelFrame(
      anchor: anchor, contentSize: CGSize(width: 300, height: 18), visibleFrame: visible)
    XCTAssertGreaterThan(frame.minY, anchor.maxY)
    XCTAssertTrue(visible.insetBy(dx: HoverHelpLayout.screenInset, dy: HoverHelpLayout.screenInset).contains(frame))
    XCTAssertLessThanOrEqual(frame.width,
      HoverHelpLayout.maximumTextWidth + HoverHelpLayout.horizontalPadding * 2)
  }

  @MainActor
  func testHelpPanelNeverTakesFocusOrMouseEvents() {
    let panel = HoverHelpPanel()
    XCTAssertFalse(panel.canBecomeKey)
    XCTAssertFalse(panel.canBecomeMain)
    XCTAssertTrue(panel.ignoresMouseEvents)
    XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
  }

  @MainActor
  func testHelpPanelAppearsAboveCaptureOverlay() {
    let panel = HoverHelpPanel()
    XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.screenSaver.rawValue)
    XCTAssertEqual(panel.level, HoverHelpLayout.windowLevel)
  }

  @MainActor
  func testDelayedHelpCanBeDismissedWithoutMouseExit() {
    let center = HoverHelpCenter()
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
      styleMask: .borderless, backing: .buffered, defer: false)
    let button = NSButton(frame: CGRect(x: 10, y: 10, width: 32, height: 32))
    window.contentView?.addSubview(button)
    let registration = HoverHelpRegistration(
      button: button, explanation: "马赛克", center: center,
      hoverCheck: { _ in true })

    registration.scheduleShow()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: HoverHelpLayout.delay + 0.1))
    XCTAssertTrue(center.isPresenting)

    center.dismissAll()
    XCTAssertFalse(center.isPresenting)
    registration.invalidate()
  }

  @MainActor
  func testRealChromeButtonHoverDrivesDelayedHelp() throws {
    let center = HoverHelpCenter()
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
      styleMask: .borderless, backing: .buffered, defer: false)
    let button = ChromeButton(frame: CGRect(x: 10, y: 10, width: 32, height: 32))
    window.contentView?.addSubview(button)
    let registration = HoverHelpRegistration(
      button: button, explanation: "矩形", center: center,
      hoverCheck: { _ in true })
    let event = try XCTUnwrap(NSEvent.mouseEvent(
      with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
      clickCount: 0, pressure: 0))

    button.mouseEntered(with: event)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: HoverHelpLayout.delay + 0.1))
    XCTAssertTrue(center.isPresenting)

    button.mouseExited(with: event)
    XCTAssertFalse(center.isPresenting)
    registration.invalidate()
  }

  @MainActor
  func testHiddenToolbarAncestorPreventsDelayedHelp() {
    let center = HoverHelpCenter()
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
      styleMask: .borderless, backing: .buffered, defer: false)
    let toolbar = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 50))
    let button = NSButton(frame: CGRect(x: 10, y: 10, width: 32, height: 32))
    toolbar.addSubview(button)
    window.contentView?.addSubview(toolbar)
    toolbar.isHidden = true
    let registration = HoverHelpRegistration(
      button: button, explanation: "不会显示", center: center,
      hoverCheck: { _ in true })

    registration.scheduleShow()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: HoverHelpLayout.delay + 0.1))
    XCTAssertFalse(center.isPresenting)
    registration.invalidate()
  }
}
