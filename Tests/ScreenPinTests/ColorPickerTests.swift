import AppKit
import XCTest
@testable import ScreenPin

final class ColorPickerTests: XCTestCase {
  func testPickedColorFormatsUppercaseHex() {
    XCTAssertEqual(PickedColor(red: 3, green: 160, blue: 255, alpha: 255).hex, "#03A0FF")
  }

  @MainActor func testNSColorConversionRoundsToSRGBBytes() throws {
    let color = NSColor(srgbRed: 0, green: 0.5, blue: 1, alpha: 1)
    XCTAssertEqual(try XCTUnwrap(PickedColor(color: color)).hex, "#0080FF")
  }

  func testSamplerUsesBottomLeftOverlayCoordinates() throws {
    let width = 2
    let height = 2
    // CGImage rows are top-to-bottom: red/green on top, blue/white on bottom.
    let bytes: [UInt8] = [
      255, 0, 0, 255, 0, 255, 0, 255,
      0, 0, 255, 255, 255, 255, 255, 255,
    ]
    let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
    let image = try XCTUnwrap(CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let bounds = CGRect(x: 0, y: 0, width: 2, height: 2)

    XCTAssertEqual(ScreenColorSampler.sample(image, at: CGPoint(x: 0.25, y: 1.75), in: bounds)?.hex, "#FF0000")
    XCTAssertEqual(ScreenColorSampler.sample(image, at: CGPoint(x: 1.25, y: 0.25), in: bounds)?.hex, "#FFFFFF")
  }

  @MainActor func testToolbarExposesIconOnlyColorPickerWithHelp() throws {
    let image = NSImage(size: CGSize(width: 640, height: 480))
    image.lockFocus(); NSColor.black.setFill(); CGRect(x: 0, y: 0, width: 640, height: 480).fill(); image.unlockFocus()
    let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let view = Overlay(
      image: image, cg: cg, mode: .capture, done: {},
      initialSelection: CGRect(x: 40, y: 40, width: 320, height: 220))
    let buttons = descendants(of: view).compactMap { $0 as? NSButton }
    let picker = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "picker" })
    XCTAssertEqual(picker.imagePosition, .imageOnly)
    XCTAssertEqual(picker.accessibilityLabel(), "取色")
    XCTAssertTrue(picker.accessibilityHelp()?.contains("HEX") == true)
    picker.performClick(nil)
    XCTAssertEqual(picker.state, .on)
    XCTAssertTrue(view.marks.isEmpty, "Color picking is an interaction mode, not a persisted annotation")
    XCTAssertFalse(view.closed, "Toolbar color picking must allow repeated samples in one capture")
  }

  @MainActor private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants(of:))
  }
}
