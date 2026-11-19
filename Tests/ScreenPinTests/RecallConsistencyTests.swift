import AppKit
import XCTest
@testable import ScreenPin

final class RecallConsistencyTests: XCTestCase {
  @MainActor func testPendingCopyRecallsDeliveredCoverDespiteLaterCanvasUndo() async throws {
    _ = NSApplication.shared
    RecentCapture.shared.clear()
    defer { RecentCapture.shared.clear() }
    let size = CGSize(width: 180, height: 100)
    let image = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let view = Overlay(image: NSImage(cgImage: image, size: size), cg: image, mode: .capture,
      done: {}, initialSelection: CGRect(origin: .zero, size: size), prepareCopy: { _ in Data([1]) },
      commitCopy: { _ in true }, recordCopy: { _ in })
    let rectangle = Mark(tool: .rect, a: CGPoint(x: 6, y: 6), b: CGPoint(x: 32, y: 32))
    let cover = Mark(tool: .redact, a: CGPoint(x: 40, y: 16), b: CGPoint(x: 85, y: 36))
    view.marks = [rectangle, cover]
    view.copyImage()
    // Keyboard/toolbar edits or AppKit callbacks can run before clipboard commit.
    view.marks = [rectangle]
    for _ in 0..<200 where !view.closed { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(view.closed)
    let entry = try XCTUnwrap(RecentCapture.shared.latest)
    XCTAssertTrue(entry.original === entry.rendered)
    XCTAssertTrue(entry.manifest.marks.isEmpty, "A delivered cover must stay burned into the recalled image")
  }

  @MainActor func testToolbarOutsideEditorNeverBlocksCanvasHitTargets() throws {
    _ = NSApplication.shared
    let size = CGSize(width: 200, height: 120)
    let image = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 154))
    let view = Overlay(image: NSImage(cgImage: image, size: size), cg: image, mode: .capture,
      done: {}, initialSelection: CGRect(origin: .zero, size: size), externalToolbarHost: host)
    XCTAssertFalse(host.subviews.isEmpty)
    XCTAssertTrue(view.controlFrames.isEmpty)
  }
}
