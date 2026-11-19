import AppKit
import XCTest

@testable import ScreenPin

/// These tests exercise delivery and cancellation, not device-specific Vision timings.
/// Real recognition performance is measured separately with generated, non-user fixtures.
final class OCRPipelineLatencyTests: XCTestCase {
  @MainActor
  func testRecognitionIsEnqueuedBeforeLoadingUIIsNotified() throws {
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service)
    var receivedLoading = false
    coordinator.onChange = { state in
      guard state == .recognizing else { return }
      receivedLoading = true
      // Loading UI may instantiate AppKit views on its first use. It must not postpone
      // enqueueing the actual work until that construction has finished.
      XCTAssertEqual(service.callbacks.count, 1)
      XCTAssertEqual(service.tokens.count, 1)
    }

    coordinator.start(try fixtureImage())

    XCTAssertTrue(receivedLoading)
    coordinator.cancel()
  }

  @MainActor
  func testSynchronousFastResultIsDeliveredWithoutWaitingForLoadingPresentation() async throws {
    let service = ImmediatePipelineOCR(result: .success("921878"))
    let coordinator = OCRCoordinator(service: service)
    let copied = expectation(description: "fast recognition delivered")
    var copiedText: [String] = []
    var notices: [OCRNoticeContent] = []
    let flow = OCRFlow(coordinator: coordinator, copyText: { text in
      copiedText.append(text)
      copied.fulfill()
      return true
    }, notify: { state, _ in notices.append(state) })

    flow.start(try fixtureImage())
    // A synchronous service completion still returns through the MainActor task. This
    // also protects against an immediate result being lost during start's UI update.
    XCTAssertEqual(coordinator.state, .recognizing)
    await fulfillment(of: [copied], timeout: 2)

    XCTAssertEqual(copiedText, ["921878"])
    XCTAssertEqual(coordinator.state, .succeeded("921878"))
    XCTAssertEqual(notices, [.recognizing, .copied])
    XCTAssertTrue(service.token.wasCancelled)
  }

  @MainActor
  func testDuplicateSuccessCallbackOnlyCopiesOnce() async throws {
    let service = FakeOCR()
    let copied = expectation(description: "one clipboard delivery")
    let duplicateCopy = expectation(description: "no duplicate clipboard delivery")
    duplicateCopy.isInverted = true
    var copiedText: [String] = []
    let flow = OCRFlow(coordinator: OCRCoordinator(service: service), copyText: { text in
      copiedText.append(text)
      if copiedText.count == 1 { copied.fulfill() } else { duplicateCopy.fulfill() }
      return true
    }, notify: { _, _ in })

    flow.start(try fixtureImage())
    service.callbacks[0](.success("921878"))
    await fulfillment(of: [copied], timeout: 2)
    service.callbacks[0](.success("late duplicate"))
    await fulfillment(of: [duplicateCopy], timeout: 0.15)

    XCTAssertEqual(copiedText, ["921878"])
  }

  @MainActor
  func testRepeatedRequestCancelsPreviousAndNeverCopiesItsLateResult() async throws {
    let service = FakeOCR()
    let latestCopied = expectation(description: "latest result delivered")
    var copiedText: [String] = []
    let flow = OCRFlow(coordinator: OCRCoordinator(service: service), copyText: { text in
      copiedText.append(text)
      if text == "latest" { latestCopied.fulfill() }
      return true
    }, notify: { _, _ in })
    let image = try fixtureImage()

    flow.start(image)
    flow.start(image)
    flow.start(image)

    XCTAssertEqual(service.tokens.count, 3)
    XCTAssertTrue(service.tokens[0].wasCancelled)
    XCTAssertTrue(service.tokens[1].wasCancelled)
    XCTAssertFalse(service.tokens[2].wasCancelled)
    service.callbacks[0](.success("superseded first"))
    service.callbacks[1](.success("superseded second"))
    service.callbacks[2](.success("latest"))
    await fulfillment(of: [latestCopied], timeout: 2)

    XCTAssertEqual(copiedText, ["latest"])
    XCTAssertEqual(flow.coordinator.state, .succeeded("latest"))
  }

  @MainActor
  func testLoadingCallbackCanCancelSynchronouslyAndRejectLateResult() async throws {
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service)
    let unexpectedResult = expectation(description: "cancelled request stays cancelled")
    unexpectedResult.isInverted = true
    var states: [OCRCoordinator.State] = []
    var copiedText: [String] = []
    coordinator.onSuccess = { copiedText.append($0); unexpectedResult.fulfill() }
    coordinator.onChange = { [weak coordinator] state in
      states.append(state)
      switch state {
      case .recognizing:
        XCTAssertEqual(service.tokens.count, 1)
        coordinator?.cancel()
      case .succeeded, .failed: unexpectedResult.fulfill()
      default: break
      }
    }

    coordinator.start(try fixtureImage())

    XCTAssertEqual(states, [.recognizing, .cancelled])
    XCTAssertTrue(service.tokens[0].wasCancelled)
    service.callbacks[0](.success("cancelled synchronous loading result"))
    await fulfillment(of: [unexpectedResult], timeout: 0.15)
    XCTAssertEqual(coordinator.state, .cancelled)
    XCTAssertTrue(copiedText.isEmpty)
  }

  @MainActor
  func testLoadingCallbackCanStartNewRequestWithoutOuterTimeoutChangingItsResult() async throws {
    let service = FakeOCR()
    // This short injected timeout tests lifecycle behavior, not recognition performance.
    let coordinator = OCRCoordinator(service: service, timeoutNanoseconds: 500_000_000)
    let latestResult = expectation(description: "reentrant latest request succeeds")
    let staleTransition = expectation(description: "old request never replaces latest state")
    staleTransition.isInverted = true
    let image = try fixtureImage()
    var didRestart = false
    var copiedText: [String] = []
    coordinator.onSuccess = { text in
      copiedText.append(text)
      if text == "latest reentrant result" { latestResult.fulfill() }
      else { staleTransition.fulfill() }
    }
    coordinator.onChange = { [weak coordinator] state in
      switch state {
      case .recognizing where !didRestart:
        didRestart = true
        coordinator?.start(image)
      case .failed: staleTransition.fulfill()
      default: break
      }
    }

    coordinator.start(image)

    XCTAssertTrue(didRestart)
    XCTAssertEqual(service.tokens.count, 2)
    XCTAssertTrue(service.tokens[0].wasCancelled)
    XCTAssertFalse(service.tokens[1].wasCancelled)
    service.callbacks[0](.success("old outer request"))
    service.callbacks[1](.success("latest reentrant result"))
    await fulfillment(of: [latestResult], timeout: 2)
    // Let both injected deadlines elapse. Neither an outer stale deadline nor a
    // retained inner deadline may turn the completed latest request into a failure.
    await fulfillment(of: [staleTransition], timeout: 0.75)

    XCTAssertEqual(copiedText, ["latest reentrant result"])
    XCTAssertEqual(coordinator.state, .succeeded("latest reentrant result"))
    XCTAssertTrue(service.tokens[1].wasCancelled)
  }

  @MainActor
  func testCancelledDelayedLoadingNoticeNeverReappears() async throws {
    _ = NSApplication.shared
    let notice = OCRNotice()
    defer { notice.show(.hidden) }
    var statuses: [OCRNoticeContent] = []
    notice.onStatusChange = { statuses.append($0) }

    notice.show(.recognizing, action: {})
    XCTAssertFalse(notice.panel.isVisible)
    notice.show(.hidden)
    // This is a controlled settling period beyond the loading-presentation delay,
    // not a recognition-speed assertion or an exact millisecond deadline.
    try await Task.sleep(for: .seconds(1))

    XCTAssertFalse(notice.panel.isVisible)
    XCTAssertEqual(notice.current, .hidden)
    XCTAssertEqual(statuses, [.recognizing, .hidden])
  }
}

@MainActor
private final class ImmediatePipelineOCR: OCRRecognizing {
  let token = FakeCancellation()
  private let result: Result<String, OCRFailure>

  init(result: Result<String, OCRFailure>) { self.result = result }

  func start(_ image: CGImage,
    completion: @escaping @Sendable (Result<String, OCRFailure>) -> Void
  ) -> any OCRCancelling {
    completion(result)
    return token
  }
}
