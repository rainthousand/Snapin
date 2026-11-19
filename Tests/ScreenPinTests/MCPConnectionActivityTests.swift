import Foundation
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

final class MCPConnectionActivityTests: XCTestCase {
  private func client(version: String = "1.0.3", transport: AgentClientIdentity.Transport? = .direct,
    toolset: String? = "3") -> AgentClientIdentity {
    AgentClientIdentity(name: "SECRET CLIENT", version: version, processIdentifier: 12345,
      transport: transport, toolsetVersion: toolset)
  }

  @MainActor func testNoRequestOrOnlyInstalledComponentHealthCheckNeverMeansConnected() {
    let activity = MCPConnectionActivity()
    let before = activity.snapshot(uptime: 100)
    XCTAssertEqual(before.state, .notObserved)
    XCTAssertTrue(before.message(installedVersion: "1.0.3").contains("尚未收到"))
    XCTAssertFalse(before.message(installedVersion: "1.0.3").contains("已连接"))
    activity.record(client: client(), payload: .screenStatus, uptime: 100)
    XCTAssertEqual(activity.snapshot(uptime: 110), before)
  }

  @MainActor func testHealthCheckDoesNotRefreshOrReplaceRealClientActivity() {
    let activity = MCPConnectionActivity()
    activity.record(client: client(version: "1.0.1", transport: nil, toolset: nil),
      payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 100)
    activity.record(client: client(), payload: .screenStatus, uptime: 500)
    activity.record(client: client(transport: .installedHelperRelay), payload: .screenStatus, uptime: 501)
    let snapshot = activity.snapshot(uptime: 510)
    XCTAssertEqual(snapshot.ageSeconds, 410)
    XCTAssertEqual(snapshot.helperVersion, "1.0.1")
    XCTAssertEqual(snapshot.transport, .legacyUnknown)
  }

  @MainActor func testRelayedNewHelperNeverClaimsOriginalClientToolsAreCurrent() {
    let activity = MCPConnectionActivity()
    activity.record(client: client(transport: .installedHelperRelay),
      payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 100)
    let snapshot = activity.snapshot(uptime: 101)
    XCTAssertEqual(snapshot.transport, .relay)
    let message = snapshot.message(installedVersion: "1.0.3")
    XCTAssertTrue(message.contains("转接"))
    XCTAssertTrue(message.contains("重新连接"))
    XCTAssertFalse(message.contains("已刷新"))
    XCTAssertFalse(message.contains("已连接"))
  }

  @MainActor func testSameVersionDirectRequestMeansOnlyRecentRequestNotLiveConnectionOrFreshCatalog() {
    let activity = MCPConnectionActivity()
    activity.record(client: client(), payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 100)
    let snapshot = activity.snapshot(uptime: 170)
    XCTAssertEqual(snapshot.state, .recent)
    XCTAssertEqual(snapshot.ageSeconds, 70)
    let message = snapshot.message(installedVersion: "1.0.3")
    XCTAssertTrue(message.contains("1 分钟前"))
    XCTAssertTrue(message.contains("以客户端为准"))
    XCTAssertFalse(message.contains("已连接"))
    XCTAssertFalse(message.contains("已刷新"))
  }

  @MainActor func testOldVersionAndExpiredRequestsHaveSpecificBoundedFeedback() {
    let activity = MCPConnectionActivity()
    activity.record(client: client(version: "1.0.2"),
      payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 100)
    XCTAssertTrue(activity.snapshot(uptime: 101).message(installedVersion: "1.0.3").contains("旧版"))
    let expired = activity.snapshot(uptime: 100_000)
    XCTAssertEqual(expired.state, .expired)
    XCTAssertEqual(expired.ageSeconds, 600)
    XCTAssertTrue(expired.message(installedVersion: "1.0.3").contains("未收到"))
    XCTAssertFalse(expired.message(installedVersion: "1.0.3").contains("在线"))
    XCTAssertEqual(activity.snapshot(uptime: .infinity).ageSeconds, 600)
    XCTAssertEqual(activity.snapshot(uptime: -1).state, .expired)
  }

  @MainActor func testFeedbackAndExportDiscardAllRawIdentityAndPayloadContent() throws {
    let activity = MCPConnectionActivity()
    activity.record(client: client(version: "SECRET VERSION", toolset: "SECRET TOOLSET"),
      payload: .capture(CaptureRequest(target: .frontmostWindow, purpose: "SECRET PURPOSE /tmp/secret")), uptime: 100)
    let snapshot = activity.snapshot(uptime: 101)
    XCTAssertNil(snapshot.helperVersion)
    XCTAssertNil(snapshot.toolsetVersion)
    let output = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
    for secret in ["SECRET", "12345", "tmp", "processIdentifier", "purpose", "uptime"] {
      XCTAssertFalse(output.contains(secret), secret)
    }
    XCTAssertFalse(snapshot.message(installedVersion: "1.0.3").contains("SECRET"))
    activity.record(client: client(), payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: .nan)
    XCTAssertEqual(activity.snapshot(uptime: 101), snapshot)
  }

  func testComponentDiagnosticKeepsPermissionAndLockRecoveryWithoutActivityText() throws {
    let healthy = Data(#"{"broker":"ready","permission":"granted","appVersion":"1.0.3","helperVersion":"1.0.3"}"#.utf8)
    let message = try CodexIntegration.diagnosticMessage(healthy, exitCode: 0)
    XCTAssertTrue(message.contains("已安装组件正常"))
    XCTAssertFalse(message.contains("客户端请求"))
    XCTAssertTrue(message.contains("不代表旧会话已刷新"))
    let denied = Data(#"{"broker":"ready","permission":"denied"}"#.utf8)
    let deniedMessage = try CodexIntegration.diagnosticMessage(denied, exitCode: 0)
    XCTAssertTrue(deniedMessage.contains("屏幕录制权限"))
    XCTAssertFalse(deniedMessage.contains("转接"))
    let locked = Data(#"{"error":{"code":"UNAVAILABLE","details":{"reason":"screen_session_locked"}}}"#.utf8)
    let lockedMessage = try CodexIntegration.diagnosticMessage(locked, exitCode: 1)
    XCTAssertTrue(lockedMessage.contains("无需重新授权"))
    XCTAssertFalse(lockedMessage.contains("转接"))
  }

  @MainActor func testRetainedDiagnosticCannotContradictLiveActivityAfterArrivalOrExpiry() throws {
    let activity = MCPConnectionActivity()
    let healthy = Data(#"{"broker":"ready","permission":"granted","appVersion":"1.0.3","helperVersion":"1.0.3"}"#.utf8)
    // A user checks the components before a client has made any request.
    let retainedCheck = try CodexIntegration.diagnosticMessage(healthy, exitCode: 0)
    XCTAssertTrue(activity.snapshot(uptime: 100).message(installedVersion: "1.0.3").contains("尚未收到"))
    activity.record(client: client(), payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 100)
    XCTAssertTrue(activity.snapshot(uptime: 101).message(installedVersion: "1.0.3").contains("刚刚"))
    // The same check remains visible while the live label expires, then receives a new call.
    XCTAssertTrue(activity.snapshot(uptime: 701).message(installedVersion: "1.0.3").contains("未收到"))
    activity.record(client: client(), payload: .listCaptureTargets(ListCaptureTargetsRequest()), uptime: 702)
    XCTAssertTrue(activity.snapshot(uptime: 703).message(installedVersion: "1.0.3").contains("刚刚"))
    XCTAssertEqual(try CodexIntegration.diagnosticMessage(healthy, exitCode: 0), retainedCheck)
    for relativeText in ["刚刚", "分钟", "尚未收到", "未收到", "客户端请求", "转接"] {
      XCTAssertFalse(retainedCheck.contains(relativeText), relativeText)
    }
    XCTAssertTrue(retainedCheck.contains("已安装组件正常"))
    XCTAssertTrue(retainedCheck.contains("不代表旧会话已刷新"))
  }
}
