import AppKit
import XCTest
@testable import ScreenPin

final class CaptureCancellationTests: XCTestCase {
  @MainActor
  func testInactiveEscapeDoesNothingAndCompletedSessionsAreNotCancelled() {
    let cancellation = CaptureCancellation(usesSystemEvents: false)
    var calls = 0
    XCTAssertFalse(cancellation.cancelAll())
    let id = cancellation.begin { calls += 1 }
    XCTAssertTrue(cancellation.isActive)
    cancellation.end(id)
    XCTAssertFalse(cancellation.cancelAll())
    XCTAssertEqual(calls, 0)
  }

  @MainActor
  func testSystemAllowsUnmodifiedEscapeRegistrationWithoutInputMonitoring() {
    _ = NSApplication.shared
    let cancellation = CaptureCancellation()
    let id = cancellation.begin {}
    defer { cancellation.end(id) }
    XCTAssertEqual(cancellation.registrationStatus, 0,
      "Chrome-focused cancellation requires a successfully registered global Escape hotkey")
  }

  @MainActor
  func testEscapeCancelsEveryActiveStageExactlyOnce() {
    let cancellation = CaptureCancellation(usesSystemEvents: false)
    var cancelled: Set<String> = []
    for stage in ["preparation", "selection", "OCR", "scroll", "encoding"] {
      _ = cancellation.begin { cancelled.insert(stage) }
    }
    XCTAssertTrue(cancellation.cancelAll())
    XCTAssertEqual(cancelled.count, 5)
    XCTAssertFalse(cancellation.isActive)
    XCTAssertFalse(cancellation.cancelAll())
  }

  @MainActor
  func testCancellationCallbackCanEndItsOwnLease() {
    let cancellation = CaptureCancellation(usesSystemEvents: false)
    var id: UUID?
    id = cancellation.begin { cancellation.end(id) }
    XCTAssertTrue(cancellation.cancelAll())
    XCTAssertFalse(cancellation.isActive)
  }

  @MainActor
  func testEscapeDuringPreparationPreventsCaptureStarting() async throws {
    var captures = 0
    let controller = CaptureController(captureOperation: { _ in
      captures += 1
      return []
    }, hasPermission: { true }, reportError: { _ in XCTFail("Cancelled capture must remain silent") },
      preparationDelay: .seconds(5))
    controller.begin(.capture, initiatedFromMenu: true)
    XCTAssertTrue(controller.isCapturePending)
    XCTAssertTrue(CaptureCancellation.shared.cancelAll())
    XCTAssertFalse(controller.isCapturePending)
    for _ in 0..<100 where controller.hasCaptureTask {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertFalse(controller.hasCaptureTask)
    XCTAssertEqual(captures, 0)
    XCTAssertTrue(controller.captureWindows.isEmpty)
  }

  @MainActor
  func testEscapeCancelsOCRAndDropsLateResult() async throws {
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service)
    var copies = 0
    coordinator.onSuccess = { _ in copies += 1 }
    coordinator.start(try fixtureImage())
    XCTAssertTrue(CaptureCancellation.shared.cancelAll())
    XCTAssertEqual(coordinator.state, .cancelled)
    XCTAssertTrue(service.tokens[0].wasCancelled)
    service.callbacks[0](.success("late result"))
    try await Task.sleep(for: .milliseconds(10))
    XCTAssertEqual(copies, 0)
  }

  @MainActor
  func testEscapeClosesAndInvalidatesSelectionOnAllDisplays() throws {
    let controller = CaptureController()
    let image = try fixtureImage()
    for x in [0.0, 450.0] {
      controller.present(image, frame: CGRect(x: x, y: 0, width: 450, height: 120),
        mode: .capture, candidates: [], show: false)
    }
    let overlays = controller.captureWindows.compactMap { $0.contentView as? Overlay }
    XCTAssertEqual(overlays.count, 2)
    XCTAssertTrue(CaptureCancellation.shared.cancelAll())
    XCTAssertTrue(controller.captureWindows.isEmpty)
    XCTAssertTrue(overlays.allSatisfy(\.closed))
  }
}
