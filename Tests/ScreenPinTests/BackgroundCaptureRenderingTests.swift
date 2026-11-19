import AppKit
import XCTest

@testable import ScreenPin

/// Synthetic pixels only: no windows, screen capture, history or general pasteboard.
final class BackgroundCaptureRenderingTests: XCTestCase {
  @MainActor
  func testBackgroundRetinaCropMatchesExistingRendererWithoutAnnotations() async throws {
    let source = try fixture()
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    for selection in [CGRect(x: 8, y: 12, width: 280, height: 164),
      CGRect(x: -8, y: 12, width: 200, height: 210)] {
      let expected = try XCTUnwrap(CaptureRenderer.render(
        source: source, selection: selection, bounds: bounds, marks: []))
      let snapshot = CaptureRenderSnapshot(source: source, selection: selection,
        bounds: bounds, marks: [])
      let result = await Task.detached {
        autoreleasepool { (snapshot.render(), Thread.isMainThread) }
      }.value
      XCTAssertFalse(result.1, "The rasterizer must run outside the UI thread")
      let actual = try XCTUnwrap(result.0)
      XCTAssertEqual(actual.width, expected.width)
      XCTAssertEqual(actual.height, expected.height)
      XCTAssertEqual(try pixels(actual), try pixels(expected))
    }
  }

  @MainActor
  func testEveryAnnotationAndCombinedEffectsMatchExistingPixels() async throws {
    let source = try fixture()
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    let selection = CGRect(x: 8, y: 8, width: 280, height: 176)
    let marks = annotations()
    for (index, batch) in (marks.map { [$0] } + [marks]).enumerated() {
      let expected = try XCTUnwrap(CaptureRenderer.render(
        source: source, selection: selection, bounds: bounds, marks: batch))
      let snapshot = CaptureRenderSnapshot(source: source, selection: selection,
        bounds: bounds, marks: batch)
      let rendered = await Task.detached { snapshot.render() }.value
      let actual = try XCTUnwrap(rendered)
      XCTAssertEqual(try pixels(actual), try pixels(expected),
        "Background rasterization changed annotation batch \(index)")
    }
  }

  @MainActor
  func testSnapshotFreezesTextStyleAndGeometryBeforeEditorChanges() async throws {
    let source = try fixture()
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    var marks = annotations()
    let snapshot = CaptureRenderSnapshot(source: source, selection: bounds,
      bounds: bounds, marks: marks)
    let expected = try XCTUnwrap(CaptureRenderer.render(
      source: source, selection: bounds, bounds: bounds, marks: marks))
    marks[0].a = CGPoint(x: 150, y: 150)
    marks[0].style.color = .green
    marks.removeAll()
    let rendered = await Task.detached { snapshot.render() }.value
    XCTAssertEqual(try pixels(XCTUnwrap(rendered)), try pixels(expected))
  }

  @MainActor
  func testConcurrentSnapshotsKeepThreadLocalGraphicsStateAndPixels() async throws {
    let source = try fixture()
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    var results: [Task<(CGImage?, Bool), Never>] = []
    var expectedPixels: [Data] = []
    for index in 0..<6 {
      var marks = annotations()
      marks[0].style.color = NSColor(srgbRed: Double(index) / 6,
        green: 0.25, blue: 0.5, alpha: 1)
      marks.append(Mark(tool: .text, a: CGPoint(x: 30, y: 155),
        b: .zero, text: "Worker \(index)", style: MarkStyle(color: marks[0].style.color)))
      let expected = try XCTUnwrap(CaptureRenderer.render(
        source: source, selection: bounds, bounds: bounds, marks: marks))
      expectedPixels.append(try pixels(expected))
      let snapshot = CaptureRenderSnapshot(source: source, selection: bounds,
        bounds: bounds, marks: marks)
      results.append(Task.detached {
        autoreleasepool {
          let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
          let sentinel = NSGraphicsContext(cgContext: context, flipped: false)
          let previous = NSGraphicsContext.current
          defer { NSGraphicsContext.current = previous }
          NSGraphicsContext.current = sentinel
          let rendered = snapshot.render()
          return (rendered, NSGraphicsContext.current === sentinel)
        }
      })
    }
    for (index, task) in results.enumerated() {
      let (rendered, restoredContext) = await task.value
      XCTAssertTrue(restoredContext, "Worker changed its caller's graphics context")
      XCTAssertEqual(try pixels(XCTUnwrap(rendered)), expectedPixels[index])
    }
  }

  @MainActor
  func testCancelledSnapshotDoesNotRender() async throws {
    let source = try fixture()
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
    let snapshot = CaptureRenderSnapshot(source: source, selection: bounds,
      bounds: bounds, marks: annotations())
    let task = Task.detached {
      while !Task.isCancelled { await Task.yield() }
      return snapshot.render()
    }
    task.cancel()
    let rendered = await task.value
    XCTAssertNil(rendered)
  }

  @MainActor
  private func annotations() -> [Mark] {
    let style = MarkStyle(color: NSColor(srgbRed: 0.8, green: 0.125, blue: 0.25, alpha: 1),
      lineWidth: 3, fontSize: 18, dashed: true, doubleArrow: true, cornerRadius: 9)
    func shape(_ tool: Tool, _ a: CGPoint, _ b: CGPoint, text: String = "",
      points: [CGPoint] = []) -> Mark {
      Mark(tool: tool, a: a, b: b, text: text, style: style, points: points)
    }
    return [
      shape(.rect, CGPoint(x: 15, y: 18), CGPoint(x: 88, y: 68)),
      shape(.roundedRect, CGPoint(x: 90, y: 18), CGPoint(x: 160, y: 68)),
      shape(.ellipse, CGPoint(x: 165, y: 20), CGPoint(x: 225, y: 70)),
      shape(.line, CGPoint(x: 15, y: 78), CGPoint(x: 110, y: 88)),
      shape(.arrow, CGPoint(x: 115, y: 78), CGPoint(x: 210, y: 100)),
      shape(.pen, .zero, .zero,
        points: [CGPoint(x: 15, y: 105), CGPoint(x: 40, y: 120), CGPoint(x: 75, y: 108)]),
      shape(.highlighter, .zero, .zero,
        points: [CGPoint(x: 20, y: 130), CGPoint(x: 130, y: 130)]),
      shape(.number, CGPoint(x: 250, y: 90), .zero, text: "2"),
      shape(.number, .zero, .zero, text: "3",
        points: [CGPoint(x: 235, y: 115), CGPoint(x: 275, y: 145)]),
      shape(.text, CGPoint(x: 20, y: 150), .zero, text: "Snapin 921878"),
      shape(.text, .zero, .zero, text: "中文\nText",
        points: [CGPoint(x: 165, y: 125), CGPoint(x: 225, y: 180)]),
      shape(.mosaic, CGPoint(x: 25, y: 25), CGPoint(x: 65, y: 65)),
      shape(.blur, CGPoint(x: 105, y: 25), CGPoint(x: 150, y: 60)),
      shape(.spotlight, CGPoint(x: 20, y: 20), CGPoint(x: 155, y: 125)),
      shape(.spotlight, CGPoint(x: 95, y: 70), CGPoint(x: 225, y: 160)),
      shape(.highlightArea, CGPoint(x: 155, y: 30), CGPoint(x: 210, y: 60)),
      shape(.redact, CGPoint(x: 32, y: 32), CGPoint(x: 48, y: 48)),
    ]
  }

  private func fixture() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 400,
      bitsPerComponent: 8, bytesPerRow: 640 * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for y in stride(from: 0, to: 400, by: 8) {
      for x in stride(from: 0, to: 640, by: 8) {
        context.setFillColor(CGColor(red: CGFloat((x / 8) % 7) / 6,
          green: CGFloat((y / 8) % 9) / 8, blue: 0.375, alpha: 1))
        context.fill(CGRect(x: x, y: y, width: 8, height: 8))
      }
    }
    return try XCTUnwrap(context.makeImage())
  }

  private func pixels(_ image: CGImage) throws -> Data {
    let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
  }
}
