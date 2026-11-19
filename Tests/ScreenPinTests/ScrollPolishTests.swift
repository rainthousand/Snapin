import CoreGraphics
import XCTest

@testable import ScreenPin

final class ScrollPolishTests: XCTestCase {
  func testAutomaticFixedEdgesKeepHeaderOnceAndFooterAtEnd() async {
    let session = AutomaticScrollSession()
    _ = await session.seed(frame(offset: 0))
    var output: CGImage?
    for offset in [100, 200] {
      guard case .appended(let result, _, _) = await session.observe(frame(offset: offset)) else {
        return XCTFail("Fixed edge bands must not block body scrolling")
      }
      output = result
    }
    let expected = image([UInt8](repeating: 255, count: 60 * 12 * 4)
      + bytes(content(offset: 0, height: 400))
      + [UInt8](repeating: 90, count: 60 * 18 * 4), height: 430)
    XCTAssertEqual(output.map(bytes), bytes(expected))
    guard case .appended(let undone, _, _) = await session.undo() else { return XCTFail("Undo") }
    XCTAssertEqual(undone.height, 330)
  }

  func testFixedHeaderAndFooterExcludedAcrossThreeFrames() async {
    let stitcher = ScrollStitcher(config: .init(trimTop: 12, trimBottom: 18))
    var output: CGImage?
    for offset in [0, 100, 200] {
      let outcome = await stitcher.append(frame(offset: offset))
      guard case .appended(let image, let count, let overlap) = outcome else {
        return XCTFail("Fixed chrome must not interfere with scrolling content")
      }
      XCTAssertEqual(count, offset / 100 + 1)
      XCTAssertEqual(overlap, offset == 0 ? 0 : 100)
      output = image
    }
    XCTAssertEqual(output?.height, 400)
    XCTAssertEqual(output.map(bytes), bytes(content(offset: 0, height: 400)))
  }

  func testRepeatingRowsRejectedRatherThanDiscardingUnknownContent() async {
    let stitcher = ScrollStitcher()
    _ = await stitcher.append(content(offset: 0, height: 200, repeating: true))
    let outcome = await stitcher.append(content(offset: 5, height: 200, repeating: true))
    guard case .rejected(.ambiguousOverlap) = outcome else {
      return XCTFail("Ambiguous rows must be rejected")
    }
  }

  func testSmallChangeNotSilentlyClassifiedDuplicate() async {
    let stitcher = ScrollStitcher()
    _ = await stitcher.append(content(offset: 0, height: 200))
    let outcome = await stitcher.append(content(offset: 0, height: 200, changeOnePixel: true))
    if case .duplicate = outcome { XCTFail("Changed content is not an identical frame") }
  }

  private func frame(offset: Int) -> CGImage {
    let body = bytes(content(offset: offset, height: 200))
    let header = [UInt8](repeating: 255, count: 60 * 12 * 4)
    let footer = [UInt8](repeating: 90, count: 60 * 18 * 4)
    return image(header + body + footer, height: 230)
  }

  private func content(
    offset: Int, height: Int, repeating: Bool = false, changeOnePixel: Bool = false
  ) -> CGImage {
    var data = [UInt8](repeating: 255, count: 60 * height * 4)
    for y in 0..<height {
      let row = repeating ? (y + offset) % 20 : y + offset
      for x in 0..<60 {
        for c in 0..<3 {
          data[(y * 60 + x) * 4 + c] = UInt8((row * 73 + x * 31 + row * x * 7 + c * 47) % 251)
        }
      }
    }
    if changeOnePixel { data[(51 * 60 + 7) * 4] = 255 }
    return image(data, height: height)
  }

  private func image(_ data: [UInt8], height: Int) -> CGImage {
    CGImage(
      width: 60, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 240,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil, shouldInterpolate: false,
      intent: .defaultIntent)!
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
