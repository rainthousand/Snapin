import AppKit
import XCTest
@testable import ScreenPin

final class AgentWorkflowIntegrationTests: XCTestCase {
  func testConnectionDiagnosticDoesNotClaimClientRefresh() throws {
    let data = Data(#"{"broker":"ready","permission":"granted","appVersion":"0.12.0","diagnostics":[]}"#.utf8)
    let message = try CodexIntegration.diagnosticMessage(data, exitCode: 0)
    XCTAssertTrue(message.contains("0.12.0"))
    XCTAssertTrue(message.contains("不代表旧会话已刷新"))
  }

  func testDiagnosticSeparatesPermissionAndOptIn() throws {
    let permission = Data(#"{"broker":"ready","permission":"denied"}"#.utf8)
    XCTAssertTrue(try CodexIntegration.diagnosticMessage(permission, exitCode: 0).contains("屏幕录制权限"))
    let disabled = Data(#"{"broker":"consent_required","permission":"granted"}"#.utf8)
    XCTAssertTrue(try CodexIntegration.diagnosticMessage(disabled, exitCode: 0).contains("本地 Agent"))
    XCTAssertThrowsError(try CodexIntegration.diagnosticMessage(Data(), exitCode: 0))
    let error = Data(#"{"error":{"code":"UNAVAILABLE"}}"#.utf8)
    XCTAssertThrowsError(try CodexIntegration.diagnosticMessage(error, exitCode: 0))
  }

  @MainActor func testAgentScrollingDeniedDoesNotLeavePendingCallbacks() {
    var requests = 0, cancellations = 0, selections = 0
    let controller = CaptureController(hasPermission: { false }, requestPermission: { requests += 1 })
    controller.beginAgentScrollingSelection(selected: { _, _ in selections += 1 },
      cancelled: { cancellations += 1 })
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(cancellations, 1)
    XCTAssertEqual(selections, 0)
    controller.cancel()
    XCTAssertEqual(cancellations, 1)
    XCTAssertFalse(controller.isCapturePending)
  }

  @MainActor func testAgentScrollingEscapeCancelsOnlyOnce() {
    var cancellations = 0
    let controller = CaptureController(captureOperation: { _ in
      try await Task.sleep(for: .seconds(5)); return []
    }, hasPermission: { true })
    controller.beginAgentScrollingSelection(selected: { _, _ in XCTFail("Unexpected selection") },
      cancelled: { cancellations += 1 })
    controller.cancel(); controller.cancel()
    XCTAssertEqual(cancellations, 1)
    XCTAssertFalse(controller.isCapturePending)
  }
}
