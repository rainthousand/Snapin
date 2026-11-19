import CoreGraphics
import XCTest
@testable import ScreenPin

final class ScrollReverseTests: XCTestCase {
  func testFastFlickAcrossOldFrontierJoinsUniqueSixtyRowBandOnlyOnce() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    for offset in [680, 760, 840] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertEqual(update, .advanced(height: 300 + offset - 600))
    }
    let beforeReview = await session.image()
    for offset in [760, 680] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertEqual(update, .reviewing)
      let duringReview = await session.image()
      XCTAssertEqual(duringReview.map(bytes), beforeReview.map(bytes))
      let previewPosition = await session.reviewedFraction
      XCTAssertEqual(previewPosition, Double(offset - 600) / 240, accuracy: 0.01)
    }
    // Below the old minimum (75 rows). The returned frame has no overlap
    // with the last reviewed viewport and only 60 rows with the saved end.
    for offset in [1080, 1110] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertEqual(update, .advanced(height: 300 + offset - 600))
    }
    let result = await session.image()
    XCTAssertEqual(result.map(bytes), bytes(frame(offset: 600, height: 810)))
  }

  func testRepeatedBannerAtNarrowFrontierCannotBridgeUnseenContent() throws {
    let ordinary = try XCTUnwrap(ScrollMotionMatcher.Plane(frame(offset: 600)))
    let advanced = try XCTUnwrap(ScrollMotionMatcher.Plane(frame(offset: 840)))
    XCTAssertEqual(ScrollMotionMatcher.narrowFrontierAdvance(from: ordinary, to: advanced), 240)
    // The same 60-row banner elsewhere in either viewport makes the seam
    // ambiguous even though its pixels match the opposite viewport exactly.
    let oldRepeat = try XCTUnwrap(ScrollMotionMatcher.Plane(frame(offset: 600,
      remap: { (660..<720).contains($0) ? $0 + 180 : $0 })))
    let newRepeat = try XCTUnwrap(ScrollMotionMatcher.Plane(frame(offset: 840,
      remap: { (1020..<1080).contains($0) ? $0 - 180 : $0 })))
    XCTAssertNil(ScrollMotionMatcher.narrowFrontierAdvance(from: oldRepeat, to: advanced))
    XCTAssertNil(ScrollMotionMatcher.narrowFrontierAdvance(from: ordinary, to: newRepeat))
    let gap = try XCTUnwrap(ScrollMotionMatcher.Plane(frame(offset: 1000)))
    XCTAssertNil(ScrollMotionMatcher.narrowFrontierAdvance(from: ordinary, to: gap))
  }

  func testScrollingAboveStartThenDownContinuouslyResumesWithoutDuplicatingRows() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 1000))
    for offset in [940, 880, 820, 760, 700, 640, 580, 520,
      580, 640, 700, 760, 820, 880, 940, 1000, 1060, 1120, 1180] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertNotEqual(update, .uncertain, "Lost continuous reverse tracking at \(offset)")
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 480)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 1000, height: 480)))
  }

  func testFastDownwardReturnFromAboveStartRelocalizesAgainstCapturedFrontier() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    for offset in [540, 480, 420, 360] {
      _ = await session.consume(frame(offset: offset))
    }

    // The trackpad may reverse between delivered frames. This viewport no longer
    // overlaps the last upward frame, but overlaps 240 known rows in the initial
    // captured viewport. It is therefore safe to resume without inventing a gap.
    for offset in [660, 700, 740, 800] {
      let update = await session.consume(frame(offset: offset))
      guard case .advanced = update else {
        return XCTFail("Must resume from captured frontier at \(offset): \(update)")
      }
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 500)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 600, height: 500)))
  }

  func testFastReturnToEarlierCapturedContentRecoversBeforeReachingLatestViewport() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600))
    for offset in [700, 800, 900, 1000, 1100, 1200] {
      _ = await session.consume(frame(offset: offset))
    }
    // All these rows are already known. A fast upward return must relocate the
    // viewport instead of holding on to the distant 1200 reference forever.
    for offset in [600, 660, 720, 780, 840, 900, 960, 1020, 1080, 1140, 1200,
      1260, 1320, 1400] {
      let update = await session.consume(frame(offset: offset))
      XCTAssertNotEqual(update, .uncertain, "Must relocate known content at \(offset)")
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 1100)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 600, height: 1100)))
  }

  func testFastReverseRecoveryKeepsFixedHeaderAndFooterOnlyOnce() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 1000, chrome: true))
    for offset in [940, 880, 820, 760, 700, 640, 580, 520] {
      _ = await session.consume(frame(offset: offset, chrome: true))
    }
    for offset in [1060, 1120, 1180] {
      let update = await session.consume(frame(offset: offset, chrome: true))
      guard case .advanced = update else {
        return XCTFail("Fixed chrome must not prevent reverse recovery at \(offset): \(update)")
      }
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 480)
    XCTAssertEqual(image.map(bytes), bytes(frame(offset: 1000, height: 480, chrome: true)))
  }

  func testFastReversalWithStationarySidebarsDoesNotMistakeSidebarForLocation() async {
    let session = LiveScrollSession()
    _ = await session.consume(frame(offset: 600, sidebar: true))
    for offset in [540, 480, 420, 360, 660, 700, 740, 800] {
      _ = await session.consume(frame(offset: offset, sidebar: true))
    }
    let image = await session.image()
    XCTAssertEqual(image?.height, 500)
    // Sidebars are fixed in viewport coordinates, so check the scrolling article.
    let content = image?.cropping(to: CGRect(x: 82, y: 0, width: 76, height: 500))
    let expected = frame(offset: 600, height: 500).cropping(to:
      CGRect(x: 82, y: 0, width: 76, height: 500))!
    XCTAssertEqual(content.map(bytes), bytes(expected))
  }

  private func frame(offset: Int, height: Int = 300, chrome: Bool = false,
    sidebar: Bool = false, remap: (Int) -> Int = { $0 }) -> CGImage {
    let width = 240
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        let isChrome = chrome && (y < 20 || y >= height - 20)
        let row = sidebar && (x < 80 || x > 160) ? y : remap(y + offset)
        var value = UInt64(row + 1) &* 0x9E3779B185EBCA87
          ^ UInt64(x + 1) &* 0xC2B2AE3D27D4EB4F
        value ^= value >> 29
        value &*= 0x165667B19E3779F9
        value ^= value >> 32
        for channel in 0..<3 {
          data[(y * width + x) * 4 + channel] = isChrome
            ? UInt8(y < 20 ? 44 : 188)
            : UInt8(truncatingIfNeeded: value >> (channel * 8))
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
      bitsPerComponent: 8, bytesPerRow: image.width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: context.data!, count: image.width * image.height * 4)
  }
}
