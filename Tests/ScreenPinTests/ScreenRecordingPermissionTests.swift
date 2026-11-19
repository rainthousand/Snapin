import AppKit
import XCTest
@testable import ScreenPin

final class ScreenRecordingPermissionTests: XCTestCase {
  @MainActor
  func testRevokedPermissionDuringCaptureShowsExplanationAndClearsPending() async throws {
    var allowed = true
    var prompts = 0
    let controller = CaptureController(captureOperation: { _ in
      allowed = false
      throw DesktopCaptureFailure.noDisplay
    }, hasPermission: { allowed }, requestPermission: { prompts += 1 },
      reportError: { _ in XCTFail("Permission failure needs actionable explanation") })
    controller.begin(.ocr)
    for _ in 0..<100 where controller.hasCaptureTask {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertEqual(prompts, 1)
    XCTAssertFalse(controller.isCapturePending)
    XCTAssertFalse(controller.hasCaptureTask)
  }
  @MainActor
  func testEveryCaptureModeAndRetryExplainsMissingPermissionWithoutCapturing() {
    var prompts = 0
    var captures = 0
    let controller = CaptureController(captureOperation: { _ in captures += 1; return [] },
      hasPermission: { false }, requestPermission: { prompts += 1 })
    for menu in [false, true] {
      for mode in [Mode.capture, .ocr, .scroll] {
        controller.begin(mode, initiatedFromMenu: menu)
        controller.begin(mode, initiatedFromMenu: menu)
      }
    }
    controller.begin(.capture, allDisplays: true)
    controller.begin(.capture, reuseSelection: true)
    controller.begin(.capture, options: CaptureOptions(scope: .window))
    controller.begin(.capture, options: CaptureOptions(scope: .currentDisplay))
    XCTAssertEqual(prompts, 16)
    XCTAssertEqual(captures, 0)
    XCTAssertFalse(controller.isCapturePending)
    XCTAssertFalse(controller.hasCaptureTask)
    XCTAssertTrue(controller.captureWindows.isEmpty)
  }

  @MainActor
  private func drain() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }

  @MainActor
  func testPromptCoalescesClicksButCanBeShownAgainAfterDismissal() async {
    var prompts = 0, requests = 0, settings = 0
    let prompt = ScreenRecordingPermissionPrompt(explain: { prompts += 1; return false },
      request: { requests += 1 }, openSettings: { settings += 1 })
    prompt.show(); prompt.show(); prompt.show()
    XCTAssertEqual(prompts, 0, "Wait for menu tracking to end")
    await drain()
    XCTAssertEqual(prompts, 1)
    prompt.show()
    await drain()
    XCTAssertEqual(prompts, 2)
    XCTAssertEqual(requests, 0, "Later must not request permissions")
    XCTAssertEqual(settings, 0)
  }

  @MainActor
  func testSettingsChoiceRequestsSystemConsentOnlyOnceAndAlwaysOpensSettings() async {
    var requests = 0, settings = 0
    let prompt = ScreenRecordingPermissionPrompt(explain: { true },
      request: { requests += 1 }, openSettings: { settings += 1 })
    prompt.show(); await drain()
    prompt.show(); await drain()
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(settings, 2)
  }

  @MainActor
  func testAutomatedRetriesAreThrottledButManualRetryStillExplains() async {
    var prompts = 0
    let prompt = ScreenRecordingPermissionPrompt(explain: { prompts += 1; return false },
      request: {}, openSettings: {})
    prompt.show(automated: true); await drain()
    prompt.show(automated: true); await drain()
    XCTAssertEqual(prompts, 1)
    prompt.show(); await drain()
    XCTAssertEqual(prompts, 2)
  }
}
