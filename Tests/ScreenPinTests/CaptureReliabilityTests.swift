import AppKit
import XCTest
@testable import ScreenPin

@MainActor
private final class CaptureProbe {
  var calls = 0
  var continuation: CheckedContinuation<[DesktopCapture.Snapshot], Error>?
  func capture(_ all: Bool) async throws -> [DesktopCapture.Snapshot] {
    calls += 1
    return try await withCheckedThrowingContinuation { continuation = $0 }
  }
  func resolve() {
    continuation?.resume(returning: [])
    continuation = nil
  }
}

final class CaptureReliabilityTests: XCTestCase {
  @MainActor
  private func settle(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("Capture state did not settle")
  }

  @MainActor
  func testCancelIgnoresLateResultAndAllowsRetryOnlyAfterServiceExits() async throws {
    let probe = CaptureProbe()
    var messages: [String] = []
    let controller = CaptureController(captureOperation: { try await probe.capture($0) },
      hasPermission: { true }, reportError: { messages.append($0) }, preparationDelay: .zero)
    controller.begin(.capture)
    try await settle { probe.calls == 1 }
    controller.begin(.ocr)
    XCTAssertEqual(probe.calls, 1)
    XCTAssertEqual(messages.count, 1)
    controller.cancel()
    XCTAssertFalse(controller.isCapturePending)
    controller.begin(.capture)
    XCTAssertEqual(probe.calls, 1)
    probe.resolve()
    try await settle { !controller.hasCaptureTask }
    XCTAssertTrue(controller.captureWindows.isEmpty)
    controller.begin(.capture)
    try await settle { probe.calls == 2 }
    controller.cancel()
    probe.resolve()
    try await settle { !controller.hasCaptureTask }
    XCTAssertTrue(controller.captureWindows.isEmpty)
  }

  @MainActor
  func testTimeoutAndDisplayChangeInvalidatePendingResult() async throws {
    let probe = CaptureProbe()
    var messages: [String] = []
    let controller = CaptureController(captureOperation: { try await probe.capture($0) },
      hasPermission: { true }, reportError: { messages.append($0) },
      preparationDelay: .zero, captureTimeout: .milliseconds(30))
    controller.begin(.capture)
    try await settle { probe.calls == 1 && !controller.isCapturePending }
    XCTAssertEqual(messages.count, 1)
    XCTAssertTrue(controller.hasCaptureTask)
    probe.resolve()
    try await settle { !controller.hasCaptureTask }
    controller.begin(.capture)
    try await settle { probe.calls == 2 }
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    try await settle { !controller.isCapturePending }
    probe.resolve()
    try await settle { !controller.hasCaptureTask }
    XCTAssertTrue(controller.captureWindows.isEmpty)
  }

  @MainActor
  func testStartingSelectionOnPeerClearsOldEditorAndUndo() throws {
    let controller = CaptureController()
    let size = CGSize(width: 500, height: 400)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 2))
    for x in [-500.0, 0] {
      controller.present(cg, frame: CGRect(x: x, y: 0, width: 500, height: 400),
        mode: .capture, candidates: [], initial: CGRect(x: 20, y: 20, width: 100, height: 100), show: false)
    }
    let views = try controller.captureWindows.map { try XCTUnwrap($0.contentView as? Overlay) }
    views[1].resetSelectionForPeer()
    XCTAssertTrue(controller.shouldFocus(views[0]))
    XCTAssertFalse(controller.shouldFocus(views[1]), "Hover must not steal keyboard from existing selection")
    views[0].marks = [Mark(tool: .rect, a: CGPoint(x: 30, y: 30), b: CGPoint(x: 90, y: 90))]
    views[1].mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
      location: CGPoint(x: 50, y: 50), modifierFlags: [], timestamp: 0,
      windowNumber: controller.captureWindows[1].windowNumber, context: nil,
      eventNumber: 0, clickCount: 1, pressure: 0)))
    XCTAssertNil(views[0].sel)
    XCTAssertTrue(views[0].marks.isEmpty)
    XCTAssertTrue(views[0].controlFrames.isEmpty)
    XCTAssertNotNil(views[1].sel)
    XCTAssertTrue(controller.window === controller.captureWindows[1])
    XCTAssertFalse(controller.shouldFocus(views[0]))
    XCTAssertTrue(controller.shouldFocus(views[1]))
    controller.cancel()
  }

  func testNativeDisplayBudgetDoesNotUpscaleLowDensityScreen() throws {
    let screens = [DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 3000, height: 2000), scale: 2),
      DisplayGeometry(id: 2, frame: CGRect(x: 3000, y: 0, width: 4000, height: 2000), scale: 1)]
    XCTAssertNoThrow(try DesktopGeometry.validateCaptureBudget(screens, composited: false))
    XCTAssertThrowsError(try DesktopGeometry.validateCaptureBudget(screens, composited: true))
    XCTAssertThrowsError(try DesktopGeometry.validateCaptureBudget([], composited: false))
    let huge = DisplayGeometry(id: 3, frame: CGRect(x: 0, y: 0, width: 10000, height: 10000), scale: 2)
    XCTAssertThrowsError(try DesktopGeometry.validateCaptureBudget([huge], composited: false))
    let invalid = DisplayGeometry(id: 3, frame: CGRect(x: 0, y: 0, width: 100, height: 100), scale: .nan)
    XCTAssertThrowsError(try DesktopGeometry.validateCaptureBudget([invalid], composited: false))
    let large = DisplayGeometry(id: 4, frame: CGRect(x: 0, y: 0, width: 3000, height: 2500), scale: 2)
    XCTAssertThrowsError(try DesktopGeometry.validateCaptureBudget([large, large, large], composited: false))
  }
}
