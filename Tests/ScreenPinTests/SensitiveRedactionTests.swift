import AppKit
import CoreText
import XCTest
@testable import ScreenPin

final class SensitiveRedactionTests: XCTestCase {
  func testMatchesWholeAddressesAndMobileNumbersOnly() {
    let text = "邮箱：qa+mac@example.test，手机 +86 138-0013-8000，订单 9138001380007，验证码 921878"
    XCTAssertEqual(SensitiveRedaction.ranges(in: text).map { String(text[$0]) },
      ["qa+mac@example.test", "+86 138-0013-8000"])
  }

  func testBottomLeftNormalizedBoxesMapIntoOffsetSelectionAndClipAtEdge() {
    let rect = SensitiveRedaction.canvasRect(CGRect(x: 0, y: 0.5, width: 0.4, height: 0.1),
      in: CGRect(x: 100, y: 200, width: 300, height: 100))
    XCTAssertEqual(rect, CGRect(x: 100, y: 248, width: 122, height: 14))
  }

  @MainActor
  func testRealVisionCoversBothSensitiveLinesAndLeavesControlTextReadable() async throws {
    let bounds = CGRect(x: 0, y: 0, width: 640, height: 220)
    let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 220, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    for (text, y) in [("qa@example.com", 152), ("13800138000", 92), ("Snapin", 32)] {
      let attributed = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 30, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)])
      context.textPosition = CGPoint(x: 24, y: y)
      CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
    }
    let image = try XCTUnwrap(context.makeImage())
    let snap = CaptureRenderSnapshot(source: image, selection: bounds, bounds: bounds, marks: [])
    let boxes = try await SensitiveRedaction.detect(snap)
    XCTAssertTrue(boxes.contains { $0.contains(CGPoint(x: 100, y: 162)) })
    XCTAssertTrue(boxes.contains { $0.contains(CGPoint(x: 100, y: 102)) })
    XCTAssertFalse(boxes.contains { $0.contains(CGPoint(x: 70, y: 42)) })
    let marks = boxes.map { Mark(tool: .redact, a: $0.origin, b: CGPoint(x: $0.maxX, y: $0.maxY),
      style: MarkStyle(color: .black)) }
    let rendered = try XCTUnwrap(CaptureRenderer.render(source: image, selection: bounds, bounds: bounds, marks: marks))
    let remaining = try await Task.detached { try AgentImageProcessor.recognizeText(in: rendered).text }.value
    XCTAssertTrue(remaining.lowercased().contains("snapin"))
    XCTAssertFalse(remaining.contains("@"))
    XCTAssertFalse(remaining.contains("13800138000"))
  }

  @MainActor
  func testSharedProjectContainsOnlyVisiblePixelsAfterRedaction() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("covered.screenpin")
    let bounds = CGRect(x: 0, y: 0, width: 160, height: 100)
    let selection = CGRect(x: 20, y: 10, width: 80, height: 40)
    let source = try XCTUnwrap(DemoCapture.image(size: bounds.size, scale: 2))
    let manifest = ScreenPinProjectManifest(canvasWidth: bounds.width, canvasHeight: bounds.height,
      selection: RectSnapshot(selection), marks: [
        MarkSnapshot(Mark(tool: .text, a: selection.origin, b: selection.origin, text: "qa@example.com")),
        MarkSnapshot(Mark(tool: .redact, a: selection.origin, b: CGPoint(x: selection.maxX, y: selection.maxY),
          style: MarkStyle(color: .black)))])
    let session = CaptureExportSession(choose: { _ in file })
    var saved = false
    session.begin(.project(source, manifest), completed: { saved = true }, failed: { XCTFail("Save failed") })
    for _ in 0..<200 where session.isPending { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(saved)
    let contents = try ScreenPinProjectArchive.read(from: file)
    XCTAssertEqual(contents.manifest.selection.cgRect, CGRect(origin: .zero, size: selection.size))
    XCTAssertTrue(contents.manifest.marks.isEmpty)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: contents.originalPNG))
    XCTAssertEqual(bitmap.pixelsWide, 160)
    XCTAssertEqual(bitmap.pixelsHigh, 80)
    let center = try XCTUnwrap(bitmap.colorAt(x: 80, y: 40)?.usingColorSpace(.deviceRGB))
    XCTAssertLessThan(max(center.redComponent, center.greenComponent, center.blueComponent), 0.02)
  }

  @MainActor
  func testReviewUndoAndCancelDoNotPublishAnUnredactedCopy() async throws {
    let size = CGSize(width: 400, height: 250)
    let image = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: image, size: size), cg: image, mode: .capture,
      done: {}, initialSelection: CGRect(origin: .zero, size: size),
      commitCopy: { _ in XCTFail("Must not copy while scanning"); return false })
    let box = CGRect(x: 25, y: 50, width: 80, height: 22)
    view.scanSensitive { _ in [box] }
    for _ in 0..<100 where view.marks.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(view.marks.map(\.tool), [.redact])
    XCTAssertTrue(view.removeReviewedRedaction(at: CGPoint(x: 50, y: 62)))
    XCTAssertTrue(view.marks.isEmpty)
    view.undoMark()
    XCTAssertEqual(view.marks.map(\.tool), [.redact])
    view.undoMark()
    XCTAssertTrue(view.marks.isEmpty)
    view.scanSensitive { _ in
      try? await Task.sleep(for: .milliseconds(30))
      return [box]
    }
    view.copyImage()
    view.finish()
    try await Task.sleep(for: .milliseconds(60))
    XCTAssertTrue(view.marks.isEmpty)
  }
}
