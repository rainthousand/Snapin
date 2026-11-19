import AppKit
import XCTest

@testable import ScreenPin

final class DeliveryEnhancementTests: XCTestCase {
  @MainActor
  func testProjectRoundTripPreservesEditableMarksAndOriginalPixels() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).appendingPathExtension("screenpin")
    defer { try? FileManager.default.removeItem(at: folder) }
    let mark = Mark(tool: .arrow, a: CGPoint(x: 2, y: 3), b: CGPoint(x: 15, y: 13),
      text: "", style: MarkStyle(color: .systemBlue, lineWidth: 5, fontSize: 20,
        dashed: true, doubleArrow: true, cornerRadius: 8))
    let manifest = ScreenPinProjectManifest(canvasWidth: 20, canvasHeight: 20,
      selection: RectSnapshot(CGRect(x: 1, y: 1, width: 18, height: 18)),
      marks: [MarkSnapshot(mark)])
    let png = try ImageEncoding.png(fixture())
    try ScreenPinProjectArchive.write(
      ScreenPinProjectPackage(manifest: manifest, originalPNG: png), to: folder)
    let restored = try ScreenPinProjectArchive.read(from: folder)
    XCTAssertEqual(restored.manifest, manifest)
    XCTAssertEqual(restored.originalPNG, png)
    XCTAssertEqual(restored.manifest.marks.first?.mark.style.doubleArrow, true)
  }

  @MainActor
  func testProjectImportRejectsExcessiveAnnotationsAndPoints() throws {
    let mark = MarkSnapshot(Mark(tool: .pen, a: .zero, b: CGPoint(x: 1, y: 1),
      points: Array(repeating: CGPoint(x: 1, y: 1),
        count: ImportedContentLimits.maximumPointsPerMark + 1)))
    var manifest = ScreenPinProjectManifest(canvasWidth: 20, canvasHeight: 20,
      selection: RectSnapshot(CGRect(x: 0, y: 0, width: 20, height: 20)), marks: [mark])
    XCTAssertFalse(ImportedContentLimits.acceptsManifest(manifest))

    let ordinary = MarkSnapshot(Mark(tool: .arrow, a: .zero, b: CGPoint(x: 1, y: 1)))
    manifest.marks = Array(repeating: ordinary, count: ImportedContentLimits.maximumMarks + 1)
    XCTAssertFalse(ImportedContentLimits.acceptsManifest(manifest))
  }

  @MainActor
  func testProjectImportRejectsNonFiniteOrOutOfBoundsGeometry() {
    var manifest = ScreenPinProjectManifest(canvasWidth: 20, canvasHeight: 20,
      selection: RectSnapshot(CGRect(x: 0, y: 0, width: 20, height: 20)), marks: [])
    manifest.canvasWidth = .infinity
    XCTAssertFalse(ImportedContentLimits.acceptsManifest(manifest))
    manifest.canvasWidth = 20
    manifest.selection = RectSnapshot(CGRect(x: 19, y: 0, width: 2, height: 20))
    XCTAssertFalse(ImportedContentLimits.acceptsManifest(manifest))
  }

  @MainActor
  func testProjectArchiveFailsSafelyBeforeOpeningOversizedManifest() throws {
    let folder = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).appendingPathExtension("screenpin")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let manifestURL = folder.appendingPathComponent(ScreenPinProjectArchive.manifestName)
    XCTAssertTrue(FileManager.default.createFile(atPath: manifestURL.path, contents: nil))
    let handle = try FileHandle(forWritingTo: manifestURL)
    try handle.truncate(atOffset: UInt64(ImportedContentLimits.maximumManifestBytes + 1))
    try handle.close()
    try ImageEncoding.png(fixture()).write(
      to: folder.appendingPathComponent(ScreenPinProjectArchive.imageName))
    XCTAssertThrowsError(try ScreenPinProjectArchive.read(from: folder))
  }

  @MainActor
  func testPinImportRejectsImagesWhoseLogicalPixelBudgetIsUnsafe() {
    let oversized = NSImage(size: CGSize(width: 20_000, height: 20_000))
    XCTAssertFalse(ImportedContentLimits.acceptsImage(oversized))
    XCTAssertTrue(ImportedContentLimits.acceptsImage(NSImage(size: CGSize(width: 800, height: 600))))
  }

  @MainActor
  func testPinImportAcceptsBoundedEncodedClipboardImage() throws {
    let pasteboard = NSPasteboard(name: .init("SafeImageImport.\(UUID())"))
    pasteboard.clearContents()
    pasteboard.setData(try ImageEncoding.png(fixture()), forType: .png)
    let images = PinImport.images(from: pasteboard)
    XCTAssertEqual(images.count, 1)
    XCTAssertEqual(images.first?.representations.first?.pixelsWide, 20)
    XCTAssertEqual(images.first?.representations.first?.pixelsHigh, 20)
  }

  func testFilePreflightRejectsOversizedSparseInput() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(ImportedContentLimits.maximumFileBytes + 1))
    try handle.close()
    XCTAssertFalse(ImportedContentLimits.acceptsRegularFile(
      at: url, maximumBytes: ImportedContentLimits.maximumFileBytes))
  }

  func testHistoryMetadataSearchFieldsAndAgeTrimming() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = HistoryArchive(directory: folder)
    let entry = try await archive.save(fixture(), limit: 20, kind: .ocr, ocrText: "Apple UX 截图")
    var entries = await archive.entries()
    XCTAssertEqual(entries.first?.kind, .ocr)
    XCTAssertEqual(entries.first?.ocrText, "Apple UX 截图")
    try await archive.updateOCRText(id: entry.id, text: "可搜索文字")
    entries = await archive.entries()
    XCTAssertEqual(entries.first?.ocrText, "可搜索文字")
    try await archive.trim(limit: 20, retentionDays: 7, now: Date().addingTimeInterval(8 * 86_400))
    entries = await archive.entries()
    XCTAssertTrue(entries.isEmpty)
  }

  @MainActor
  func testNewVectorAndPrivacyToolsRender() throws {
    let source = fixture()
    let bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
    let style = MarkStyle(color: .systemRed, lineWidth: 2, fontSize: 12,
      dashed: true, doubleArrow: true, cornerRadius: 4)
    for tool in [Tool.roundedRect, .line, .arrow, .highlighter, .mosaic, .blur] {
      let mark = Mark(tool: tool, a: CGPoint(x: 2, y: 2), b: CGPoint(x: 18, y: 18),
        style: style, points: [CGPoint(x: 2, y: 2), CGPoint(x: 18, y: 18)])
      XCTAssertNotNil(CaptureRenderer.render(source: source, selection: bounds, bounds: bounds,
        marks: [mark]))
    }
  }

  func testPresentationAddsPaddingAndKeepsRoundedImage() throws {
    let result = try XCTUnwrap(ScreenshotPresentationRenderer.render(
      fixture(), options: ScreenshotPresentationOptions(padding: 10, cornerRadius: 5,
        shadowRadius: 0, background: .light)))
    XCTAssertEqual(result.width, 40)
    XCTAssertEqual(result.height, 40)
  }

  func testHistoryQueryFiltersKindAndOCRTextWithoutLoadingImages() {
    let base = URL(fileURLWithPath: "/tmp")
    let entries = [
      HistoryEntry(id: "a.png", date: .now, url: base.appendingPathComponent("a.png"),
        kind: .ocr, ocrText: "Apple Design"),
      HistoryEntry(id: "b.png", date: .now, url: base.appendingPathComponent("b.png"),
        kind: .scroll, ocrText: nil),
    ]
    XCTAssertEqual(HistoryQuery.filter(entries, kind: .ocr, text: "design").map(\.id), ["a.png"])
    XCTAssertEqual(HistoryQuery.filter(entries, kind: .scroll, text: "").map(\.id), ["b.png"])
    XCTAssertTrue(HistoryQuery.filter(entries, kind: nil, text: "missing").isEmpty)
    XCTAssertEqual(HistoryDelivery.originalFileURL(for: entries[0]).lastPathComponent, "a.png")
  }

  @MainActor
  func testMosaicAndBlurChangeSourcePixelsAndHighlighterBlends() throws {
    let source = patternedFixture()
    let bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
    let mosaic = try XCTUnwrap(CaptureRenderer.render(source: source, selection: bounds,
      bounds: bounds, marks: [Mark(tool: .mosaic, a: CGPoint(x: 4, y: 4), b: CGPoint(x: 36, y: 36))]))
    let blur = try XCTUnwrap(CaptureRenderer.render(source: source, selection: bounds,
      bounds: bounds, marks: [Mark(tool: .blur, a: CGPoint(x: 4, y: 4), b: CGPoint(x: 36, y: 36))]))
    XCTAssertNotEqual(pixel(source, 20, 20), pixel(mosaic, 20, 20))
    XCTAssertTrue(imagesDiffer(source, blur, inside: 6..<34))

    let highlighter = Mark(tool: .highlighter, a: CGPoint(x: 3, y: 20), b: CGPoint(x: 37, y: 20),
      style: MarkStyle(color: .systemYellow, lineWidth: 4),
      points: [CGPoint(x: 3, y: 20), CGPoint(x: 37, y: 20)])
    let highlighted = try XCTUnwrap(CaptureRenderer.render(source: source, selection: bounds,
      bounds: bounds, marks: [highlighter]))
    XCTAssertNotEqual(pixel(source, 20, 20), pixel(highlighted, 20, 20))
  }

  private func fixture() -> CGImage {
    let context = CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
    return context.makeImage()!
  }

  private func patternedFixture() -> CGImage {
    let context = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for y in 0..<40 {
      for x in 0..<40 {
        context.setFillColor(CGColor(red: CGFloat(x) / 39, green: CGFloat(y) / 39,
          blue: (x + y).isMultiple(of: 2) ? 1 : 0, alpha: 1))
        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
      }
    }
    return context.makeImage()!
  }

  private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> UInt32 {
    let rep = NSBitmapImageRep(cgImage: image)
    let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) ?? .clear
    return UInt32((color.redComponent * 255).rounded()) << 24
      | UInt32((color.greenComponent * 255).rounded()) << 16
      | UInt32((color.blueComponent * 255).rounded()) << 8
      | UInt32((color.alphaComponent * 255).rounded())
  }

  private func imagesDiffer(_ a: CGImage, _ b: CGImage, inside range: Range<Int>) -> Bool {
    for y in range {
      for x in range where pixel(a, x, y) != pixel(b, x, y) { return true }
    }
    return false
  }
}
