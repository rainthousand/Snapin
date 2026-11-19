import CoreGraphics
import Darwin
import XCTest
import SnapinAgentProtocol
@testable import ScreenPin

final class AgentSmartCaptureTests: XCTestCase {
  private func block(_ text: String, x: Double) -> OCRBlock {
    OCRBlock(text: text, confidence: 0.9,
      boundingBoxPixels: RectValue(x: x, y: 20, width: 80, height: 16))
  }
  func testDuplicateTextReturnsTruthfulLineBoxesNotFabricatedSubstringCoordinates() throws {
    let blocks = [block("点击提交", x: 10), block("提交", x: 100), block("取消", x: 200)]
    let result = try AgentTextMatcher.find(FindTextRequest(captureID: "id", query: "提交"),
      document: OCRDocument(text: "", blocks: blocks), revision: 2, width: 400, height: 200)
    XCTAssertEqual(result.matches, Array(blocks.prefix(2)))
    XCTAssertEqual(result.totalMatches, 2); XCTAssertFalse(result.truncated)
    XCTAssertTrue(result.untrustedVisualContent)
    XCTAssertEqual(result.boundsKind, "recognized_line")
    XCTAssertEqual(result.coordinateSpace, "returned_image_pixels_top_left")
  }
  func testCaseExactMissingAndBoundedMatches() throws {
    let blocks = [block("Submit", x: 0), block("submit", x: 90), block("Submit now", x: 180)]
    let document = OCRDocument(text: "", blocks: blocks)
    let limited = try AgentTextMatcher.find(FindTextRequest(captureID: "id", query: "SUBMIT",
      maximumMatches: 1), document: document, revision: 0, width: 400, height: 200)
    XCTAssertEqual(limited.totalMatches, 3); XCTAssertEqual(limited.matches.count, 1)
    XCTAssertTrue(limited.truncated)
    let exact = try AgentTextMatcher.find(FindTextRequest(captureID: "id", query: "Submit",
      match: .exact, caseSensitive: true), document: document, revision: 0, width: 400, height: 200)
    XCTAssertEqual(exact.matches, [blocks[0]])
    let empty = try AgentTextMatcher.find(FindTextRequest(captureID: "id", query: "missing"),
      document: document, revision: 0, width: 400, height: 200)
    XCTAssertTrue(empty.matches.isEmpty); XCTAssertEqual(empty.totalMatches, 0)
  }
  func testTextSampleKeepsTheOCRFrameAtReturnedSizeAndSkipsNonMatches() async throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 400,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let loading = try XCTUnwrap(context.makeImage())
    let options = TextCaptureOptions(query: "Done", match: .exact)
    let noMatch = try await AgentTextSample.recognize(loading, limit: 400, options: options) { _ in
      OCRDocument(text: "Loading", blocks: [])
    }
    XCTAssertNil(noMatch)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
    let matching = try XCTUnwrap(context.makeImage())
    let value = try await AgentTextSample.recognize(matching, limit: 400, options: options) { pixels in
      let line = OCRBlock(text: "DONE", confidence: 1, boundingBoxPixels: RectValue(
        x: Double(pixels.width) - 40, y: Double(pixels.height) - 20, width: 40, height: 20))
      return OCRDocument(text: line.text, blocks: [line])
    }
    let sample = try XCTUnwrap(value)
    XCTAssertEqual(sample.image.width, 400); XCTAssertEqual(sample.image.height, 200)
    XCTAssertEqual(sample.matches.first?.boundingBoxPixels, RectValue(x: 360, y: 180, width: 40, height: 20))
    let encoded = try AgentImageProcessor.encode(sample.image, ocr: nil)
    XCTAssertNil(encoded.ocr)
    XCTAssertEqual(try AgentImageProcessor.process(matching, maximumDimension: 400, includeOCR: false).png, encoded.png)
    XCTAssertNotEqual(try AgentImageProcessor.process(loading, maximumDimension: 400, includeOCR: false).png, encoded.png)
  }

  @MainActor
  func testRecognizedFrameCanEncodePastTextDeadlineButLateMatchIsRejected() async throws {
    let interval = Duration.milliseconds(60)
    let start = ContinuousClock.now
    let gate = AgentTextWaitDeadline(timeout: interval, now: start)
    var timeoutFired = false
    gate.arm { timeoutFired = true }
    try gate.confirmMatch(now: start.advanced(by: .milliseconds(59)))
    try await Task.sleep(for: .milliseconds(80))
    XCTAssertFalse(timeoutFired, "The OCR timer must no longer race image delivery")
    let late = AgentTextWaitDeadline(timeout: interval, now: start)
    XCTAssertThrowsError(try late.confirmMatch(now: start.advanced(by: interval))) {
      XCTAssertEqual(($0 as? AgentError)?.details?["reason"], .string("text_wait_timeout"))
    }
  }

  func testQuietRequiresRealElapsedTimeAndRejectsRepeatedTimestamp() {
    var detector = AgentStabilityDetector()
    let signal = [UInt8](repeating: 100, count: 100)
    XCTAssertFalse(detector.observe(signal, timestamp: 1, quietMilliseconds: 500))
    XCTAssertFalse(detector.observe(signal, timestamp: 1, quietMilliseconds: 500))
    XCTAssertFalse(detector.observe(signal, timestamp: 1.25, quietMilliseconds: 500))
    XCTAssertTrue(detector.observe(signal, timestamp: 1.5, quietMilliseconds: 500))
  }
  func testContinuouslyChangingAndAccumulatedSlowChangesNeverLookQuiet() {
    var detector = AgentStabilityDetector()
    for index in 0..<41 {
      let signal = [UInt8](repeating: UInt8(index), count: 100)
      XCTAssertFalse(detector.observe(signal, timestamp: Double(index) / 4, quietMilliseconds: 500))
    }
  }
  func testChangeResetsQuietRunAndDimensionChangeCannotPass() {
    var detector = AgentStabilityDetector()
    XCTAssertFalse(detector.observe([0, 0], timestamp: 0, quietMilliseconds: 500))
    XCTAssertFalse(detector.observe([255, 255], timestamp: 0.5, quietMilliseconds: 500))
    XCTAssertFalse(detector.observe([255], timestamp: 1, quietMilliseconds: 500))
    XCTAssertTrue(detector.observe([255], timestamp: 1.5, quietMilliseconds: 500))
  }
  func testSocketDisconnectDetectsOnlyPeerClosureWithoutConsumingData() throws {
    var descriptors: [Int32] = [0, 0]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    defer { close(descriptors[0]); close(descriptors[1]) }
    XCTAssertFalse(AgentSocketDisconnect.hasDisconnected(descriptors[0]))
    var byte: UInt8 = 42
    XCTAssertEqual(write(descriptors[1], &byte, 1), 1)
    XCTAssertFalse(AgentSocketDisconnect.hasDisconnected(descriptors[0]))
    var readByte: UInt8 = 0
    XCTAssertEqual(read(descriptors[0], &readByte, 1), 1)
    XCTAssertEqual(readByte, 42)
    shutdown(descriptors[1], SHUT_RDWR)
    XCTAssertTrue(AgentSocketDisconnect.hasDisconnected(descriptors[0]))
  }
}
