import CoreGraphics
import XCTest
@testable import ScreenPin

@MainActor
final class AgentCaptureFrontmostTests: XCTestCase {
  private func record(_ id: CGWindowID, pid: pid_t, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
    [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
      kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha]
  }

  func testOnlyTheActiveApplicationsFrontNormalWindowHasFocus() throws {
    let order = [record(3, pid: 300), record(7, pid: 99, layer: 3),
      record(8, pid: 99, alpha: 0), record(20, pid: 99), record(10, pid: 99)]
    let focused = AgentCapture.frontmostWindowID(in: order, activePID: 99)
    XCTAssertEqual(focused, 20)
    XCTAssertTrue(try AgentCapture.windowFocus(id: 20, frontmost: focused, required: true))
    // A token remains bound to its actual window if another window has since gained focus.
    XCTAssertFalse(try AgentCapture.windowFocus(id: 10, frontmost: focused, required: false))
    XCTAssertFalse(try AgentCapture.windowFocus(id: 3, frontmost: focused, required: false))
    XCTAssertThrowsError(try AgentCapture.windowFocus(id: 10, frontmost: focused, required: true))
    XCTAssertNil(AgentCapture.frontmostWindowID(in: order, activePID: nil))
    XCTAssertNil(AgentCapture.frontmostWindowID(in: order, activePID: 101))
  }

  func testIneligibleFrontWindowNeverRedirectsToAnUnderlyingWindow() {
    let order = [record(41, pid: 99), record(42, pid: 99), record(5, pid: 100)]
    let focused = AgentCapture.frontmostWindowID(in: order, activePID: 99)
    let grantIDs: [CGWindowID] = [42, 5]
    XCTAssertEqual(focused, 41)
    XCTAssertNil(grantIDs.first(where: { $0 == focused }))
  }

  func testExplicitTargetKeepsItsKindAndActualFocusWithoutAWindowTitle() throws {
    let image = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let frame = CGRect(x: 20, y: 30, width: 8, height: 8)
    let window = AgentCapture.Result(image: image, frame: frame, scale: 1,
      kind: .window, name: nil, application: "Example", isFrontmost: false)
    let target = try XCTUnwrap(window.target)
    XCTAssertNil(target.name)
    XCTAssertEqual(target.kind, .window)
    XCTAssertFalse(target.isFrontmost)
    let single = AgentCapture.Result(image: image, frame: frame, scale: 1, kind: .display, isFrontmost: true)
    XCTAssertEqual(single.target?.isFrontmost, true)
    XCTAssertNil(AgentCapture.Result(image: image, frame: frame, scale: 1).target)
  }

  func testCurrentDisplayFollowsPointerIncludingMirrorsAndDisplayGaps() {
    let main = DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 600, height: 300), scale: 2)
    let mirror = DisplayGeometry(id: 2, frame: main.frame, scale: 1)
    let left = DisplayGeometry(id: 3, frame: CGRect(x: -500, y: 40, width: 500, height: 200), scale: 1)
    let displays = [main, mirror, left]
    XCTAssertEqual(AgentCapture.currentDisplay(in: displays, pointer: CGPoint(x: 100, y: 100))?.id, main.id)
    XCTAssertEqual(AgentCapture.currentDisplay(in: displays, pointer: CGPoint(x: -1, y: 100))?.id, left.id)
    XCTAssertNil(AgentCapture.currentDisplay(in: displays, pointer: CGPoint(x: -50, y: 1)))
  }
}
