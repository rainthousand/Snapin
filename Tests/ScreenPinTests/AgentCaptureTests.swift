import CoreGraphics
import XCTest
@testable import ScreenPin

final class AgentCaptureTests: XCTestCase {
  func testQuartzWindowFrameConvertsToGlobalAppKitCoordinatesAcrossDisplays() async {
    await MainActor.run {
      let converted = AgentCapture.appKitFrame(
        CGRect(x: -1440, y: 120, width: 900, height: 640), primaryTop: 1080)
      XCTAssertEqual(converted, CGRect(x: -1440, y: 320, width: 900, height: 640))
    }
  }

  func testTargetGeometryBindingRejectsMeaningfulMovement() async {
    await MainActor.run {
      let original = CGRect(x: 10, y: 20, width: 800, height: 600)
      XCTAssertTrue(AgentCapture.approximatelyEqual(
        original, CGRect(x: 10.4, y: 19.7, width: 800.2, height: 600)))
      XCTAssertFalse(AgentCapture.approximatelyEqual(
        original, CGRect(x: 12, y: 20, width: 800, height: 600)))
    }
  }

  func testAgentImageProcessorDownscalesAndReturnsBoundedPNG() throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(data: nil, width: 1200, height: 600, bitsPerComponent: 8,
      bytesPerRow: 0, space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
    let output = try AgentImageProcessor.process(context.makeImage()!, maximumDimension: 600,
      includeOCR: false)
    XCTAssertEqual(output.image.width, 600)
    XCTAssertEqual(output.image.height, 300)
    XCTAssertLessThan(output.png.count, AgentArtifactStore.defaultMaximumEncodedBytes)
    XCTAssertEqual(output.sha256.count, 64)
    XCTAssertNil(output.ocr)
  }

  func testAgentImageProcessorRejectsUnsafeRequestedDimensions() throws {
    let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    XCTAssertThrowsError(try AgentImageProcessor.process(context.makeImage()!,
      maximumDimension: 16_384, includeOCR: false))
  }
}
