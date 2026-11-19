import Foundation
import XCTest
@testable import ScreenPin

private final class OCRSchedulerExecutor: @unchecked Sendable {
  private let lock = NSLock()
  private var jobs: [OCRWorkScheduler.Work] = []
  private var values: [String] = []
  func enqueue(_ job: @escaping OCRWorkScheduler.Work) {
    lock.lock(); jobs.append(job); lock.unlock()
  }
  func record(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
  var events: [String] { lock.lock(); defer { lock.unlock() }; return values }
  var count: Int { lock.lock(); defer { lock.unlock() }; return jobs.count }
  func drain() {
    while true {
      lock.lock()
      let job = jobs.isEmpty ? nil : jobs.removeFirst()
      lock.unlock()
      guard let job else { return }
      job()
    }
  }
}
private final class OCRSchedulerPayload: @unchecked Sendable {
  func touch() {}
}

final class OCRWorkSchedulerTests: XCTestCase {
  func testOnlyActiveAndLatestPendingExecuteAndAllDiscardedCompleteOnce() {
    let executor = OCRSchedulerExecutor()
    let scheduler = OCRWorkScheduler(execute: executor.enqueue)
    for index in 0..<20 {
      scheduler.submit(id: UUID(), work: { executor.record("run\(index)") },
        discarded: { executor.record("discard\(index)") })
    }
    XCTAssertEqual(executor.count, 1, "No unbounded DispatchQueue image closures")
    executor.drain()
    XCTAssertEqual(executor.events.filter { $0.hasPrefix("run") }, ["run0", "run19"])
    XCTAssertEqual(executor.events.filter { $0.hasPrefix("discard") }.count, 18)
    XCTAssertEqual(Set(executor.events).count, 20)
    scheduler.submit(id: UUID(), work: { executor.record("next") }, discarded: {})
    executor.drain()
    XCTAssertEqual(executor.events.last, "next")
  }

  func testCancellingPendingReleasesItsImagePayloadWithoutWaitingForNativeWork() {
    let executor = OCRSchedulerExecutor()
    let scheduler = OCRWorkScheduler(execute: executor.enqueue)
    scheduler.submit(id: UUID(), work: {}, discarded: {})
    let pendingID = UUID()
    weak var retained: OCRSchedulerPayload?
    do {
      let payload = OCRSchedulerPayload()
      retained = payload
      scheduler.submit(id: pendingID, work: { payload.touch() },
        discarded: { executor.record("cancelled") })
    }
    XCTAssertNotNil(retained)
    scheduler.cancelPending(id: pendingID)
    XCTAssertNil(retained, "Pending image owner must release before the old request finishes")
    scheduler.cancelPending(id: pendingID)
    executor.drain()
    XCTAssertEqual(executor.events, ["cancelled"])
  }

  func testReplacingPendingReleasesOldPayloadImmediately() {
    let executor = OCRSchedulerExecutor()
    let scheduler = OCRWorkScheduler(execute: executor.enqueue)
    scheduler.submit(id: UUID(), work: {}, discarded: {})
    weak var retained: OCRSchedulerPayload?
    do {
      let payload = OCRSchedulerPayload(); retained = payload
      scheduler.submit(id: UUID(), work: { payload.touch() }, discarded: {})
    }
    scheduler.submit(id: UUID(), work: { executor.record("latest") }, discarded: {})
    XCTAssertNil(retained)
    executor.drain()
    XCTAssertEqual(executor.events, ["latest"])
  }

  func testConcurrentSubmissionStillBoundsExecutorAndDiscardsExactlyOnce() {
    let executor = OCRSchedulerExecutor()
    let scheduler = OCRWorkScheduler(execute: executor.enqueue)
    DispatchQueue.concurrentPerform(iterations: 200) { index in
      scheduler.submit(id: UUID(), work: { executor.record("run\(index)") },
        discarded: { executor.record("discard\(index)") })
    }
    XCTAssertEqual(executor.count, 1)
    executor.drain()
    XCTAssertEqual(executor.events.filter { $0.hasPrefix("run") }.count, 2)
    XCTAssertEqual(executor.events.count, 200)
    XCTAssertEqual(Set(executor.events.map { $0.replacingOccurrences(of: "run", with: "").replacingOccurrences(of: "discard", with: "") }).count, 200)
  }

  func testDiscardCallbacksCanReenterWithoutDeadlockAndNeverReplaceActive() {
    let executor = OCRSchedulerExecutor()
    let scheduler = OCRWorkScheduler(execute: executor.enqueue)
    let activeID = UUID()
    scheduler.submit(id: activeID, work: { executor.record("active") }, discarded: { XCTFail() })
    scheduler.submit(id: UUID(), work: { XCTFail() }, discarded: {
      scheduler.cancelPending(id: activeID) // Native cancellation is handled by its own token.
      scheduler.submit(id: UUID(), work: { executor.record("reentrant latest") }, discarded: {})
    })
    scheduler.submit(id: UUID(), work: { XCTFail() }, discarded: { executor.record("superseded") })
    executor.drain()
    XCTAssertEqual(executor.events, ["superseded", "active", "reentrant latest"])
  }

  func testCancellationHookInstalledAfterCancelFiresOnceAndCanReenterToken() {
    let cancellation = VisionCancellation()
    let executor = OCRSchedulerExecutor()
    cancellation.cancel()
    cancellation.whenCancelled {
      XCTAssertTrue(cancellation.isCancelled)
      executor.record("cancel")
    }
    cancellation.cancel()
    XCTAssertEqual(executor.events, ["cancel"])
  }
}
