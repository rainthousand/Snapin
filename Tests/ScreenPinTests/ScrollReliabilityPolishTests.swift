import CoreGraphics
import XCTest
@testable import ScreenPin

final class ScrollReliabilityPolishTests: XCTestCase {
  func testFastReturnIntoMiddleOfLongCaptureRecoversWithoutDiscardingRows() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    for offset in stride(from: 720, through: 2400, by: 120) {
      _ = await session.consume(frame(offset: offset))
    }
    // Neither the original viewport nor the furthest viewport overlaps this
    // return. A distributed intermediate anchor must recover its known location.
    let recovered = await session.consume(frame(offset: 1320))
    XCTAssertEqual(recovered, .reviewing)
    for offset in stride(from: 1440, through: 2520, by: 120) {
      let update = await session.consume(frame(offset: offset))
      XCTAssertNotEqual(update, .uncertain)
    }
    let output = await session.image()
    XCTAssertEqual(output?.height, 2220)
    XCTAssertEqual(output.map(bytes), bytes(frame(offset: 600, height: 2220)))
  }

  func testAnchorBudgetPreservesBaselineExtremesAndIntermediateCoverage() {
    let positions = [0.0, -600] + stride(from: 100.0, through: 3000.0, by: 100).map { $0 }
    let retained = ScrollRecoveryAnchorPolicy.retainedIndices(positions: positions)
    XCTAssertLessThanOrEqual(retained.count, 12)
    let values = retained.map { positions[$0] }
    XCTAssertEqual(values.first, 0)
    XCTAssertTrue(values.contains(-600))
    XCTAssertTrue(values.contains(3000))
    XCTAssertTrue(values.contains(where: { $0 >= 1200 && $0 <= 1800 }))
    XCTAssertEqual(Set(values).count, values.count)
  }

  func testAnchorBudgetIgnoresInvalidAndNearlyDuplicatePositions() {
    let positions = [0.0, .nan, .infinity, 0.1, 100, 100.1, 200]
    let values = ScrollRecoveryAnchorPolicy.retainedIndices(positions: positions).map { positions[$0] }
    XCTAssertEqual(values.count, 3)
    XCTAssertTrue(values.allSatisfy(\.isFinite))
    XCTAssertTrue(ScrollRecoveryAnchorPolicy.retainedIndices(positions: positions, maximumCount: 0).isEmpty)
  }

  func testShortReversalDoesNotFlashTrackingFailure() {
    var feedback = ScrollTrackingFeedback()
    for index in 0..<12 {
      XCTAssertFalse(feedback.observe(.uncertain, at: Double(index) * 0.05))
    }
    XCTAssertFalse(feedback.observe(.reviewing, at: 0.7))
    XCTAssertFalse(feedback.observe(.uncertain, at: 3))
  }

  func testSustainedTrackingLossExplainsThenAutomaticallyClearsOnRecovery() {
    var feedback = ScrollTrackingFeedback()
    for index in 0..<7 {
      XCTAssertFalse(feedback.observe(.uncertain, at: Double(index) * 0.2))
    }
    XCTAssertTrue(feedback.observe(.uncertain, at: 1.5))
    XCTAssertFalse(feedback.observe(.advanced(height: 700), at: 1.6))
    XCTAssertFalse(feedback.observe(.tracking, at: 10))
  }

  func testStoppingBeforeLateStartDropsFramesAndCannotRestart() {
    let lifetime = ScrollStreamLifetime()
    XCTAssertFalse(lifetime.acceptsFrames)
    XCTAssertTrue(lifetime.begin())
    XCTAssertTrue(lifetime.acceptsFrames)
    XCTAssertTrue(lifetime.requestStop())
    XCTAssertTrue(lifetime.mustStopLateStart)
    XCTAssertFalse(lifetime.acceptsFrames)
    XCTAssertFalse(lifetime.requestStop())
    XCTAssertFalse(lifetime.begin())
  }

  func testCancelledBeforeStartupNeverAcceptsFrames() {
    let lifetime = ScrollStreamLifetime()
    XCTAssertTrue(lifetime.requestStop())
    XCTAssertFalse(lifetime.begin())
    XCTAssertFalse(lifetime.acceptsFrames)
  }

  func testNativeLeaseStaysHeldForRunningStreamAndFailedStop() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    XCTAssertTrue(resource.beginStart())
    resource.startCompleted(succeeded: true)
    XCTAssertThrowsError(try limiter.acquire(), "Startup callback must not release a running stream")
    resource.stopCompleted(succeeded: false, issuedAfterStart: true)
    XCTAssertThrowsError(try limiter.acquire(), "Failed stop must not pretend the stream ended")
    resource.stopCompleted(succeeded: true, issuedAfterStart: true)
    let next = try limiter.acquire()
    next.release()
  }

  func testEarlyStopCannotReleaseLeaseBeforeLateSuccessfulStartStopsAgain() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    XCTAssertTrue(resource.beginStart())
    let earlyStop = resource.stopIsAfterStart
    XCTAssertFalse(earlyStop)
    resource.stopCompleted(succeeded: true, issuedAfterStart: earlyStop)
    resource.startCompleted(succeeded: true)
    XCTAssertThrowsError(try limiter.acquire())
    resource.stopCompleted(succeeded: true, issuedAfterStart: resource.stopIsAfterStart)
    let next = try limiter.acquire()
    next.release()
  }

  func testExplicitStartupFailureReturnsSlotButTimeoutAloneDoesNot() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    XCTAssertTrue(resource.beginStart())
    resource.abandonIfNotStarted() // Models cancellation/timeout after native request started.
    XCTAssertThrowsError(try limiter.acquire())
    resource.startCompleted(succeeded: false)
    let next = try limiter.acquire()
    next.release()
  }

  func testCancellationBeforeNativeRequestReturnsSlotAndPreventsLateStartup() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    resource.abandonIfNotStarted()
    XCTAssertFalse(resource.beginStart())
    let next = try limiter.acquire()
    next.release()
  }

  func testDelegateTerminationReturnsRunningSlotEvenWhenSubsequentStopFails() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    let lifetime = ScrollStreamLifetime()
    XCTAssertTrue(lifetime.begin())
    lifetime.attachNativeSession(resource)
    XCTAssertTrue(resource.beginStart())
    resource.startCompleted(succeeded: true)
    lifetime.nativeStreamStopped()
    XCTAssertFalse(lifetime.acceptsFrames)
    resource.stopCompleted(succeeded: false, issuedAfterStart: true)
    let next = try limiter.acquire()
    next.release()
  }

  func testDelegateTerminationDuringPendingStartWaitsForLateStartToStopAgain() throws {
    let limiter = CaptureFrameworkLimiter(maximumOutstanding: 1)
    let resource = ScrollNativeSessionLease(try limiter.acquire())
    let lifetime = ScrollStreamLifetime()
    XCTAssertTrue(lifetime.begin())
    lifetime.attachNativeSession(resource)
    XCTAssertTrue(resource.beginStart())
    lifetime.nativeStreamStopped()
    XCTAssertTrue(lifetime.mustStopLateStart)
    XCTAssertThrowsError(try limiter.acquire())
    resource.startCompleted(succeeded: true)
    XCTAssertThrowsError(try limiter.acquire())
    resource.stopCompleted(succeeded: true, issuedAfterStart: true)
    let next = try limiter.acquire()
    next.release()
  }

  private func frame(offset: Int, height: Int = 300) -> CGImage {
    let width = 240
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        var value = UInt64(y + offset + 1) &* 0x9E3779B185EBCA87
          ^ UInt64(x + 1) &* 0xC2B2AE3D27D4EB4F
        value ^= value >> 29
        value &*= 0x165667B19E3779F9
        value ^= value >> 32
        for channel in 0..<3 {
          data[(y * width + x) * 4 + channel] = UInt8(truncatingIfNeeded: value >> (channel * 8))
        }
      }
    }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil,
      shouldInterpolate: false, intent: .defaultIntent)!
  }
  private func bytes(_ image: CGImage) -> Data {
    let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: context.data!, count: image.width * image.height * 4)
  }
}
