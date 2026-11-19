import AppKit
import XCTest
@testable import ScreenPin

final class PointerHintDamageTests: XCTestCase {
  @MainActor
  private func makeOverlay(_ mode: Mode = .capture) throws -> Overlay {
    let size = CGSize(width: 1200, height: 800)
    let cg = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    return Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: mode, done: {})
  }

  @MainActor
  func testPointerMotionInvalidatesOldAndNewHintIncludingShadow() throws {
    for mode: Mode in [.capture, .ocr, .scroll] {
      let view = try makeOverlay(mode)
      // Near the bottom, the magnifier flips above the pointer and overlaps the hint.
      let old = CGPoint(x: 120, y: 40)
      let next = CGPoint(x: 680, y: 100)
      view.setPointer(old)
      view.needsDisplay = false
      view.setPointer(next)
      // needsToDraw is meaningful only inside AppKit's draw cycle, not in a detached view.
      // Check the exact regions used by setPointer to request partial redraws instead.
      let damage = view.pointerDamageRects(from: old, to: next)
      for point in [old, next] {
        let frame = try XCTUnwrap(view.pointerHintFrame(for: point))
        // The right edge is outside the magnifier footprint; it was never invalidated before.
        XCTAssertTrue(damage.contains { $0.contains(frame.insetBy(dx: -10, dy: -10).intersection(view.bounds)) })
      }
      XCTAssertFalse(damage.contains { $0.contains(CGPoint(x: 20, y: 700)) },
        "Pointer movement must retain partial redraws instead of repainting the entire screen")
    }
  }

  @MainActor
  func testLeavingDisplayClearsClampedHint() throws {
    let view = try makeOverlay()
    let point = CGPoint(x: 1195, y: 795)
    view.setPointer(point)
    let frame = try XCTUnwrap(view.pointerHintFrame(for: point))
    XCTAssertTrue(view.bounds.contains(frame))
    view.needsDisplay = false
    view.setPointer(nil)
    XCTAssertTrue(view.pointerDamageRects(from: point, to: nil).contains { $0.contains(frame) })
  }

  @MainActor
  func testCompletedSelectionHasNoMovingHintDamage() throws {
    let view = try makeOverlay()
    view.sel = CGRect(x: 100, y: 100, width: 300, height: 200)
    view.needsDisplay = false
    view.setPointer(CGPoint(x: 150, y: 150))
    XCTAssertNil(view.pointerHintFrame(for: CGPoint(x: 150, y: 150)))
    XCTAssertFalse(view.needsDisplay)
  }
}
