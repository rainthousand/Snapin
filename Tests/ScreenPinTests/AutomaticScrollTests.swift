import AppKit
import ImageIO
import XCTest

@testable import ScreenPin

final class AutomaticScrollTests: XCTestCase {
  func testContinuousMotionBeyondSixtyFramesNeverNeedsAnIdleFrame() async {
    let session = AutomaticScrollSession()
    _ = await session.seed(frame(offset: 0))
    var result: CGImage?
    // Every frame moves, including a decelerating tail like trackpad inertia.
    var offset = 0
    for step in 0..<90 {
      offset += step < 60 ? 7 : max(1, (90 - step) / 5)
      guard case .appended(let image, let count, _) = await session.observe(frame(offset: offset)) else {
        return XCTFail("Moving frame \(step) must append without waiting for a repeated frame")
      }
      XCTAssertEqual(count, step + 2)
      result = image
    }
    XCTAssertEqual(result.map(bytes), bytes(frame(offset: 0, height: offset + 200)))
  }

  func testCancelledSessionDoesNotAppend() async {
    let session = AutomaticScrollSession()
    _ = await session.seed(frame(offset: 0))
    let image = frame(offset: 20)
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await session.observe(image)
    }
    let outcome = await cancelled.value
    XCTAssertNil(outcome)
  }

  func testStreamCropMatchesInitialSnapshotOnFractionalRetinaSelection() {
    let display = DisplayGeometry(id: 1, frame: CGRect(x: -1440, y: 100, width: 1440, height: 900), scale: 2)
    let region = CGRect(x: -1320.3, y: 250.7, width: 451.2, height: 399.1)
    let expected = SelectionGeometry.pixels(for: region.offsetBy(dx: 1440, dy: -100),
      in: CGRect(x: 0, y: 0, width: 1440, height: 900), imageSize: CGSize(width: 2880, height: 1800))
    XCTAssertEqual(ScrollStreamGeometry.pixels(display: display, region: region), expected)
  }

  func testGateAcceptsMovingFramesAndNeverReprocessesIdleFrame() {
    var gate = ScrollFrameGate()
    let a = frame(offset: 0), b = frame(offset: 60), c = frame(offset: 100)
    gate.seed(a)
    XCTAssertFalse(gate.shouldAppend(a))
    XCTAssertTrue(gate.shouldAppend(b))
    XCTAssertTrue(gate.shouldAppend(c))
    XCTAssertFalse(gate.shouldAppend(c))
    XCTAssertTrue(gate.shouldAppend(b))
  }

  func testAutomaticAppendUndoAndResumePreserveExactPixels() async {
    let session = AutomaticScrollSession()
    let a = frame(offset: 0), b = frame(offset: 100), c = frame(offset: 150)
    _ = await session.seed(a)
    guard case .appended(let joined, let count, _) = await session.observe(b) else {
      return XCTFail("Stable frame must append automatically")
    }
    XCTAssertEqual(count, 2)
    XCTAssertEqual(bytes(joined), bytes(frame(offset: 0, height: 300)))
    guard case .appended(let undone, let undoneCount, _) = await session.undo() else {
      return XCTFail("Expected undo")
    }
    XCTAssertEqual(undoneCount, 1)
    XCTAssertEqual(bytes(undone), bytes(a))
    let idleAfterUndo = await session.observe(b)
    XCTAssertNil(idleAfterUndo, "Undo must not immediately reappend the visible frame")
    let repeatedUndo = await session.undo()
    XCTAssertNil(repeatedUndo, "One-level undo is explicitly bounded")
    guard case .appended(let resumed, _, _) = await session.observe(c) else {
      return XCTFail("Changed stable content must resume")
    }
    XCTAssertEqual(bytes(resumed), bytes(frame(offset: 0, height: 350)))
  }

  func testRejectedJumpKeepsExistingResultAndCanRecover() async {
    let session = AutomaticScrollSession()
    _ = await session.seed(frame(offset: 0))
    let jump = frame(offset: 600, seed: 71)
    guard case .rejected = await session.observe(jump) else { return XCTFail("Must reject a gap") }
    let stopped = await session.observe(jump)
    XCTAssertNil(stopped)
    let back = frame(offset: 100)
    guard case .appended(let result, let count, _) = await session.observe(back) else {
      return XCTFail("Must recover without losing the initial frame")
    }
    XCTAssertEqual(count, 2)
    XCTAssertEqual(bytes(result), bytes(frame(offset: 0, height: 300)))
  }

  func testPngCopyPreservesFullLongImage() throws {
    let original = frame(offset: 0, height: 1200)
    let data = try XCTUnwrap(ScrollImageEncoder.png(original))
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(decoded.width, original.width)
    XCTAssertEqual(decoded.height, original.height)
    XCTAssertEqual(bytes(decoded), bytes(original))
  }

  func testPreviewPositionAndActualProgress() {
    let size = CGSize(width: 190, height: 370)
    for origin in [CGPoint.zero, CGPoint(x: -1440, y: 200)] {
      let screen = CGRect(origin: origin, size: CGSize(width: 1440, height: 900))
      for x: CGFloat in [50, 1000] {
        let selection = CGRect(x: origin.x + x, y: origin.y + 100, width: 360, height: 600)
        let panel = ScrollPreviewGeometry.frame(selection: selection, screen: screen, size: size)
        XCTAssertTrue(screen.contains(panel))
        XCTAssertFalse(selection.intersects(panel))
        if x == 50 { XCTAssertGreaterThan(panel.minX, selection.maxX) }
        else { XCTAssertLessThan(panel.maxX, selection.minX) }
      }
      XCTAssertTrue(screen.contains(ScrollPreviewGeometry.frame(selection: screen, screen: screen, size: size)))
    }
    XCTAssertEqual(ScrollPreviewGeometry.screenCount(imageHeight: 350, viewportHeight: 200), "已截 1.8 屏")
  }

  @MainActor
  func testPreviewDoesNotBecomeKeyAndRendersBothAppearances() throws {
    let view = ScrollPreviewView()
    let panel = ScrollPreviewPanel(contentRect: view.bounds,
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    XCTAssertFalse(panel.canBecomeKey)
    XCTAssertFalse(panel.canBecomeMain)
    XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 600, height: 1000), scale: 1))
    view.update(image: image, viewportHeight: 400)
    XCTAssertEqual(view.progress.stringValue, "已截 2.5 屏")
    XCTAssertTrue(view.finishButton.isEnabled)
    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
      view.appearance = NSAppearance(named: appearance)
      view.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: bitmap)
      for button in [view.finishButton, view.cancelButton] {
        XCTAssertTrue(view.bounds.contains(button.frame))
      }
      if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: URL(fileURLWithPath: directory).appendingPathComponent("scroll-\(name).png"))
      }
    }
    panel.orderOut(nil)
  }

  private func frame(offset: Int, height: Int = 200, seed: Int = 0) -> CGImage {
    let width = 60
    var data = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        for c in 0..<3 {
          let row = y + offset
          data[(y * width + x) * 4 + c] = UInt8((row * 73 + x * 31 + row * x * 7 + c * 47 + seed) % 251)
        }
      }
    }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil,
      shouldInterpolate: false, intent: .defaultIntent)!
  }
  private func bytes(_ image: CGImage) -> [UInt8] {
    let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self),
      count: image.width * image.height * 4))
  }
}
