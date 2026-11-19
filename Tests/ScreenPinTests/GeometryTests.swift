import XCTest

@testable import ScreenPin

final class GeometryTests: XCTestCase {
  func testSelectionNormalizesReverseDrag() {
    let a = CGPoint(x: 90, y: 80)
    let b = CGPoint(x: 10, y: 20)
    let r = SelectionGeometry.rectangle(
      from: a, to: b, within: CGRect(x: 0, y: 0, width: 200, height: 200))
    XCTAssertEqual(r, CGRect(x: 10, y: 20, width: 80, height: 60))
  }
  func testPixelCropFlipsYAndClampsToScreen() {
    let result = SelectionGeometry.pixels(
      for: CGRect(x: -10, y: 20, width: 60, height: 30),
      in: CGRect(x: 0, y: 0, width: 100, height: 100), imageSize: CGSize(width: 200, height: 200))
    XCTAssertEqual(result, CGRect(x: 0, y: 100, width: 100, height: 60))
  }
  func testEmptyOrOffscreenSelectionIsRejected() {
    let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
    XCTAssertNil(SelectionGeometry.pixels(for: .zero, in: bounds, imageSize: bounds.size))
    XCTAssertNil(
      SelectionGeometry.pixels(
        for: CGRect(x: 300, y: 300, width: 20, height: 20), in: bounds, imageSize: bounds.size))
  }
}
