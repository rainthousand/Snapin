import XCTest
import SnapinAgentProtocol
@testable import SnapinMCP

final class MCPTextAnnotationTests: XCTestCase {
  func testUnsupportedBrokerDoesNotReceiveTextEdit() throws {
    let input = EditCaptureRequest(captureID: "a", action: .annotateText,
      textTarget: .init(id: "match", kind: .rect, query: "921878"))
    var sent = [AgentMethod]()
    XCTAssertThrowsError(try MCPServer.editCapture(input) { payload in
      sent.append(payload.method)
      return .screenStatus(.init(appVersion: "1.1.4", permission: .granted, broker: .ready, capabilities: ["edit_capture"]))
    }) { XCTAssertEqual(($0 as? AgentError)?.code, .unavailable) }
    XCTAssertEqual(sent, [.screenStatus])
  }
}
