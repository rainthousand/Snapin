import AppKit
import Vision
import XCTest

@testable import ScreenPin

private final class LockedOCREngineResult: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Result<String, OCRFailure>?

  func set(_ result: Result<String, OCRFailure>) {
    lock.lock()
    value = result
    lock.unlock()
  }

  func get() -> Result<String, OCRFailure>? {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}

final class OCREngineLatencyTests: XCTestCase {
  func testPreparationIsBoundedAndUsesCooldown() {
    let gate = OCRPreparationGate(cooldownNanoseconds: 60)
    XCTAssertTrue(gate.schedulePreparation(at: 100))
    XCTAssertFalse(gate.schedulePreparation(at: 101))
    XCTAssertTrue(gate.shouldPerformPreparation())
    gate.finishPreparation(succeeded: true, at: 110)
    XCTAssertFalse(gate.schedulePreparation(at: 169))
    XCTAssertTrue(gate.schedulePreparation(at: 170))
  }

  func testRealRequestTakesPrecedenceOverQueuedPreparation() {
    let gate = OCRPreparationGate(cooldownNanoseconds: 60)
    XCTAssertTrue(gate.schedulePreparation(at: 100))
    gate.requestStarted()
    XCTAssertFalse(gate.shouldPerformPreparation())
    gate.finishPreparation(succeeded: false, at: 101)
    XCTAssertFalse(gate.schedulePreparation(at: 102))
    gate.requestFinished(modelWasUsed: true, at: 120)
    XCTAssertFalse(gate.schedulePreparation(at: 179))
    XCTAssertTrue(gate.schedulePreparation(at: 180))
  }

  func testFailedOrSkippedPreparationCanRetry() {
    let gate = OCRPreparationGate(cooldownNanoseconds: 60)
    XCTAssertTrue(gate.schedulePreparation(at: 100))
    gate.finishPreparation(succeeded: false, at: 110)
    XCTAssertTrue(gate.schedulePreparation(at: 111))
  }

  func testSuccessfulRealRecognitionExtendsPreparationCooldown() {
    let gate = OCRPreparationGate(cooldownNanoseconds: 60)
    gate.requestStarted()
    gate.requestFinished(modelWasUsed: true, at: 100)
    gate.requestStarted()
    gate.requestFinished(modelWasUsed: true, at: 150)
    XCTAssertFalse(gate.schedulePreparation(at: 209))
    XCTAssertTrue(gate.schedulePreparation(at: 210))
  }

  func testCancelledQueuedRequestDoesNotPretendTheModelWasWarmed() {
    let gate = OCRPreparationGate(cooldownNanoseconds: 60)
    gate.requestStarted()
    gate.requestFinished(modelWasUsed: false, at: 100)
    XCTAssertTrue(gate.schedulePreparation(at: 101))
  }

  func testCancellationBeforeInstallPreventsVisionRequests() {
    let cancellation = VisionCancellation()
    cancellation.cancel()
    cancellation.cancel()
    XCTAssertTrue(cancellation.isCancelled)
    XCTAssertFalse(cancellation.install([VNRecognizeTextRequest()]))
  }

  func testCancellationDuringRecognitionPreventsAnotherInstall() {
    let cancellation = VisionCancellation()
    XCTAssertTrue(cancellation.install([VNRecognizeTextRequest()]))
    cancellation.cancel()
    cancellation.releaseRequests()
    XCTAssertTrue(cancellation.isCancelled)
    XCTAssertFalse(cancellation.install([VNDetectBarcodesRequest()]))
  }

  func testPreparationUsesOnlyASmallGeneratedMemoryImage() throws {
    let sample = try XCTUnwrap(VisionOCRService.preparationImage())
    XCTAssertEqual(sample.width, 384)
    XCTAssertEqual(sample.height, 80)
    XCTAssertLessThan(sample.bytesPerRow * sample.height, 256_000)
  }

  @MainActor
  func testAccurateEngineRecognizesTheReportedSixDigitSample() async throws {
    let context = try XCTUnwrap(CGContext(
      data: nil, width: 280, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 280, height: 100))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    ("921878" as NSString).draw(at: CGPoint(x: 20, y: 24), withAttributes: [
      .font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black,
    ])
    NSGraphicsContext.restoreGraphicsState()
    let image = try XCTUnwrap(context.makeImage())
    let completed = expectation(description: "small six-digit screenshot")
    let result = LockedOCREngineResult()
    let operation = VisionOCRService().start(image) { value in
      result.set(value)
      completed.fulfill()
    }
    await fulfillment(of: [completed], timeout: 10)
    XCTAssertEqual(try result.get()?.get(), "921878")
    operation.cancel()
  }
}
