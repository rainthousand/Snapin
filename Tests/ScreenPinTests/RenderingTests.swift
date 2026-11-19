import AppKit
import XCTest

@testable import ScreenPin

final class RenderingTests: XCTestCase {
  @MainActor
  func testRetinaExportRetainsSourcePixels() throws {
    let source = try fixtureImage()
    let rect = CGRect(x: 20, y: 10, width: 150, height: 80)
    let bounds = CGRect(x: 0, y: 0, width: 450, height: 120)
    for marks in [[], [Mark(tool: .rect, a: CGPoint(x: 40, y: 30), b: CGPoint(x: 100, y: 60))]] {
      let result = try XCTUnwrap(
        CaptureRenderer.render(source: source, selection: rect, bounds: bounds, marks: marks))
      XCTAssertEqual(result.width, 300)
      XCTAssertEqual(result.height, 160)
    }
  }

  @MainActor
  func testMosaicIsOpaqueSourceAwareNotFakeBlackCover() throws {
    let source = try fixtureImage()
    let bounds = CGRect(x: 0, y: 0, width: 900, height: 240)
    let mark = Mark(tool: .mosaic, a: .zero, b: CGPoint(x: 900, y: 240))
    let result = try XCTUnwrap(
      CaptureRenderer.render(source: source, selection: bounds, bounds: bounds, marks: [mark]))
    let bitmap = NSBitmapImageRep(cgImage: result)
    let color = try XCTUnwrap(bitmap.colorAt(x: 100, y: 100)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(color.alphaComponent, 1, accuracy: 0.01)
    XCTAssertEqual(color.redComponent, 1, accuracy: 0.01)
    XCTAssertEqual(color.greenComponent, 1, accuracy: 0.01)
    XCTAssertEqual(color.blueComponent, 1, accuracy: 0.01)
  }

  @MainActor
  func testMosaicChangesOnlyItsRetinaPixelRectangle() throws {
    let source = checkerboard(width: 80, height: 60)
    let bounds = CGRect(x: 0, y: 0, width: 40, height: 30)
    let mark = Mark(tool: .mosaic, a: CGPoint(x: 10, y: 8), b: CGPoint(x: 25, y: 20))
    let result = try XCTUnwrap(
      CaptureRenderer.render(source: source, selection: bounds, bounds: bounds, marks: [mark]))

    // A 2x backing image maps the 15 x 12 point mark to this exact 30 x 24 pixel rectangle.
    // Bitmap inspection uses top-left image coordinates, the annotation model uses AppKit's
    // bottom-left coordinates.
    let affected = CGRect(x: 20, y: 20, width: 30, height: 24)
    var changedInside = false
    for y in 0..<source.height {
      for x in 0..<source.width {
        let changed = pixel(source, x, y) != pixel(result, x, y)
        if affected.contains(CGPoint(x: x, y: y)) {
          changedInside = changedInside || changed
        } else {
          XCTAssertFalse(changed, "mosaic leaked outside its rectangle at (\(x), \(y))")
        }
      }
    }
    XCTAssertTrue(changedInside)
  }

  @MainActor
  func testMosaicClipsAtSelectionEdge() throws {
    let source = checkerboard(width: 40, height: 40)
    let bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
    let mark = Mark(tool: .mosaic, a: CGPoint(x: -20, y: 30), b: CGPoint(x: 12, y: 60))
    let result = try XCTUnwrap(
      CaptureRenderer.render(source: source, selection: bounds, bounds: bounds, marks: [mark]))

    XCTAssertNotEqual(pixel(source, 5, 5), pixel(result, 5, 5))
    XCTAssertEqual(pixel(source, 13, 5), pixel(result, 13, 5))
    XCTAssertEqual(pixel(source, 5, 10), pixel(result, 5, 10))
  }

  @MainActor
  func testMultipleMosaicRegionsDoNotAlterGapBetweenThem() throws {
    let source = checkerboard(width: 96, height: 48)
    let bounds = CGRect(x: 0, y: 0, width: 96, height: 48)
    let marks = [
      Mark(tool: .mosaic, a: CGPoint(x: 4, y: 4), b: CGPoint(x: 28, y: 36)),
      Mark(tool: .mosaic, a: CGPoint(x: 68, y: 8), b: CGPoint(x: 92, y: 40)),
    ]
    let result = try XCTUnwrap(
      CaptureRenderer.render(source: source, selection: bounds, bounds: bounds, marks: marks))

    XCTAssertNotEqual(pixel(source, 12, 12), pixel(result, 12, 12))
    XCTAssertNotEqual(pixel(source, 76, 16), pixel(result, 76, 16))
    for y in 0..<48 {
      for x in 28..<68 {
        XCTAssertEqual(pixel(source, x, y), pixel(result, x, y),
          "separate mosaic regions changed their gap at (\(x), \(y))")
      }
    }
  }

  @MainActor
  func testBottomMosaicSamplesBottomPixelsInsteadOfMirroredTop() throws {
    let source = horizontalBands(width: 40, height: 40)
    let bounds = CGRect(x: 0, y: 0, width: 40, height: 40)
    let mark = Mark(tool: .mosaic, a: CGPoint(x: 0, y: 0), b: CGPoint(x: 24, y: 12))
    let result = try XCTUnwrap(
      CaptureRenderer.render(source: source, selection: bounds, bounds: bounds, marks: [mark]))

    // The visual bottom is blue and appears in the bottom rows of the encoded image. A missing
    // CGImage/CGContext y conversion replaces this with red pixels sampled from the visual top.
    let color = NSBitmapImageRep(cgImage: result).colorAt(x: 10, y: 35)?
      .usingColorSpace(.deviceRGB)
    XCTAssertNotNil(color)
    XCTAssertGreaterThan(color?.blueComponent ?? 0, color?.redComponent ?? 1)
  }

  @MainActor
  func testUndoRedoOperatesOnActualAnnotationHistory() throws {
    let cg = try fixtureImage()
    let overlay = Overlay(
      image: NSImage(cgImage: cg, size: CGSize(width: 900, height: 240)), cg: cg, mode: .capture,
      done: {})
    overlay.marks = [Mark(tool: .arrow, a: .zero, b: CGPoint(x: 40, y: 40))]
    overlay.undoMark()
    XCTAssertEqual(overlay.marks.count, 0)
    overlay.redoMark()
    XCTAssertEqual(overlay.marks.count, 1)
    XCTAssertEqual(overlay.marks[0].tool, .arrow)
  }

  private func checkerboard(width: Int, height: Int) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for y in 0..<height {
      for x in 0..<width {
        let light = (x + y).isMultiple(of: 2)
        context.setFillColor(light
          ? CGColor(red: 0.95, green: 0.25, blue: 0.15, alpha: 1)
          : CGColor(red: 0.1, green: 0.75, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
      }
    }
    return context.makeImage()!
  }

  private func horizontalBands(width: Int, height: Int) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for y in 0..<height {
      for x in 0..<width {
        let variation = CGFloat((x + y).isMultiple(of: 2) ? 0.12 : 0)
        context.setFillColor(y < height / 2
          ? CGColor(red: variation, green: 0.15, blue: 0.8 + variation, alpha: 1)
          : CGColor(red: 0.8 + variation, green: 0.15, blue: variation, alpha: 1))
        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
      }
    }
    return context.makeImage()!
  }

  private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> UInt32 {
    let bitmap = NSBitmapImageRep(cgImage: image)
    let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) ?? .clear
    return UInt32((color.redComponent * 255).rounded()) << 24
      | UInt32((color.greenComponent * 255).rounded()) << 16
      | UInt32((color.blueComponent * 255).rounded()) << 8
      | UInt32((color.alphaComponent * 255).rounded())
  }
}
