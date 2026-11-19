import CoreGraphics
import XCTest
@testable import ScreenPin

final class LiveScrollTests: XCTestCase {
  func testContinuousTrackingAndReverseDoNotDuplicateRows() async throws {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 0))
    for offset in [23, 57, 100, 64, 31, 70, 120, 175, 230] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertNotEqual(update, .uncertain, "offset \(offset)")
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 530)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 0, height: 530)))
  }

  func testStationarySidebarsDoNotDefeatScrollingCenter() async throws {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 0, sidebar: true))
    for offset in [15, 39, 74, 110, 160] {
      let update = await session.consume(frame(offset: offset, sidebar: true))
      guard case .advanced = update else { return XCTFail("Center must track: \(update)") }
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 460)
  }

  func testGapDoesNotInventPixelsAndCanRecover() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 0))
    let gap = await session.consume(frame(offset: 900))
    XCTAssertEqual(gap, .uncertain)
    let before = await session.image()
    XCTAssertEqual(before?.height, 300)
    _ = await session.consume(frame(offset: 60))
    let after = await session.image()
    XCTAssertEqual(after?.height, 360)
  }

  func testPreviewIsSmallButExportIsFullResolution() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 0))
    _ = await session.consume(frame(offset: 70))
    let preview = await session.image(previewWidth: 60)
    let full = await session.image()
    XCTAssertEqual(preview?.width, 60)
    XCTAssertEqual(full?.width, 240)
    XCTAssertEqual(full?.height, 370)
  }

  private func frame(offset: Int, height: Int = 300, sidebar: Bool = false) -> CGImage {
    let width = 240
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        let row = sidebar && (x < 80 || x > 160) ? y : y + offset
        // Deterministic nonperiodic texture, including across a viewport gap.
        var value = UInt64(row + 1) &* 0x9E3779B185EBCA87 ^ UInt64(x + 1) &* 0xC2B2AE3D27D4EB4F
        value ^= value >> 29; value &*= 0x165667B19E3779F9; value ^= value >> 32
        for c in 0..<3 { data[(y * width + x) * 4 + c] = UInt8(truncatingIfNeeded: value >> (c * 8)) }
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
