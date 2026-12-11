import VisionKit
import XCTest
@testable import ScreenPin

@MainActor
final class PinTextPrewarmTests: XCTestCase {
  func testSchedulesOnlyOnceAndSkipsWhenUserHasAlreadyRequestedRecognition() async throws {
    let prepared = expectation(description: "Prepared once")
    let prewarm = PinTextPrewarm { prepared.fulfill() }
    let job = try XCTUnwrap(prewarm.schedule(after: .zero))
    XCTAssertNil(prewarm.schedule(after: .zero))
    await job.value
    await fulfillment(of: [prepared], timeout: 1)
    XCTAssertNil(prewarm.schedule(after: .zero))

    let alreadyUsed = PinTextPrewarm { XCTFail("Real recognition already loaded the model") }
    alreadyUsed.prioritizeUserRequest()
    XCTAssertNil(alreadyUsed.schedule(after: .zero))
  }

  func testRealRequestCancelsPendingAndInFlightPreparation() async throws {
    let delayed = PinTextPrewarm { XCTFail("Delayed preparation should be skipped") }
    let pending = try XCTUnwrap(delayed.schedule(after: .seconds(30)))
    delayed.prioritizeUserRequest()
    await pending.value

    let began = expectation(description: "Preparation has started")
    let stopped = expectation(description: "Real request cancels preparation")
    let active = PinTextPrewarm {
      began.fulfill()
      do { try await Task.sleep(for: .seconds(30)) }
      catch { stopped.fulfill() }
    }
    let running = try XCTUnwrap(active.schedule(after: .zero))
    await fulfillment(of: [began], timeout: 2)
    active.prioritizeUserRequest()
    await fulfillment(of: [stopped], timeout: 2)
    await running.value
  }

  func testSyntheticWarmupAndUserRecognitionUseLiveText() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    let sample = try XCTUnwrap(VisionOCRService.preparationImage())
    let preparation = try XCTUnwrap(PinTextPrewarm().schedule(after: .zero))
    await preparation.value
    let result = try await PinTextPrewarm.recognize(sample)
    XCTAssertTrue(result.hasResults(for: .text))
    XCTAssertTrue(result.transcript.contains("0123456789"))
  }
}
