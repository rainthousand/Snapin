import CoreGraphics
import XCTest
@testable import ScreenPin

/// All framework replies below are injected. These tests never enumerate or capture real screens.
final class AgentCaptureReliabilityTests: XCTestCase {
  func testImmediateFrameworkSuccessAndDuplicateReplyCompleteOnlyOnce() async throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let value: Int = try await CaptureFrameworkAwaiter.run(timeout: 1, limiter: limiter) { complete in
      complete(.success(42))
      complete(.success(99))
    }
    XCTAssertEqual(value, 42)
    let lease = try limiter.acquire()
    XCTAssertThrowsError(try limiter.acquire())
    lease.release()
    lease.release()
    let next = try limiter.acquire()
    XCTAssertThrowsError(try limiter.acquire())
    next.release()
  }

  func testFrameworkErrorIsNotTurnedIntoASuccessfulImage() async throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    do {
      let _: Int = try await CaptureFrameworkAwaiter.run(limiter: limiter) { complete in
        complete(.failure(InjectedError.unavailable))
      }
      XCTFail("A failed framework operation must propagate its error")
    } catch is InjectedError {} catch { XCTFail("Unexpected error: \(error)") }
    try limiter.acquire().release()
  }

  func testUnresponsiveFrameworkTimesOutAndLateReplyReleasesItsNativeSlot() async throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let replies = CaptureReplyProbe<Int>()
    do {
      let _: Int = try await CaptureFrameworkAwaiter.run(timeout: 0.02, limiter: limiter) { complete in
        replies.install(complete)
      }
      XCTFail("Missing framework callback must not wait forever")
    } catch is DesktopCaptureFailure {} catch { XCTFail("Unexpected error: \(error)") }
    // The waiter ended, but native work is still outstanding: repeated requests are bounded.
    XCTAssertThrowsError(try limiter.acquire())
    replies.complete(.success(7))
    let value: Int = try await CaptureFrameworkAwaiter.run(timeout: 1, limiter: limiter) { complete in
      complete(.success(8))
    }
    XCTAssertEqual(value, 8)
  }

  func testCancellationReturnsBeforeNonCooperatingFrameworkCallback() async throws {
    let started = expectation(description: "injected framework operation started")
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let replies = CaptureReplyProbe<Int>()
    let task = Task {
      try await CaptureFrameworkAwaiter.run(timeout: 5, limiter: limiter) { complete in
        replies.install(complete)
        started.fulfill()
      }
    }
    await fulfillment(of: [started], timeout: 1)
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("A cancelled request must not publish a screenshot")
    } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    XCTAssertThrowsError(try limiter.acquire())
    replies.complete(.success(123))
    try limiter.acquire().release()
  }

  func testAlreadyCancelledRequestNeverStartsFrameworkWork() async {
    let started = expectation(description: "cancelled request must not start capture")
    started.isInverted = true
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let task = Task {
      while !Task.isCancelled { await Task.yield() }
      return try await CaptureFrameworkAwaiter.run(timeout: 1, limiter: limiter) { complete in
        started.fulfill()
        complete(.success(1))
      }
    }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("An already cancelled request should fail")
    } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    await fulfillment(of: [started], timeout: 0.02)
  }

  func testTimeoutCancellationRaceNeverDoubleResumesAndLateCallbacksRecoverCapacity() async throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    for _ in 0..<12 {
      let started = expectation(description: "race operation started")
      let replies = CaptureReplyProbe<Int>()
      let task = Task {
        try await CaptureFrameworkAwaiter.run(timeout: 0.002, limiter: limiter) { complete in
          replies.install(complete)
          started.fulfill()
        }
      }
      await fulfillment(of: [started], timeout: 1)
      let cancel = Task {
        try? await Task.sleep(nanoseconds: 2_000_000)
        task.cancel()
      }
      do {
        _ = try await task.value
        XCTFail("No callback was delivered before cancellation/deadline")
      } catch is CancellationError {} catch is DesktopCaptureFailure {} catch {
        XCTFail("Unexpected error: \(error)")
      }
      await cancel.value
      replies.complete(.success(1))
      try limiter.acquire().release()
    }
  }

  func testRepeatedTimeoutsCannotAccumulateUnlimitedNativeCaptures() async throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 2)
    let first = CaptureReplyProbe<Int>()
    let second = CaptureReplyProbe<Int>()
    for replies in [first, second] {
      do {
        let _: Int = try await CaptureFrameworkAwaiter.run(timeout: 0.002, limiter: limiter) {
          replies.install($0)
        }
        XCTFail("Missing native callback must time out")
      } catch is DesktopCaptureFailure {} catch { XCTFail("Unexpected error: \(error)") }
    }
    do {
      let _: Int = try await CaptureFrameworkAwaiter.run(timeout: 1, limiter: limiter) { complete in
        XCTFail("Native work must not start when orphan capacity is exhausted")
        complete(.success(0))
      }
      XCTFail("Exhausted native-call capacity should be an explicit failure")
    } catch is DesktopCaptureFailure {} catch { XCTFail("Unexpected error: \(error)") }
    first.complete(.success(1))
    let value: Int = try await CaptureFrameworkAwaiter.run(timeout: 1, limiter: limiter) {
      $0(.success(2))
    }
    XCTAssertEqual(value, 2)
    second.complete(.success(3))
  }

  func testOwnerChangeHiddenWindowAndMovementNeverFallBackToAnotherTarget() async throws {
    try await MainActor.run {
      let original = CGRect(x: -1000, y: 300, width: 800, height: 600)
      XCTAssertNoThrow(try AgentCapture.validateWindowIdentity(expectedPID: 9, currentPID: 9,
        expectedFrame: original, currentFrame: original, isOnScreen: true))
      XCTAssertThrowsError(try AgentCapture.validateWindowIdentity(expectedPID: 9, currentPID: 10,
        expectedFrame: original, currentFrame: original, isOnScreen: true)) { error in
          guard case AgentCaptureError.targetNotFound = error else {
            return XCTFail("Unexpected error: \(error)")
          }
        }
      XCTAssertThrowsError(try AgentCapture.validateWindowIdentity(expectedPID: 9, currentPID: 9,
        expectedFrame: original, currentFrame: original, isOnScreen: false))
      XCTAssertThrowsError(try AgentCapture.validateWindowIdentity(expectedPID: 9, currentPID: 9,
        expectedFrame: original, currentFrame: original.offsetBy(dx: 20, dy: 0), isOnScreen: true)) {
          error in
          guard case AgentCaptureError.targetChanged = error else {
            return XCTFail("Unexpected error: \(error)")
          }
        }
    }
  }

  func testWindowImageBudgetRejectsInvalidAndOversizedGeometryBeforeIntegerConversion() async throws {
    try await MainActor.run {
      XCTAssertNoThrow(try AgentCapture.validateWindowImageBudget(
        frame: CGRect(x: -1920, y: -600, width: 1920, height: 1080), scale: 2))
      for frame in [CGRect.zero, CGRect.infinite,
        CGRect(x: 0, y: 0, width: 100_000, height: 100_000)] {
        XCTAssertThrowsError(try AgentCapture.validateWindowImageBudget(frame: frame, scale: 2))
      }
      for scale in [CGFloat(0), -1, .infinity, .nan] {
        XCTAssertThrowsError(try AgentCapture.validateWindowImageBudget(
          frame: CGRect(x: 0, y: 0, width: 10, height: 10), scale: scale))
      }
    }
  }
}

private enum InjectedError: Error { case unavailable }

private final class CaptureReplyProbe<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var callback: (@Sendable (Result<Value, Error>) -> Void)?
  func install(_ callback: @escaping @Sendable (Result<Value, Error>) -> Void) {
    lock.lock(); self.callback = callback; lock.unlock()
  }
  func complete(_ result: Result<Value, Error>) {
    lock.lock(); let callback = callback; self.callback = nil; lock.unlock()
    callback?(result)
  }
}
