import CoreGraphics
import CoreImage
import XCTest
@testable import ScreenPin

final class CaptureOptionsTests: XCTestCase {
  func testOptionsRejectUnsupportedDelayAndInvalidConstraints() {
    let invalid = CaptureOptions(delaySeconds: 7, aspectRatio: -.infinity,
      exactPixelSize: CGSize(width: 0, height: 100))
    XCTAssertEqual(invalid.delaySeconds, 0)
    XCTAssertNil(invalid.aspectRatio)
    XCTAssertNil(invalid.exactPixelSize)
    XCTAssertEqual(CaptureOptions(delaySeconds: 10).delaySeconds, 10)
  }

  func testFixedRatioWorksInEveryDragDirectionAndClipsToBounds() {
    let bounds = CGRect(x: 0, y: 0, width: 300, height: 200)
    for point in [CGPoint(x: 290, y: 190), CGPoint(x: 10, y: 10),
      CGPoint(x: 290, y: 10), CGPoint(x: 10, y: 190)] {
      let rect = SelectionConstraint.rectangle(
        from: CGPoint(x: 150, y: 100), to: point, within: bounds, aspectRatio: 16 / 9)
      XCTAssertEqual(rect.width / rect.height, 16 / 9, accuracy: 0.001)
      XCTAssertTrue(bounds.contains(rect))
    }
  }

  func testExactPixelSizeUsesBackingRatioAndStaysInsideCanvas() throws {
    let rect = try XCTUnwrap(SelectionConstraint.exactRectangle(
      pixels: CGSize(width: 800, height: 600), anchoredAt: CGPoint(x: 900, y: 700),
      imagePixels: CGSize(width: 2000, height: 1600),
      within: CGRect(x: 0, y: 0, width: 1000, height: 800)))
    XCTAssertEqual(rect.size, CGSize(width: 400, height: 300))
    XCTAssertEqual(rect.maxX, 1000)
    XCTAssertEqual(rect.maxY, 800)
  }

  func testExactPixelSizeRejectsLargerThanSourceCanvas() {
    XCTAssertNil(SelectionConstraint.exactRectangle(
      pixels: CGSize(width: 4000, height: 3000), anchoredAt: .zero,
      imagePixels: CGSize(width: 2000, height: 1600),
      within: CGRect(x: 0, y: 0, width: 1000, height: 800)))
  }
}

private final class LockedOCRResult: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Result<String, OCRFailure>?
  func set(_ result: Result<String, OCRFailure>) { lock.withLock { value = result } }
  func get() -> Result<String, OCRFailure>? { lock.withLock { value } }
}

final class RecognizedContentTests: XCTestCase {
  func testBarcodePayloadIsReturnedWhenNoTextExists() {
    XCTAssertEqual(RecognizedContent.merge(text: "", codes: ["https://screenpin.app"]),
      "https://screenpin.app")
  }

  func testCodesAreDeduplicatedAndDoNotRepeatOCRText() {
    XCTAssertEqual(RecognizedContent.merge(
      text: "Order 123", codes: ["Order 123", " 5901234123457 ", "5901234123457"]),
      "Order 123\n5901234123457")
  }

  @MainActor
  func testVisionRecognizesGeneratedQRCodeOffMainThread() async throws {
    let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
    filter.setValue(Data("screenpin://local-code".utf8), forKey: "inputMessage")
    let output = try XCTUnwrap(filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)))
    let image = try XCTUnwrap(CIContext().createCGImage(output, from: output.extent))
    let expectation = expectation(description: "QR recognition")
    let result = LockedOCRResult()
    let service = VisionOCRService()
    let operation = service.start(image) { value in result.set(value); expectation.fulfill() }
    _ = operation
    await fulfillment(of: [expectation], timeout: 3)
    XCTAssertEqual(try result.get()?.get(), "screenpin://local-code")
  }
}
