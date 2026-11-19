import AppKit
import XCTest

@testable import ScreenPin

final class HistoryTests: XCTestCase {
  @MainActor
  func testHistoryPanelPresentsAProductizedAccessibleLayout() throws {
    let history = HistoryPanel()
    let panel: NSPanel = try reflected("panel", from: history)
    let search: NSSearchField = try reflected("search", from: history)
    let filter: NSSegmentedControl = try reflected("kindFilter", from: history)
    let table: NSTableView = try reflected("table", from: history)
    let preview: NSImageView = try reflected("preview", from: history)
    let actionButtons: [NSButton] = try reflected("selectionButtons", from: history)
    let clear: NSButton = try XCTUnwrap(
      try reflected("clearButton", from: history) as NSButton?)

    XCTAssertEqual(panel.title, "截图历史")
    XCTAssertEqual(panel.contentLayoutRect.width, 640, accuracy: 1, "历史应保持紧凑的工具窗口宽度")
    XCTAssertEqual(panel.contentLayoutRect.height, 420, accuracy: 1, "历史不应占据接近主应用的窗口高度")
    XCTAssertEqual(panel.minSize.width, 580, accuracy: 1)
    XCTAssertEqual(panel.minSize.height, 400, accuracy: 1)

    XCTAssertEqual(search.placeholderString, "搜索历史")
    XCTAssertTrue(search.sendsSearchStringImmediately)
    XCTAssertEqual(filter.segmentCount, 3)
    XCTAssertEqual(
      (0..<filter.segmentCount).map { filter.label(forSegment: $0) ?? "" },
      ["全部", "截图", "长截图"])
    XCTAssertEqual(filter.selectedSegment, 0)

    XCTAssertGreaterThanOrEqual(table.rowHeight, 48, "紧凑历史行仍应保留清晰的点击区域")
    XCTAssertLessThanOrEqual(table.rowHeight, 54, "工具窗口不应使用过于松散的历史行")
    XCTAssertNil(table.headerView)
    XCTAssertEqual(table.accessibilityLabel(), "截图历史记录")

    panel.contentView?.layoutSubtreeIfNeeded()
    XCTAssertGreaterThanOrEqual(preview.frame.width, 300, "紧凑窗口里预览仍应是页面的视觉主体")
    XCTAssertGreaterThan(preview.frame.width, table.enclosingScrollView?.frame.width ?? 0)
    let windowSize = panel.frame.size
    preview.image = NSImage(size: NSSize(width: 12_000, height: 8_000))
    panel.contentView?.layoutSubtreeIfNeeded()
    XCTAssertEqual(panel.frame.size, windowSize,
      "高分辨率截图只能在预览区内缩放，不能用 intrinsicContentSize 撑大历史窗口")

    XCTAssertEqual(actionButtons.count, 7)
    for button in actionButtons {
      let help = try XCTUnwrap(button.toolTip, "每个高频动作都应提供悬停说明")
      XCTAssertFalse(help.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      XCTAssertEqual(button.accessibilityLabel(), help)
    }
    let primaryCopy = try XCTUnwrap(actionButtons.first)
    XCTAssertEqual(primaryCopy.title, "复制")
    XCTAssertEqual(primaryCopy.bezelStyle, .rounded)
    XCTAssertEqual(clear.title, "清空…")
    XCTAssertEqual(clear.bezelStyle, .inline, "清空全部不应与主动作保持同等视觉权重")
    XCTAssertEqual(clear.controlSize, .small)
  }

  @MainActor
  func testHistoryPanelControlsStayInsideTheMinimumWindowBounds() throws {
    let history = HistoryPanel()
    let panel: NSPanel = try reflected("panel", from: history)
    let table: NSTableView = try reflected("table", from: history)
    let preview: NSImageView = try reflected("preview", from: history)
    let content = try XCTUnwrap(panel.contentView)
    panel.setFrame(NSRect(origin: panel.frame.origin, size: panel.minSize), display: false)
    content.layoutSubtreeIfNeeded()

    let tolerance: CGFloat = 1
    let contentBounds = content.bounds.insetBy(dx: -tolerance, dy: -tolerance)
    for view in interactiveDescendants(of: content) where !view.isHidden {
      let frame = content.convert(view.bounds, from: view)
      XCTAssertTrue(
        contentBounds.contains(frame),
        "\(type(of: view)) 在最小窗口尺寸下溢出内容区：\(frame) 不在 \(content.bounds) 内")
    }
    XCTAssertGreaterThan(
      preview.frame.width, table.enclosingScrollView?.frame.width ?? 0,
      "最小窗口尺寸下预览仍应比历史侧栏更宽")
  }

  @MainActor
  func testBackgroundThumbnailRespectsPixelLimitAndOriginalKeepsResolution() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = HistoryArchive(directory: folder)
    try await archive.save(fixture(), limit: 2)
    let entries = await archive.entries()
    let id = try XCTUnwrap(entries.first?.id)
    let thumbnail = try await archive.image(id: id, maximumPixelSize: 10)
    XCTAssertEqual(max(thumbnail.width, thumbnail.height), 10)
    let original = try await archive.image(id: id)
    XCTAssertEqual(original.width, 20)
    XCTAssertEqual(original.height, 20)
  }

  @MainActor
  func testOriginalPNGReturnsExactStoredBytesNotThumbnail() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let archive = HistoryArchive(directory: folder)
    try await archive.save(fixture(), limit: 2)
    let entries = await archive.entries()
    let entry = try XCTUnwrap(entries.first)
    _ = try await archive.image(id: entry.id, maximumPixelSize: 10)
    let copiedPNG = try await archive.originalPNG(id: entry.id)
    XCTAssertEqual(copiedPNG, try Data(contentsOf: entry.url))
    let representation = try XCTUnwrap(NSBitmapImageRep(data: copiedPNG))
    XCTAssertEqual(representation.pixelsWide, 20)
    XCTAssertEqual(representation.pixelsHigh, 20)
  }

  @MainActor
  func testDisabledByDefaultNeverCreatesDirectory() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = HistoryStore(defaults: defaults, directory: folder)
    XCTAssertFalse(store.enabled)
    store.record(image: fixture())
    await store.flush()
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
  }

  @MainActor
  func testOptedInHistoryDoesNotPersistOCRImageOrRecognizedText() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = HistoryStore(
      defaults: UserDefaults(suiteName: UUID().uuidString)!, directory: folder)
    store.enabled = true

    let screenshotID = try XCTUnwrap(store.record(image: fixture()))
    let ocrID = store.record(image: fixture(), kind: .ocr, ocrText: "不得落盘")
    await store.flush()
    store.updateOCRText("也不得附加到截图历史", for: screenshotID)
    await store.flush()

    XCTAssertNil(ocrID)
    let entries = await store.archive.entries()
    XCTAssertEqual(entries.count, 1)
    XCTAssertEqual(entries.first?.kind, .screenshot)
    XCTAssertNil(entries.first?.ocrText)
  }

  @MainActor
  func testOptInLimitDeleteAndClearAreOrdered() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = HistoryStore(
      defaults: UserDefaults(suiteName: UUID().uuidString)!, directory: folder)
    store.enabled = true
    store.limit = 2
    for _ in 0..<4 { store.record(image: fixture()) }
    await store.flush()
    var entries = await store.archive.entries()
    XCTAssertEqual(entries.count, 2)
    XCTAssertNotNil(NSImage(contentsOf: entries[0].url))
    store.remove(entries[0].id)
    await store.flush()
    entries = await store.archive.entries()
    XCTAssertEqual(entries.count, 1)
    // Turning off does not delete existing files, but rejects new captures.
    store.enabled = false
    store.record(image: fixture())
    await store.flush()
    entries = await store.archive.entries()
    XCTAssertEqual(entries.count, 1)
    store.enabled = true
    store.record(image: fixture())
    store.clear()
    await store.flush()
    entries = await store.archive.entries()
    XCTAssertTrue(entries.isEmpty, "Clear must run after pending writes")
  }

  @MainActor
  func testClearDoesNotDeleteUnrelatedFilesAndLimitClamps() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let unrelated = folder.appendingPathComponent("other.png")
    try Data([1, 2, 3]).write(to: unrelated)
    let store = HistoryStore(
      defaults: UserDefaults(suiteName: UUID().uuidString)!, directory: folder)
    store.limit = 999
    XCTAssertEqual(store.limit, 200)
    store.limit = -1
    XCTAssertEqual(store.limit, 1)
    store.clear()
    await store.flush()
    XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
  }

  func testMergedCopyPreservesParagraphsAndOriginalIsUnchanged() {
    let original = "Hello\nworld\n\n下一段\n内容"
    XCTAssertEqual(OCRCopyFormat.merged(original), "Hello world\n\n下一段内容")
    XCTAssertEqual(original, "Hello\nworld\n\n下一段\n内容")
    XCTAssertEqual(OCRCopyFormat.merged(""), "")
    XCTAssertEqual(OCRCopyFormat.merged("first\r\nline\r\n\r\nnext"), "first line\n\nnext")
  }

  @MainActor
  func testOCRTextViewSupportsSelectAllWithoutApplicationEditMenu() {
    let view = OCRTextView()
    view.string = "editable OCR result"
    let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
      context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
    XCTAssertTrue(view.performKeyEquivalent(with: event))
    XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: view.string.utf16.count))
  }

  @MainActor
  private func fixture() -> CGImage {
    let context = CGContext(
      data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
    return context.makeImage()!
  }

  private func reflected<T>(_ label: String, from object: Any) throws -> T {
    var mirror: Mirror? = Mirror(reflecting: object)
    while let current = mirror {
      if let value = current.children.first(where: { $0.label == label })?.value as? T {
        return value
      }
      mirror = current.superclassMirror
    }
    throw NSError(
      domain: "HistoryTests", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Missing reflected property: \(label)"])
  }

  @MainActor
  private func interactiveDescendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { child -> [NSView] in
      let interactive = child is NSControl || child is NSScrollView ? [child] : []
      return interactive + interactiveDescendants(of: child)
    }
  }
}
