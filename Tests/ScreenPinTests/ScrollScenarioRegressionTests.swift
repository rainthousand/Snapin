import AppKit
import XCTest
@testable import ScreenPin

/// Delivered-frame simulations, not a claim of physical Chrome/trackpad or dual-display QA.
final class ScrollScenarioRegressionTests: XCTestCase {
  func testInertialReverseDuplicateAndForwardResumeHaveNoMissingOrRepeatedPixels() async throws {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    for offset in [660, 700, 720, 728, 728, 720, 700, 660, 620, 600, 580, 570,
      570, 580, 600, 630, 670, 710, 740, 780, 820] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertNotEqual(update, .uncertain, "Lost overlap at synthetic trackpad offset \(offset)")
    }
    let image = await session.image()
    let result = try XCTUnwrap(image)
    XCTAssertEqual(result.height, 520)
    XCTAssertEqual(bytes(result), bytes(frame(offset: 600, height: 520)))
  }

  func testTemporaryCaptureDimensionChangeDoesNotPoisonTrustedViewport() async throws {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    _ = await session.consume(frame(offset: 680))
    let rejected = await session.consume(frame(offset: 740, height: 320))
    XCTAssertEqual(rejected, .uncertain)
    // A stream frame during display reconfiguration must not replace the last
    // geometrically trusted reference. Actual topology changes cancel at the UI layer.
    let recovered = await session.consume(frame(offset: 760))
    XCTAssertEqual(recovered, .advanced(height: 460))
    let image = await session.image()
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 600, height: 460)))
  }

  func testLargeUnmatchedJumpCanRecoverWithoutAppendingUnknownGap() async throws {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    _ = await session.consume(frame(offset: 680))
    let unmatched = await session.consume(frame(offset: 1600))
    XCTAssertEqual(unmatched, .uncertain)
    let afterGap = await session.image()
    XCTAssertEqual(afterGap?.height, 380)
    _ = await session.consume(frame(offset: 720))
    _ = await session.consume(frame(offset: 800))
    let image = await session.image()
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 600, height: 500)))
  }

  func testPixelLimitKeepsAlreadyCapturedImageAvailable() async throws {
    let session = LiveScrollSession(maxPixels: 240 * 400)
    _ = await session.consume(frame(offset: 600))
    _ = await session.consume(frame(offset: 680))
    let limited = await session.consume(frame(offset: 740))
    XCTAssertEqual(limited, .limit)
    let image = await session.image()
    XCTAssertEqual(image?.height, 380)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 600, height: 380)))
  }

  func testMixedScaleDisplayOriginAndResolutionChangesInvalidateTopology() throws {
    let laptop = DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
    let external = DisplayGeometry(id: 2, frame: CGRect(x: -1920, y: 40, width: 1920, height: 1080), scale: 1)
    XCTAssertNoThrow(try DesktopGeometry.validateUnchanged([laptop, external], [external, laptop]))
    for replacement in [
      DisplayGeometry(id: 2, frame: external.frame, scale: 2),
      DisplayGeometry(id: 2, frame: external.frame.offsetBy(dx: 0, dy: 20), scale: 1),
      DisplayGeometry(id: 2, frame: CGRect(x: -2560, y: 40, width: 2560, height: 1440), scale: 1),
    ] {
      XCTAssertThrowsError(try DesktopGeometry.validateUnchanged([laptop, external], [laptop, replacement]))
    }
  }

  @MainActor
  func testExplicitNewOCRAfterWakeRejectsPreSleepResultAndCompletesOnlyNewRequest() async throws {
    let engine = FakeOCR()
    let coordinator = OCRCoordinator(service: engine)
    let image = frame(offset: 600)
    var delivered: [String] = []
    coordinator.onSuccess = { delivered.append($0) }
    coordinator.start(image)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    for _ in 0..<100 where coordinator.state == .recognizing {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertEqual(coordinator.state, .cancelled)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(10))
    XCTAssertEqual(engine.callbacks.count, 1, "Wake must not automatically capture or recognize")
    coordinator.start(image)
    engine.callbacks[0](.success("stale pre-sleep text"))
    engine.callbacks[1](.success("new explicit request"))
    for _ in 0..<100 where coordinator.state == .recognizing {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertEqual(delivered, ["new explicit request"])
    XCTAssertTrue(engine.tokens[0].wasCancelled)
  }

  private func frame(offset: Int, height: Int = 300) -> CGImage {
    let width = 240
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        var value = UInt64(y + offset + 1) &* 0x9E3779B185EBCA87
          ^ UInt64(x + 1) &* 0xC2B2AE3D27D4EB4F
        value ^= value >> 29; value &*= 0x165667B19E3779F9; value ^= value >> 32
        for channel in 0..<3 { data[(y * width + x) * 4 + channel] = UInt8(truncatingIfNeeded: value >> (channel * 8)) }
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
