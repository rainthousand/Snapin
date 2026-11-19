import AppKit
import XCTest
@testable import ScreenPin

final class RecentCaptureTests: XCTestCase {
  @MainActor private func image(_ w: Int = 180, _ h: Int = 100) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return try XCTUnwrap(context.makeImage())
  }

  @MainActor func testSuccessfulCopyRemembersOnlySelectionAndEditableAnnotations() async throws {
    _ = NSApplication.shared
    RecentCapture.shared.clear()
    defer { RecentCapture.shared.clear() }
    let source = try image()
    let bounds = CGRect(x: 0, y: 0, width: 90, height: 50)
    let selected = CGRect(x: 20, y: 12, width: 45, height: 25)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var closed = 0
    var committed = 0
    let overlay = Overlay(image: NSImage(cgImage: source, size: bounds.size), cg: source, mode: .capture,
      done: { closed += 1 }, initialSelection: selected, commitCopy: { bytes in
        committed += 1
        return ImageClipboard.commitPreparedTIFF(bytes, to: pasteboard)
      }, recordCopy: { _ in })
    overlay.marks = [
      Mark(tool: .rect, a: CGPoint(x: 22, y: 14), b: CGPoint(x: 49, y: 29)),
      Mark(tool: .text, a: CGPoint(x: 80, y: 45), b: CGPoint(x: 80, y: 45), text: "outside"),
    ]
    overlay.copyImage()
    overlay.copyImage()
    for _ in 0..<200 where closed == 0 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(closed, 1)
    XCTAssertEqual(committed, 1)
    XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    pasteboard.clearContents()
    pasteboard.setString("later copy", forType: .string)
    let last = try XCTUnwrap(RecentCapture.shared.latest)
    XCTAssertEqual(last.original.width, 90)
    XCTAssertEqual(last.original.height, 50)
    XCTAssertEqual(last.size, selected.size)
    XCTAssertEqual(last.manifest.marks.map(\.tool), [.rect])
    XCTAssertEqual(last.manifest.marks.first?.a.cgPoint, CGPoint(x: 2, y: 2))
    let expected = try ImageEncoding.png(last.rendered)
    let reopened = try XCTUnwrap(CaptureRenderer.render(source: last.original,
      selection: last.manifest.selection.cgRect, bounds: last.manifest.selection.cgRect,
      marks: last.manifest.marks.map(\.mark)))
    XCTAssertEqual(try ImageEncoding.png(reopened), expected)
  }

  @MainActor func testConfiguredPinRecallsLastScreenshotWithoutChangingClipboard() throws {
    _ = NSApplication.shared
    let initial = Pin.count
    let source = try image(178, 84)
    RecentCapture.shared.rememberFlat(source)
    defer { RecentCapture.shared.clear() }
    let before = Set(Pin.managementItems.map(\.id))
    let generation = NSPasteboard.general.changeCount
    App().pastePin()
    let item = try XCTUnwrap(Pin.managementItems.first { !before.contains($0.id) })
    defer {
      // Close only the fixture panel created by this test.
      NSApp.windows.compactMap { $0 as? PinPanel }.first { ($0.contentView as? PinView)?.id == item.id }?.close()
    }
    XCTAssertEqual(Pin.count, initial + 1)
    XCTAssertEqual(item.size, CGSize(width: 178, height: 84))
    XCTAssertEqual(NSPasteboard.general.changeCount, generation)
  }

  @MainActor func testRedactionsCannotBeRemovedByRecallingAndCacheExpires() async throws {
    let cache = RecentCapture(lifetime: .milliseconds(60))
    let source = try image()
    let selection = CGRect(x: 0, y: 0, width: 180, height: 100)
    let redact = Mark(tool: .redact, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 20, y: 20))
    let flattened = try XCTUnwrap(CaptureRenderer.render(source: source, selection: selection, bounds: selection, marks: [redact]))
    cache.remember(rendered: flattened, source: source, selection: selection, bounds: selection, marks: [redact])
    let result = try XCTUnwrap(cache.latest)
    XCTAssertTrue(result.original === flattened)
    XCTAssertTrue(result.manifest.marks.isEmpty)
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertNil(cache.latest)
  }

  @MainActor func testCancelledCaptureAndOCROutputPreservePreviousCapture() throws {
    _ = NSApplication.shared
    let source = try image(80, 80)
    RecentCapture.shared.rememberFlat(source)
    defer { RecentCapture.shared.clear() }
    let previous = try XCTUnwrap(RecentCapture.shared.latest)
    let size = CGSize(width: 80, height: 80)
    let view = Overlay(image: NSImage(cgImage: source, size: size), cg: source, mode: .ocr, done: {},
      recognize: { _ in }, initialSelection: CGRect(origin: .zero, size: size))
    view.performOCR()
    XCTAssertEqual(RecentCapture.shared.latest?.id, previous.id)
    let cancelled = Overlay(image: NSImage(cgImage: source, size: size), cg: source, mode: .capture,
      done: {}, initialSelection: CGRect(origin: .zero, size: size))
    cancelled.finish()
    XCTAssertEqual(RecentCapture.shared.latest?.id, previous.id)
  }

  @MainActor func testTinyEditorKeepsToolbarOutsideCropAndRepeatedRecallKeepsEdits() throws {
    _ = NSApplication.shared
    let size = CGSize(width: 16, height: 8)
    let editor = HistoryEditor()
    let title = "Snapin Test \(UUID())"
    let id = UUID()
    let pixels = try image(32, 16)
    let manifest = ScreenPinProjectManifest(canvasWidth: size.width, canvasHeight: size.height,
      selection: RectSnapshot(CGRect(origin: .zero, size: size)), marks: [])
    editor.show(image: pixels, manifest: manifest, title: title, recentID: id)
    let window = try XCTUnwrap(NSApp.windows.first { $0.title == title })
    defer { window.close() }
    let content = try XCTUnwrap(window.contentView)
    let overlay = try XCTUnwrap(content.subviews.compactMap { $0 as? Overlay }.first)
    XCTAssertEqual(overlay.bounds.size, size)
    let toolbarHost = try XCTUnwrap(content.subviews.first { $0 !== overlay })
    let toolbar = try XCTUnwrap(toolbarHost.subviews.first { !$0.isHidden })
    XCTAssertFalse(overlay.frame.intersects(toolbarHost.frame))
    XCTAssertTrue(toolbarHost.bounds.contains(toolbar.frame))
    overlay.marks = [Mark(tool: .rect, a: .zero, b: CGPoint(x: 6, y: 6))]
    editor.show(image: pixels, manifest: manifest, title: title, recentID: id)
    XCTAssertEqual(NSApp.windows.filter { $0.title == title }.count, 1)
    XCTAssertEqual(overlay.marks.count, 1)
    XCTAssertEqual(overlay.rendered()?.width, pixels.width)
  }

  @MainActor func testFileDragExportsOriginalPixelPNGAtPrivateURL() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("snapin-drag-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let pixels = try image(15, 9)
    let payload = PinDragPayload(image: pixels, directory: root)
    let provider = PinDragProvider(payload: payload)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    XCTAssertTrue(provider.writableTypes(for: board).contains(.fileURL))
    XCTAssertTrue(provider.writableTypes(for: board).contains(.png))
    XCTAssertEqual(provider.writingOptions(forType: .png, pasteboard: board), .promised)
    let bytes = try XCTUnwrap(provider.pasteboardPropertyList(forType: .png) as? Data)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    let rawURL = try XCTUnwrap(provider.pasteboardPropertyList(forType: .fileURL) as? String)
    let fileURL = try XCTUnwrap(URL(string: rawURL))
    XCTAssertEqual(fileURL.pathExtension, "png")
    let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
    let decoded = try XCTUnwrap(NSBitmapImageRep(data: bytes))
    XCTAssertEqual(decoded.pixelsWide, 15)
    XCTAssertEqual(decoded.pixelsHigh, 9)
    let destination = root.appendingPathComponent("promised.png")
    var completed = false
    payload.filePromiseProvider(provider, writePromiseTo: destination) { error in
      XCTAssertNil(error)
      completed = true
    }
    XCTAssertTrue(completed)
    XCTAssertEqual(try Data(contentsOf: destination), bytes)
  }
}
