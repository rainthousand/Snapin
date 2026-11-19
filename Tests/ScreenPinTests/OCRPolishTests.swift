import AppKit
import XCTest

@testable import ScreenPin

final class OCRPolishTests: XCTestCase {
  func testChineseWrappedLinesDoNotGainSpaces() {
    XCTAssertEqual(OCRCopyFormat.merged("这是中文\n自动换行。\n下一句"), "这是中文自动换行。下一句")
    XCTAssertEqual(OCRCopyFormat.merged("使用\nScreenPin\n截图"), "使用ScreenPin截图")
    XCTAssertEqual(OCRCopyFormat.merged("English\nwrapped text"), "English wrapped text")
  }

  func testParagraphsWhitespaceOnlyBlankLinesAndListsArePreserved() {
    XCTAssertEqual(OCRCopyFormat.merged("第一段\r\n内容\r\n  \r\n第二段"), "第一段内容\n\n第二段")
    XCTAssertEqual(
      OCRCopyFormat.merged("1. 第一项\n2. 第二项\n\n- one\n- two"),
      "1. 第一项\n2. 第二项\n\n- one\n- two")
    XCTAssertEqual(OCRCopyFormat.merged("a\n\n\nb"), "a\n\n\nb")
  }

  func testOCRResultControlsFitSmallestWindow() async {
    await MainActor.run {
      let result = ResultPanel()
      result.panel.setContentSize(NSSize(width: 480, height: 260))
      guard let root = result.panel.contentView else { return XCTFail() }
      root.layoutSubtreeIfNeeded()
      let buttons = root.subviews.compactMap { $0 as? NSButton }
      for button in buttons { XCTAssertTrue(root.bounds.contains(button.frame), button.title) }
      let footer = buttons.filter { $0.title != "重新框选" }
      for (index, button) in footer.enumerated() {
        for other in footer.dropFirst(index + 1) {
          XCTAssertFalse(button.frame.intersects(other.frame), "\(button.title)/\(other.title)")
        }
      }
    }
  }
}
