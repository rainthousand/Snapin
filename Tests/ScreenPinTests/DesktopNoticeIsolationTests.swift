import AppKit
import XCTest
@testable import ScreenPin

final class DesktopNoticeIsolationTests: XCTestCase {
  func testNormalAppAndDevelopmentLaunchesKeepDesktopFeedback() {
    for environment in [[:], ["DEBUG": "1"], ["SWIFT_DEBUG": "1"],
      [DesktopNoticePresentationPolicy.visualQAEnvironmentKey: "0"]]
    {
      XCTAssertTrue(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
        environment: environment, arguments: ["/Applications/Snapin.app/Contents/MacOS/ScreenPin"],
        hasLoadedXCTest: false))
    }
  }

  func testLoadedXCTestSuppressesDesktopNotices() {
    XCTAssertFalse(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
      environment: [:], arguments: ["/usr/bin/xctest"], hasLoadedXCTest: true))
  }

  func testXcodeTestEnvironmentSuppressesDesktopNotices() {
    for key in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCInjectBundleInto"] {
      XCTAssertFalse(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
        environment: [key: "/tmp/test-run"], arguments: ["test-host"], hasLoadedXCTest: false))
    }
    XCTAssertTrue(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
      environment: ["XCTestConfigurationFilePath": ""], arguments: ["Snapin"], hasLoadedXCTest: false))
  }

  func testSwiftPMAndStandaloneTestBundleRunnersSuppressDesktopNotices() {
    for arguments in [
      ["/project/.build/debug/ScreenPinPackageTests.xctest/Contents/MacOS/ScreenPinPackageTests"],
      ["/usr/bin/xctest", "/project/.build/debug/ScreenPinPackageTests.xctest"],
    ] {
      XCTAssertFalse(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
        environment: [:], arguments: arguments, hasLoadedXCTest: false))
    }
  }

  func testVisualQARequiresExplicitOptIn() {
    for value in ["", "0", "true"] {
      XCTAssertFalse(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
        environment: [DesktopNoticePresentationPolicy.visualQAEnvironmentKey: value],
        arguments: ["tests.xctest"], hasLoadedXCTest: true))
    }

  func testActualUnitTestRunnerIsIsolatedByDefault() throws {
    try XCTSkipIf(ProcessInfo.processInfo.environment[
      DesktopNoticePresentationPolicy.visualQAEnvironmentKey] == "1",
      "Desktop notices were explicitly enabled for visual QA")
    XCTAssertFalse(DesktopNoticePresentationPolicy.allowsDesktopPresentation,
      "The real test runner must be detected, not just the synthetic policy fixtures")
  }
    XCTAssertTrue(DesktopNoticePresentationPolicy.shouldPresentOnDesktop(
      environment: [DesktopNoticePresentationPolicy.visualQAEnvironmentKey: "1"],
      arguments: ["tests.xctest"], hasLoadedXCTest: true))
  }

  @MainActor
  func testFeedbackDoesNotOrderTestMessagesOntoDesktop() throws {
    try XCTSkipIf(DesktopNoticePresentationPolicy.allowsDesktopPresentation,
      "Desktop notices were explicitly enabled for visual QA")
    let notice = FeedbackNotice()
    notice.show("Test-only grouping feedback")
    XCTAssertFalse(notice.panel.isVisible)
  }

  @MainActor
  func testCaptureFailureNoticeCanAppearAboveEditorWithoutTakingKeyboardFocus() {
    let notice = FeedbackNotice()
    let surface = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
      styleMask: .borderless, backing: .buffered, defer: false)
    surface.isReleasedWhenClosed = false
    surface.level = .screenSaver
    defer { surface.close(); notice.panel.orderOut(nil) }
    notice.show("Copy failed", above: surface)
    XCTAssertGreaterThan(notice.panel.level.rawValue, surface.level.rawValue)
    XCTAssertFalse(notice.panel.canBecomeKey)
    XCTAssertFalse(notice.panel.canBecomeMain)
    notice.show("Ordinary feedback")
    XCTAssertEqual(notice.panel.level, .floating)
  }

  @MainActor
  func testDelayedOCRKeepsStateButNeverOrdersWindowOntoDesktop() async throws {
    try XCTSkipIf(DesktopNoticePresentationPolicy.allowsDesktopPresentation,
      "Desktop notices were explicitly enabled for visual QA")
    let notice = OCRNotice()
    defer { notice.show(.hidden) }
    var statuses: [OCRNoticeContent] = []
    notice.onStatusChange = { statuses.append($0) }
    notice.show(.recognizing)
    try await Task.sleep(for: .milliseconds(550))
    XCTAssertEqual(notice.current, .recognizing)
    XCTAssertEqual(statuses, [.recognizing])
    XCTAssertFalse(notice.panel.isVisible)
    notice.show(.failed(.empty))
    // Failure normally presents immediately, on the next main-actor task turn.
    try await Task.sleep(for: .milliseconds(20))
    XCTAssertEqual(notice.current, .failed(.empty))
    XCTAssertEqual(statuses.last, .failed(.empty))
    XCTAssertFalse(notice.panel.isVisible)
  }

  @MainActor
  func testHoverHelpCanBeLaidOutWithoutAppearingOnDesktop() throws {
    try XCTSkipIf(DesktopNoticePresentationPolicy.allowsDesktopPresentation,
      "Desktop notices were explicitly enabled for visual QA")
    let panel = HoverHelpPanel()
    panel.present(text: "矩形", anchor: CGRect(x: 100, y: 100, width: 32, height: 32),
      visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
    XCTAssertGreaterThan(panel.frame.width, 0)
    XCTAssertFalse(panel.isVisible)
  }
}
