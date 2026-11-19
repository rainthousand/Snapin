import AppKit
import XCTest

@testable import ScreenPin

final class DesktopGeometryTests: XCTestCase {
  private let primary = DisplayGeometry(
    id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)

  func testUnionIncludesLeftDisplayWithNegativeOrigin() {
    let left = DisplayGeometry(
      id: 2, frame: CGRect(x: -1920, y: -180, width: 1920, height: 1080), scale: 1)
    XCTAssertEqual(
      DesktopGeometry.union([primary, left]), CGRect(x: -1920, y: -180, width: 3360, height: 1080))
  }

  func testUnionIncludesDisplayAbovePrimary() {
    let above = DisplayGeometry(
      id: 3, frame: CGRect(x: 100, y: 900, width: 1280, height: 800), scale: 2)
    XCTAssertEqual(
      DesktopGeometry.union([primary, above]), CGRect(x: 0, y: 0, width: 1440, height: 1700))
  }

  func testUnionUsesLogicalPointsIndependentOfBackingScale() {
    let right = DisplayGeometry(
      id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), scale: 1)
    let sameFrameRetina = DisplayGeometry(id: 2, frame: right.frame, scale: 2)
    XCTAssertEqual(
      DesktopGeometry.union([primary, right]), DesktopGeometry.union([primary, sameFrameRetina]))
    XCTAssertEqual(
      DesktopGeometry.union([primary, right]), CGRect(x: 0, y: 0, width: 3360, height: 1080))
  }

  func testQuartzWindowOnLeftDisplayConvertsToCanvasCoordinates() {
    let canvas = CGRect(x: -1920, y: -180, width: 3360, height: 1080)
    let quartz = CGRect(x: -1800, y: 100, width: 500, height: 300)
    XCTAssertEqual(
      DesktopGeometry.localWindow(quartz, primaryTop: 900, canvas: canvas),
      CGRect(x: 120, y: 680, width: 500, height: 300))
  }

  func testQuartzWindowAbovePrimaryUsesNegativeQuartzY() {
    let canvas = CGRect(x: 0, y: 0, width: 1440, height: 1700)
    let quartz = CGRect(x: 200, y: -600, width: 500, height: 300)
    XCTAssertEqual(
      DesktopGeometry.localWindow(quartz, primaryTop: 900, canvas: canvas),
      CGRect(x: 200, y: 1200, width: 500, height: 300))
  }

  func testWindowClipsAtCanvasEdges() {
    let canvas = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let quartz = CGRect(x: -100, y: -100, width: 500, height: 300)
    XCTAssertEqual(
      DesktopGeometry.localWindow(quartz, primaryTop: 900, canvas: canvas),
      CGRect(x: 0, y: 700, width: 400, height: 200))
  }

  func testNonintersectingWindowIsNullAndEmptyDisplayUnionIsNull() {
    let canvas = CGRect(x: 0, y: 0, width: 1440, height: 900)
    XCTAssertTrue(
      DesktopGeometry.localWindow(
        CGRect(x: 2000, y: 100, width: 300, height: 300), primaryTop: 900, canvas: canvas
      ).isNull)
    XCTAssertTrue(DesktopGeometry.union([]).isNull)
  }
}
