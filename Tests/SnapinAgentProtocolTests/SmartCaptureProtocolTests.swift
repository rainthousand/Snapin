import Foundation
import XCTest
@testable import SnapinAgentProtocol

final class SmartCaptureProtocolTests: XCTestCase {
  func testOldCaptureDefaultsKeepPixelsAndNoWait() throws {
    let request = try JSONDecoder().decode(CaptureRequest.self,
      from: Data(#"{"purpose":"verify"}"#.utf8))
    XCTAssertFalse(request.textOnly); XCTAssertNil(request.waitForStable); XCTAssertNil(request.waitForText)
    XCTAssertEqual(try JSONDecoder().decode(CaptureRequest.self,
      from: JSONEncoder().encode(request)), request)
  }
  func testSmartCaptureRoundTripAndValidation() throws {
    let input = CaptureRequest(purpose: "verify", textOnly: true,
      waitForStable: StableCaptureOptions(quietMilliseconds: 750, timeoutMilliseconds: 2000))
    XCTAssertEqual(try JSONDecoder().decode(CaptureRequest.self,
      from: JSONEncoder().encode(input)), input)
    for options in [StableCaptureOptions(quietMilliseconds: 0),
      StableCaptureOptions(quietMilliseconds: 1000, timeoutMilliseconds: 1000),
      StableCaptureOptions(timeoutMilliseconds: 10001)] {
      XCTAssertThrowsError(try options.validate())
    }
  }
  func testTextWaitWireDefaultsAndRejectsIncompatibleTargetsAndWaits() throws {
    let decoded = try JSONDecoder().decode(CaptureRequest.self,
      from: Data(#"{"purpose":"verify","wait_for_text":{"query":"构建成功"}}"#.utf8))
    XCTAssertEqual(decoded.waitForText, TextCaptureOptions(query: "构建成功"))
    XCTAssertEqual(try JSONDecoder().decode(CaptureRequest.self, from: JSONEncoder().encode(decoded)), decoded)
    var request = decoded
    request.waitForStable = StableCaptureOptions()
    XCTAssertThrowsError(try request.validateWaitOptions())
    request.waitForStable = nil
    for target: CaptureTarget in [.userScrolling, .userSelection] {
      request.target = target
      XCTAssertThrowsError(try JSONDecoder().decode(CaptureRequest.self, from: JSONEncoder().encode(request)))
    }
    for options in [TextCaptureOptions(query: ""), TextCaptureOptions(query: "  "),
      TextCaptureOptions(query: String(repeating: "x", count: 241)),
      TextCaptureOptions(query: "x", timeoutMilliseconds: 999),
      TextCaptureOptions(query: "x", timeoutMilliseconds: 10_001)] {
      XCTAssertThrowsError(try options.validate())
    }
  }

  func testFindTextEnvelopeRoundTripAndBounds() throws {
    let input = FindTextRequest(captureID: "capture-1", query: "提交", maximumMatches: 2)
    let payload = AgentRequestPayload.findText(input)
    XCTAssertEqual(try JSONDecoder().decode(AgentRequestPayload.self,
      from: JSONEncoder().encode(payload)), payload)
    XCTAssertEqual(payload.method, .findText)
    for request in [FindTextRequest(captureID: "../x", query: "ok"),
      FindTextRequest(captureID: "x", query: "   "),
      FindTextRequest(captureID: "x", query: "ok", maximumMatches: 101)] {
      XCTAssertThrowsError(try request.validate())
    }
    let result = AgentResultPayload.findText(FindTextResult(captureID: "capture-1",
      revision: 0, imageSizePixels: SizeValue(width: 640, height: 360), matches: [], totalMatches: 0))
    XCTAssertEqual(try JSONDecoder().decode(AgentResultPayload.self,
      from: JSONEncoder().encode(result)), result)
  }
}
