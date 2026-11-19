import AppKit
import XCTest
@testable import ScreenPin

final class ImageClipboardTests: XCTestCase {
  @MainActor func testImageCopyPublishesOneConcretePasteboardItemAndOneGeneration() throws {
    let pasteboard = NSPasteboard(name: .init("ImageClipboard.\(UUID().uuidString)"))
    pasteboard.clearContents()
    pasteboard.setString("previous", forType: .string)
    let before = pasteboard.changeCount
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 40, height: 30), scale: 2))

    XCTAssertTrue(ImageClipboard.write(image, to: pasteboard))
    XCTAssertEqual(pasteboard.changeCount, before + 1)
    XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    XCTAssertNotNil(pasteboard.data(forType: .tiff))
    XCTAssertNil(pasteboard.string(forType: .string))
  }

  @MainActor func testOverlayExposesStandardCopyResponderAction() throws {
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 200, height: 120), scale: 1))
    let overlay = Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 200, height: 120)), cg: cg,
      mode: .capture, done: {}, initialSelection: CGRect(x: 10, y: 10, width: 80, height: 60))
    XCTAssertTrue(overlay.responds(to: #selector(NSText.copy(_:))))
  }

  @MainActor func testCaptureChromeUsesFrameLayoutWithoutAutoresizingConstraints() throws {
    let cg = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 200, height: 120), scale: 1))
    let overlay = Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 200, height: 120)), cg: cg,
      mode: .capture, done: {}, initialSelection: CGRect(x: 10, y: 10, width: 80, height: 60))
    let chrome = descendants(of: overlay).compactMap { $0 as? ChromeStackView }
    XCTAssertEqual(chrome.count, 2)
    XCTAssertTrue(chrome.allSatisfy { !$0.translatesAutoresizingMaskIntoConstraints })
  }

  @MainActor private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants(of:))
  }
}
