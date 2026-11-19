import AppKit
import ImageIO
import XCTest
@testable import ScreenPin

final class ImageWorkbenchTests: XCTestCase {
  func testDimensionPreflight() throws {
    try ImageWorkbenchProcessor.validateDimensions([(100, 80), (100, 80)], mode: .compare)
    try ImageWorkbenchProcessor.validateDimensions([(100, 80), (120, 60), (20, 30)], mode: .horizontal)
    try ImageWorkbenchProcessor.validateDimensions([(100, 80), (120, 60)], mode: .vertical)
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(100, 80)], mode: .horizontal))
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(100, 80), (100, 81)], mode: .compare))
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(100, 80), (100, 80), (100, 80)], mode: .compare))
  }
  func testRejectsOversizedAndInvalidGeometryBeforeDecode() {
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(Int.max, 2), (20, 20)], mode: .horizontal))
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(0, 2), (20, 20)], mode: .vertical))
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(2000, 2000), (2000, 2000)], mode: .horizontal))
    XCTAssertThrowsError(try ImageWorkbenchProcessor.validateDimensions([(2000, 2000), (2000, 2000)], mode: .vertical))
  }
  func testRejectsMissingFiles() {
    XCTAssertThrowsError(try ImageWorkbenchProcessor.process(urls: [URL(fileURLWithPath: "/nonexistent-a.png"), URL(fileURLWithPath: "/nonexistent-b.png")], mode: .horizontal))
  }

  @MainActor
  func testLargePreviewAndLongFilenameKeepCompactWindow() throws {
    _ = NSApplication.shared
    ImageWorkbench.shared.show()
    let window = try XCTUnwrap(NSApp.windows.first { $0.title == "图片拼接与对比" && $0.isVisible })
    defer { window.close() }
    let content = try XCTUnwrap(window.contentView)
    let label = try XCTUnwrap(content.subviews.first { $0.identifier?.rawValue == "workbench.files" } as? NSTextField)
    let preview = try XCTUnwrap(content.subviews.first { $0.identifier?.rawValue == "workbench.preview" } as? NSImageView)
    label.stringValue = String(repeating: "很长的图片文件名", count: 80) + ".png"
    preview.image = NSImage(size: NSSize(width: 16_000, height: 12_000))
    content.layoutSubtreeIfNeeded()
    XCTAssertLessThanOrEqual(content.bounds.width, 540)
    XCTAssertLessThanOrEqual(content.bounds.height, 380)
    XCTAssertEqual(preview.intrinsicContentSize.width, NSView.noIntrinsicMetric)
    XCTAssertEqual(preview.intrinsicContentSize.height, NSView.noIntrinsicMetric)
    XCTAssertTrue(content.bounds.contains(label.frame))
    XCTAssertTrue(content.bounds.contains(preview.frame))
    XCTAssertGreaterThan(preview.bounds.height, 100)
    // Resizing down retains all critical content inside the tool-sized window.
    window.setContentSize(NSSize(width: 460, height: 320))
    content.layoutSubtreeIfNeeded()
    XCTAssertTrue(content.bounds.contains(label.frame))
    XCTAssertTrue(content.bounds.contains(preview.frame))
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      label.stringValue = "修改前.png · 修改后.png"
      if let sample = DemoCapture.image(size: CGSize(width: 420, height: 220), scale: 1) {
        preview.image = NSImage(cgImage: sample, size: .zero)
      }
      for (name, appearance) in [("workbench-light", NSAppearance.Name.aqua),
                                 ("workbench-dark", NSAppearance.Name.darkAqua)] {
        content.appearance = NSAppearance(named: appearance)
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
      }
    }
  }

  func testClipboardEncodingProducesSingleStaticTIFFWithoutPasteboardAccess() throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8,
      bytesPerRow: 80, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let encoded = try ImageWorkbenchProcessor.encodeClipboardImage(image)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
    XCTAssertEqual(CGImageSourceGetCount(source), 1)
    XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.tiff")
    XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, 20)
  }
}
