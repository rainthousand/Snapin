import AppKit
import XCTest
@testable import ScreenPin

final class ScrollWebPageTests: XCTestCase {
  @MainActor
  func testInertiaThenStationaryBottomDoesNotDuplicateFixedChromeOrRows() async throws {
    // Synthetic browser fixture: descending deltas represent trackpad inertia, then
    // unchanged frames at the bottom. This is not a Chrome hardware acceptance test.
    let page = try XCTUnwrap(makePage())
    let session = LiveScrollSession()
    _ = await session.consume(viewport(page, offset: 0, chrome: true))
    for offset in [70.0, 125, 165, 193, 210, 220, 225, 228, 230] {
      let update = await session.consume(viewport(page, offset: offset, chrome: true))
      guard case .advanced = update else { return XCTFail("Inertia at \(offset): \(update)") }
    }
    let captured = await session.image()
    let before = try XCTUnwrap(captured)
    XCTAssertEqual(before.height, 830, accuracy: 4)
    for _ in 0..<15 {
      let update = await session.consume(viewport(page, offset: 230, chrome: true))
      XCTAssertEqual(update, .tracking)
    }
    let after = await session.image()
    XCTAssertEqual(after?.height, before.height)
  }
  @MainActor
  func testLiveRepeatedLabelsNeverJumpToAnotherRow() async throws {
    let page = try XCTUnwrap(makePage())
    let session = LiveScrollSession()
    _ = await session.consume(viewport(page, offset: 0))
    for step in 1...160 {
      _ = await session.consume(viewport(page, offset: Double(step * 3)))
      let result = await session.image(previewWidth: 800)
      XCTAssertEqual(try XCTUnwrap(result).height, 600 + step * 3, accuracy: 4,
        "Repeated text must not produce an extra row at step \(step)")
    }
  }
  @MainActor
  func testLiveTrackerOnFractionalBrowserText() async throws {
    let page = try XCTUnwrap(makePage())
    let session = LiveScrollSession()
    _ = await session.consume(viewport(page, offset: 0, chrome: true))
    for offset in [23.5, 57.25, 101.75, 149.5, 208.25] {
      let update = await session.consume(viewport(page, offset: offset, chrome: true))
      guard case .advanced = update else { return XCTFail("Live text: \(offset) \(update)") }
    }
    let result = await session.image()
    XCTAssertEqual(try XCTUnwrap(result).height, 808, accuracy: 4)
  }

  @MainActor
  func testLiveTrackerOnStationaryWallpaper() async throws {
    let page = try XCTUnwrap(makePage())
    let session = LiveScrollSession()
    _ = await session.consume(viewport(page, offset: 0, chrome: true, wallpaper: true))
    for offset in [24.0, 58.0, 102.0, 150.0, 208.0] {
      let update = await session.consume(viewport(page, offset: offset, chrome: true, wallpaper: true))
      guard case .advanced = update else { return XCTFail("Live wallpaper: \(offset) \(update)") }
    }
    let result = await session.image()
    XCTAssertEqual(try XCTUnwrap(result).height, 808, accuracy: 4)
  }
  @MainActor
  func testMovingTextOverStationaryWallpaper() async throws {
    let page = try XCTUnwrap(makePage())
    let session = AutomaticScrollSession()
    _ = await session.seed(viewport(page, offset: 0, chrome: true, wallpaper: true))
    for offset in [24.0, 58.0, 102.0, 150.0, 208.0] {
      guard case .appended(let image, _, _) = await session.observe(
        viewport(page, offset: offset, chrome: true, wallpaper: true)) else {
        return XCTFail("Stationary wallpaper defeated moving content at \(offset)")
      }
      XCTAssertEqual(image.height, 600 + Int(offset), accuracy: 3)
    }
  }
  @MainActor
  func testBrowserChromeDuringSmoothScrolling() async throws {
    let page = try XCTUnwrap(makePage())
    let session = AutomaticScrollSession()
    _ = await session.seed(viewport(page, offset: 0, chrome: true))
    for offset in [23.5, 57.25, 101.75, 149.5, 208.25] {
      guard case .appended(let image, _, _) = await session.observe(viewport(page, offset: offset, chrome: true)) else {
        return XCTFail("Stationary browser chrome blocked moving text at \(offset)")
      }
      XCTAssertEqual(image.height, 600 + Int(offset.rounded()), accuracy: 3)
    }
  }
  @MainActor
  func testTextPageDuringFractionalTrackpadMotion() async throws {
    let page = try XCTUnwrap(makePage())
    let stitcher = ScrollStitcher(config: .init(maxFrames: 100))
    _ = await stitcher.append(viewport(page, offset: 0))
    for offset in [23.5, 57.25, 101.75, 149.5, 208.25] {
      let outcome = await stitcher.append(viewport(page, offset: offset))
      guard case .appended(let image, _, _) = outcome else {
        return XCTFail("Text page rejected while moving at \(offset): \(outcome)")
      }
      XCTAssertEqual(image.height, 600 + Int(offset.rounded()), accuracy: 2)
    }
  }
  @MainActor
  func testRepeatedFractionalStepsDoNotAccumulateRoundingLoss() async throws {
    let page = try XCTUnwrap(makePage())
    let stitcher = ScrollStitcher(config: .init(maxFrames: 100))
    _ = await stitcher.append(viewport(page, offset: 0))
    var lastHeight = 600
    for step in 1...40 {
      guard case .appended(let image, _, _) = await stitcher.append(viewport(page, offset: Double(step) * 7.25)) else {
        return XCTFail("Continuous fractional step \(step) was rejected")
      }
      lastHeight = image.height
    }
    XCTAssertEqual(lastHeight, 890, accuracy: 3)
  }

  @MainActor
  func testTextPageLargeGapIsNotFabricated() async throws {
    let page = try XCTUnwrap(makePage())
    let stitcher = ScrollStitcher()
    _ = await stitcher.append(viewport(page, offset: 0))
    let outcome = await stitcher.append(viewport(page, offset: 1500))
    guard case .rejected = outcome else { return XCTFail("A missing page must not be silently stitched") }
  }

  @MainActor
  private func makePage() -> CGImage? {
    let context = CGContext(data: nil, width: 800, height: 2200, bitsPerComponent: 8,
      bytesPerRow: 3200, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 800, height: 2200))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    for row in 0..<60 {
      let text = "第 \(row + 1) 行 · 网页滚动测试 — \(String(repeating: "Content ", count: row % 6 + 1))"
      (text as NSString).draw(at: CGPoint(x: 44, y: 2150 - row * 34),
        withAttributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }
  private func viewport(_ page: CGImage, offset: Double, chrome: Bool = false,
    wallpaper: Bool = false) -> CGImage {
    let context = CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
      bytesPerRow: 3200, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    if wallpaper {
      for y in stride(from: 0, to: 600, by: 10) {
        for x in stride(from: 0, to: 800, by: 10) {
          context.setFillColor(CGColor(red: CGFloat((x * 7 + y * 3) % 251) / 255,
            green: CGFloat((x * 3 + y * 7) % 251) / 255,
            blue: CGFloat((x + y * 11) % 251) / 255, alpha: 1))
          context.fill(CGRect(x: x, y: y, width: 10, height: 10))
        }
      }
      context.setAlpha(0.8)
    }
    context.draw(page, in: CGRect(x: 0, y: 600 - Double(page.height) + offset,
      width: 800, height: Double(page.height)))
    context.setAlpha(1)
    if chrome {
      context.setFillColor(CGColor(gray: 0.25, alpha: 1))
      context.fill(CGRect(x: 0, y: 520, width: 800, height: 80))
      context.setFillColor(CGColor(gray: 0.7, alpha: 1))
      context.fill(CGRect(x: 80, y: 535, width: 620, height: 35))
      context.setFillColor(CGColor(gray: 0.15, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 800, height: 45))
    }
    return context.makeImage()!
  }
}
