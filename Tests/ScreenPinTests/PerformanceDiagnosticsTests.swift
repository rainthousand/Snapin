import AppKit
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

final class PerformanceDiagnosticsTests: XCTestCase {
  func testLedgerCapacityKeepsOnlyNewestSamples() {
    let ledger = PerformanceLedger(capacity: 3)
    for value in 0..<6 { ledger.record(.capture, milliseconds: Double(value)) }
    XCTAssertEqual(ledger.snapshot().map(\.milliseconds), [3, 4, 5])
    let minimum = PerformanceLedger(capacity: -1)
    minimum.record(.copy, milliseconds: 1)
    minimum.record(.copy, milliseconds: 2)
    XCTAssertEqual(minimum.snapshot().map(\.milliseconds), [2])
  }

  func testLedgerRejectsInvalidNumbersAndClockUnderflow() {
    let ledger = PerformanceLedger()
    for value in [Double.nan, .infinity, -.infinity, -1, 600_001] {
      ledger.record(.ocr, milliseconds: value)
    }
    ledger.record(.ocr, startedAt: 2, now: 1)
    XCTAssertTrue(ledger.snapshot().isEmpty)
    ledger.record(.ocr, startedAt: 1_000, now: 2_001_000)
    XCTAssertEqual(ledger.snapshot().first?.milliseconds, 2)
  }

  func testLedgerIsThreadSafeAndHasHardCapacityLimit() {
    let ledger = PerformanceLedger(capacity: 10_000)
    DispatchQueue.concurrentPerform(iterations: 3_000) { index in
      ledger.record(.mcp, milliseconds: Double(index))
      _ = ledger.snapshot()
    }
    XCTAssertEqual(ledger.snapshot().count, 1_000)
    XCTAssertTrue(ledger.snapshot().allSatisfy { $0.operation == .mcp })
  }

  func testSuccessPercentilesIgnoreFailuresAndReportTheirCountSeparately() throws {
    let ledger = PerformanceLedger()
    for value in 1...20 { ledger.record(.capture, milliseconds: Double(value)) }
    ledger.record(.capture, milliseconds: 300_000, outcome: .timeout)
    ledger.record(.capture, milliseconds: 200_000, outcome: .failure)
    let summary = try XCTUnwrap(PerformanceLedger.summaries(ledger.snapshot())
      .first { $0.operation == .capture })
    XCTAssertEqual(summary.count, 22)
    XCTAssertEqual(summary.successfulCount, 20)
    XCTAssertEqual(summary.p50Milliseconds, 10)
    XCTAssertEqual(summary.p95Milliseconds, 19)
    XCTAssertEqual(summary.slowCount, 0)
    let empty = try XCTUnwrap(PerformanceLedger.summaries([]).first)
    XCTAssertNil(empty.p95Milliseconds)
  }

  func testMCPHumanWaitsAreNotCountedAsMachineLatency() {
    XCTAssertFalse(AgentDiagnosticTiming.shouldMeasure(.capture(.init(target: .userSelection, purpose: "test"))))
    XCTAssertFalse(AgentDiagnosticTiming.shouldMeasure(.capture(.init(target: .userScrolling, purpose: "test"))))
    XCTAssertFalse(AgentDiagnosticTiming.shouldMeasure(.deliverCapture(.init(captureID: "id", action: .export))))
    XCTAssertTrue(AgentDiagnosticTiming.shouldMeasure(.capture(.init(target: .frontmostWindow, purpose: "test"))))
    XCTAssertTrue(AgentDiagnosticTiming.shouldMeasure(.deliverCapture(.init(captureID: "id", action: .copy))))
  }

  func testMCPOutcomeUsesOnlyFixedStructuredCodes() {
    for (code, expected) in [(AgentErrorCode.permissionRequired, DiagnosticOutcome.permissionRequired),
      (.busy, .busy), (.cancelled, .cancelled), (.internalError, .failure)] {
      let response = AgentIPCResponse(id: "test", error: .init(code: code, message: "Never export me"))
      XCTAssertEqual(AgentDiagnosticTiming.outcome(response), expected)
      XCTAssertEqual(AgentDiagnosticTiming.code(response)?.rawValue, code.rawValue)
    }
    XCTAssertEqual(AgentDiagnosticTiming.outcome(.init(id: "test", error: .init(code: .unavailable,
      message: "not examined", details: ["reason": .string("operation_timeout")]))), .timeout)
    XCTAssertEqual(AgentDiagnosticTiming.outcome(.init(id: "test", error: .init(code: .unavailable,
      message: "operation_timeout"))), .failure, "Never parse raw messages for a result code")
  }

  func testDiagnosticCodeCannotEncodeFreeFormErrorPayloads() throws {
    let ledger = PerformanceLedger()
    ledger.record(.mcp, milliseconds: 25, outcome: .failure, code: .targetNotFound)
    let encoded = String(decoding: try JSONEncoder().encode(ledger.snapshot()), as: UTF8.self)
    XCTAssertTrue(encoded.contains("TARGET_NOT_FOUND"))
    XCTAssertNil(DiagnosticCode(rawValue: "SECRET CREDENTIAL OR RAW ERROR"))
    let response = AgentIPCResponse(id: "private-id", error: .init(code: .unavailable,
      message: "SECRET SCREEN CONTENT", details: ["reason": .string("operation_timeout")]))
    XCTAssertEqual(AgentDiagnosticTiming.code(response), .operationTimeout)
    let locked = AgentIPCResponse(id: "private-id", error: .init(code: .unavailable,
      message: "not exported", details: ["reason": .string("screen_session_locked")]))
    XCTAssertEqual(AgentDiagnosticTiming.code(locked), .screenSessionLocked)
    XCTAssertFalse(encoded.contains("SECRET"))
  }

  @MainActor
  func testOCRFailureExportsFixedCodeWithoutRecognitionDetails() async throws {
    for (result, expected) in [(Result<String, OCRFailure>.success("  "), DiagnosticCode.ocrEmpty),
      (.failure(.recognition("SECRET OCR OR FRAMEWORK ERROR")), .ocrRecognitionFailed)] {
      let ledger = PerformanceLedger()
      let service = FakeOCR()
      let coordinator = OCRCoordinator(service: service, performance: ledger)
      coordinator.start(try fixtureImage())
      service.callbacks[0](result)
      try await settle { ledger.snapshot().count == 1 }
      XCTAssertEqual(ledger.snapshot().first?.code, expected)
      let output = String(decoding: try JSONEncoder().encode(ledger.snapshot()), as: UTF8.self)
      XCTAssertFalse(output.contains("SECRET"))
    }
  }

  @MainActor
  func testOCRCancellationAndLateDuplicateCallbacksRecordExactlyOnce() async throws {
    let ledger = PerformanceLedger()
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service, performance: ledger)
    coordinator.start(try fixtureImage())
    coordinator.cancel()
    coordinator.cancel()
    service.callbacks[0](.success("late"))
    service.callbacks[0](.success("late duplicate"))
    await Task.yield()
    await Task.yield()
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.cancelled])
  }

  @MainActor
  func testOCRSupersessionSeparatesOldCancelledAndNewSuccess() async throws {
    let ledger = PerformanceLedger()
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service, performance: ledger)
    let image = try fixtureImage()
    coordinator.start(image)
    coordinator.start(image)
    service.callbacks[0](.success("stale"))
    service.callbacks[1](.success("current"))
    try await settle { ledger.snapshot().count == 2 }
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.cancelled, .success])
  }

  @MainActor
  func testOCRReentrantCancelDuringRecognizingRecordsOnce() throws {
    let ledger = PerformanceLedger()
    let coordinator = OCRCoordinator(service: FakeOCR(), performance: ledger)
    coordinator.onChange = { [weak coordinator] state in
      if state == .recognizing { coordinator?.cancel() }
    }
    coordinator.start(try fixtureImage())
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.cancelled])
  }

  @MainActor
  func testOCRTimeoutAndLateSuccessRecordOnlyTimeout() async throws {
    let ledger = PerformanceLedger()
    let service = FakeOCR()
    let coordinator = OCRCoordinator(service: service, timeoutNanoseconds: 20_000_000,
      performance: ledger)
    coordinator.start(try fixtureImage())
    try await settle { ledger.snapshot().count == 1 }
    service.callbacks[0](.success("late"))
    await Task.yield()
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.timeout])
  }

  @MainActor
  func testCaptureFailureRecordsOneFixedOutcomeWithoutOpeningSelection() async throws {
    let ledger = PerformanceLedger()
    let controller = CaptureController(captureOperation: { _ in [] },
      hasPermission: { true }, reportError: { _ in }, preparationDelay: .zero, performance: ledger)
    controller.begin(.capture)
    try await settle { !controller.hasCaptureTask }
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.failure])
    XCTAssertTrue(controller.captureWindows.isEmpty)
  }

  @MainActor
  func testCaptureCancellingIntentionalCountdownDoesNotRecordMachineSlowness() async throws {
    let ledger = PerformanceLedger()
    var calls = 0
    let controller = CaptureController(captureOperation: { _ in calls += 1; return [] },
      hasPermission: { true }, reportError: { _ in }, preparationDelay: .zero, performance: ledger)
    controller.begin(.capture, options: CaptureOptions(delaySeconds: 3))
    await Task.yield()
    controller.cancel()
    try await settle { !controller.hasCaptureTask }
    XCTAssertEqual(calls, 0)
    XCTAssertTrue(ledger.snapshot().isEmpty)
  }

  @MainActor
  private func settle(_ condition: () -> Bool) async throws {
    for _ in 0..<500 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("Diagnostic state did not settle")
  }
}
