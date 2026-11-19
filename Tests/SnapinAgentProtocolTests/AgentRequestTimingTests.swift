import Foundation
import XCTest
@testable import SnapinAgentProtocol

final class AgentRequestTimingTests: XCTestCase {
  func testEveryRequestKeepsOperationBeforeServerReplyBeforeClientResponse() {
    for item in cases {
      let operation = AgentRequestTiming.operationTimeout(for: item.payload)
      let server = AgentRequestTiming.serverReplyTimeout(for: item.payload)
      let client = AgentRequestTiming.clientResponseTimeout(for: item.payload)
      XCTAssertEqual(operation, item.operation, item.name)
      XCTAssertEqual(server, item.server, item.name)
      XCTAssertEqual(client, item.client, item.name)
      XCTAssertLessThan(operation, UInt64(server), item.name)
      XCTAssertLessThan(server, client, item.name)
      XCTAssertGreaterThanOrEqual(UInt64(server) - operation, 5, item.name)
      XCTAssertGreaterThanOrEqual(client - server, 5, item.name)
    }
  }

  func testInteractiveCaptureAndExportHaveLongerDeadlinesWithoutExtendingCopyPinOrEdit() {
    XCTAssertEqual(AgentRequestTiming.operationTimeout(for: .capture(
      CaptureRequest(target: .userSelection, purpose: "test selection"))), 65)
    XCTAssertEqual(AgentRequestTiming.operationTimeout(for: .capture(
      CaptureRequest(target: .userScrolling, purpose: "test scrolling"))), 125)
    XCTAssertEqual(AgentRequestTiming.operationTimeout(for: .deliverCapture(
      DeliverCaptureRequest(captureID: captureID, action: .export))), 125)
    for action: CaptureDeliveryAction in [.copy, .pin, .edit] {
      let request = AgentRequestPayload.deliverCapture(
        DeliverCaptureRequest(captureID: captureID, action: action))
      XCTAssertEqual(AgentRequestTiming.operationTimeout(for: request), 20)
    }
  }

  func testPayloadRoundTripKeepsTheSameTimeoutPolicy() throws {
    for item in cases {
      let decoded = try JSONDecoder().decode(AgentRequestPayload.self,
        from: JSONEncoder().encode(item.payload))
      XCTAssertEqual(AgentRequestTiming.operationTimeout(for: decoded), item.operation, item.name)
      XCTAssertEqual(AgentRequestTiming.serverReplyTimeout(for: decoded), item.server, item.name)
      XCTAssertEqual(AgentRequestTiming.clientResponseTimeout(for: decoded), item.client, item.name)
    }
  }

  private let captureID = "00000000-0000-0000-0000-000000000001"

  private struct Case {
    let name: String
    let payload: AgentRequestPayload
    let operation: UInt64
    let server: Int
    let client: Int
    init(_ name: String, _ payload: AgentRequestPayload,
      operation: UInt64 = 20, server: Int = 75, client: Int = 80)
    {
      self.name = name; self.payload = payload
      self.operation = operation; self.server = server; self.client = client
    }
  }

  private var cases: [Case] {
    [
      Case("status", .screenStatus),
      Case("list targets", .listCaptureTargets(ListCaptureTargetsRequest())),
      Case("frontmost window", .capture(CaptureRequest(target: .frontmostWindow, purpose: "test"))),
      Case("current display", .capture(CaptureRequest(target: .currentDisplay, purpose: "test"))),
      Case("all displays", .capture(CaptureRequest(target: .allDisplays, purpose: "test"))),
      Case("token target", .capture(CaptureRequest(target: .target(token: "opaque-target"), purpose: "test"))),
      Case("region", .capture(CaptureRequest(target: .region(displayToken: "opaque-display",
        rect: RectValue(x: -320, y: 0, width: 320, height: 240), coordinateSpace: .screenPoints), purpose: "test"))),
      Case("OCR", .capture(CaptureRequest(target: .currentDisplay, purpose: "test", includeOCR: true))),
      Case("user selection", .capture(CaptureRequest(target: .userSelection, purpose: "test")), operation: 65),
      Case("user scrolling", .capture(CaptureRequest(target: .userScrolling, purpose: "test")),
        operation: 125, server: 130, client: 135),
      Case("last capture", .getLastCapture(GetLastCaptureRequest())),
      Case("last capture with OCR", .getLastCapture(GetLastCaptureRequest(includeOCR: true))),
      Case("undo", .editCapture(EditCaptureRequest(captureID: captureID, action: .undo))),
      Case("redo", .editCapture(EditCaptureRequest(captureID: captureID, action: .redo))),
      Case("process compare", .processCapture(ProcessCaptureRequest(action: .compare,
        captureIDs: [captureID, "00000000-0000-0000-0000-000000000002"]))),
      Case("deliver copy", .deliverCapture(DeliverCaptureRequest(captureID: captureID, action: .copy))),
      Case("deliver pin", .deliverCapture(DeliverCaptureRequest(captureID: captureID, action: .pin))),
      Case("deliver edit", .deliverCapture(DeliverCaptureRequest(captureID: captureID, action: .edit))),
      Case("deliver export", .deliverCapture(DeliverCaptureRequest(captureID: captureID, action: .export)),
        operation: 125, server: 130, client: 135),
    ]
  }
}
