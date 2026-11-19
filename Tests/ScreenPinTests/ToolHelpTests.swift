import XCTest
@testable import ScreenPin

final class ToolHelpTests: XCTestCase {
  private let toolbarIDs: Set<String> = [
    "none", "rect", "roundedRect", "ellipse", "line", "arrow", "pen", "highlighter", "text",
    "number", "spotlight", "mosaic", "blur", "picker", "delete", "undo", "redo", "copy", "pin", "ocr", "save",
    "project", "cancel",
  ]

  func testEveryToolbarButtonHasUniqueHelp() {
    XCTAssertEqual(Set(ToolHelpCatalog.all.map(\.id)), toolbarIDs)
    XCTAssertEqual(ToolHelpCatalog.all.count, toolbarIDs.count)
  }

  func testHoverHelpOnlyShowsTheCompactFunctionName() throws {
    for item in ToolHelpCatalog.all {
      XCTAssertFalse(item.explanation.isEmpty, "Missing explanation for \(item.id)")
      XCTAssertNotEqual(item.explanation, item.title, "Explanation only repeats title for \(item.id)")
      XCTAssertEqual(item.toolTip, item.title, "Hover help must stay compact for \(item.id)")
      XCTAssertFalse(item.toolTip.contains("\n"), "Hover help must stay on one line for \(item.id)")
      XCTAssertTrue(item.accessibilityHelp.contains(item.explanation))
    }
  }

  func testMosaicHelpDescribesPrivacyAndPixelation() throws {
    let item = try XCTUnwrap(ToolHelpCatalog.help(for: "mosaic"))
    XCTAssertEqual(item.title, "马赛克")
    XCTAssertEqual(item.toolTip, "马赛克",
      "The icon-only mosaic button still needs a clear hover title")
    XCTAssertTrue(item.explanation.contains("敏感内容"))
    XCTAssertTrue(item.explanation.contains("像素化"))
    XCTAssertEqual(item.shortcut, "B")
  }

  func testConfiguredPinShortcutIsIncludedWithoutChangingOtherHelp() throws {
    let pin = try XCTUnwrap(ToolHelpCatalog.help(for: "pin", pinShortcut: "⌘T"))
    XCTAssertEqual(pin.shortcut, "Space / ⌘T")
    XCTAssertTrue(pin.accessibilityHelp.contains("⌘T"))

    let copy = try XCTUnwrap(ToolHelpCatalog.help(for: "copy", pinShortcut: "⌘T"))
    XCTAssertEqual(copy.shortcut, "Return / ⌘C")
  }

  func testUnknownToolbarIdentifierHasNoMisleadingFallback() {
    XCTAssertNil(ToolHelpCatalog.help(for: "unknown"))
  }
}
