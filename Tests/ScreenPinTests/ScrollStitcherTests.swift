import CoreGraphics
import XCTest

@testable import ScreenPin

final class ScrollStitcherTests: XCTestCase {
  func testDownwardOverlapProducesExactOriginalPixels() async throws {
    let whole = fixture(width: 60, height: 400)
    let stitcher = ScrollStitcher()
    let first = whole.cropping(to: CGRect(x: 0, y: 0, width: 60, height: 240))!
    let second = whole.cropping(to: CGRect(x: 0, y: 160, width: 60, height: 240))!
    _ = await stitcher.append(first)
    guard case .appended(let result, let count, let overlap) = await stitcher.append(second) else {
      return XCTFail("Expected valid overlap")
    }
    XCTAssertEqual(count, 2)
    XCTAssertEqual(overlap, 80)
    XCTAssertEqual(result.height, 400)
    XCTAssertEqual(bytes(result), bytes(whole))
  }
  func testDuplicateAndMismatchDoNotConsumeFrames() async {
    let first = fixture(width: 60, height: 200)
    let stitcher = ScrollStitcher()
    _ = await stitcher.append(first)
    guard case .duplicate = await stitcher.append(first) else {
      return XCTFail("Expected duplicate")
    }
    guard
      case .rejected(.dimensionsChanged) = await stitcher.append(fixture(width: 61, height: 200))
    else { return XCTFail("Expected size rejection") }
    guard
      case .rejected(.noOverlap) = await stitcher.append(fixture(width: 60, height: 200, seed: 99))
    else { return XCTFail("Expected mismatch rejection") }
  }
  func testExplicitFixedAreaCropAndResourceLimits() async {
    let stitcher = ScrollStitcher(config: .init(trimTop: 10, trimBottom: 20, maxFrames: 1))
    guard case .appended(let result, _, _) = await stitcher.append(fixture(width: 60, height: 200))
    else { return XCTFail() }
    XCTAssertEqual(result.height, 170)
    guard
      case .rejected(.limitReached) = await stitcher.append(
        fixture(width: 60, height: 200, seed: 55))
    else { return XCTFail() }
    let small = ScrollStitcher(config: .init(maxPixels: 10))
    guard case .rejected = await small.append(fixture(width: 60, height: 200)) else {
      return XCTFail()
    }
    let overflow = ScrollStitcher(config: .init(trimTop: Int.max, trimBottom: Int.max))
    guard case .rejected(.invalidCrop) = await overflow.append(fixture(width: 60, height: 200)) else {
      return XCTFail("Untrusted crop values must not overflow")
    }
  }
  private func fixture(width: Int, height: Int, seed: Int = 0) -> CGImage {
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        for c in 0..<3 {
          data[(y * width + x) * 4 + c] = UInt8((y * 73 + x * 31 + y * x * 7 + c * 47 + seed) % 251)
        }
      }
    }
    let provider = CGDataProvider(data: Data(data) as CFData)!
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
  }
  private func bytes(_ image: CGImage) -> [UInt8] {
    let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
      bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Array(
      UnsafeBufferPointer(
        start: context.data!.assumingMemoryBound(to: UInt8.self),
        count: image.width * image.height * 4))
  }
}
