import AppKit
import XCTest
@testable import ScreenPin

final class ProductPolishIntegrationTests: XCTestCase {
  @MainActor
  func testConnectionAndPrivateDiagnosticsActionsFitCompactSettings() throws {
    let name = "Snapin.ProductPolish.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let settings = SettingsPanel(preferences: AppPreferences(defaults: defaults))
    settings.show(onApplyShortcuts: { _ in nil }, visible: false)
    let panel = try XCTUnwrap(NSApp.windows.last { $0.title == "Snapin 设置" })
    defer { panel.close() }
    let content = try XCTUnwrap(panel.contentView)
    content.layoutSubtreeIfNeeded()
    func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
    let buttons = descendants(content).compactMap { $0 as? NSButton }
    var previous: CGRect?
    for title in ["连接 Codex…", "检查连接", "导出诊断…"] {
      let button = try XCTUnwrap(buttons.first { $0.title == title })
      let bounds = button.convert(button.bounds, to: content)
      XCTAssertTrue(content.bounds.contains(bounds), title)
      if let previous { XCTAssertFalse(previous.intersects(bounds)) }
      previous = bounds
      XCTAssertTrue(button.isEnabled)
      XCTAssertNotNil(button.action)
    }
    let activityLabels = descendants(content).compactMap { $0 as? NSTextField }
      .filter { $0.identifier?.rawValue == "snapin.mcp.recent-request" }
    XCTAssertEqual(activityLabels.count, 1, "Only one live label owns request recency")
    let recentRequest = try XCTUnwrap(activityLabels.first)
    XCTAssertFalse(recentRequest.stringValue.isEmpty)
    XCTAssertTrue(content.bounds.contains(recentRequest.convert(recentRequest.bounds, to: content)))
    XCTAssertFalse(recentRequest.stringValue.contains("已连接"))
    XCTAssertFalse(panel.isVisible)
  }

  func testConnectionHintsDistinguishShortTimeoutFromConflictingConfig() throws {
    func config(timeout: Double?, command: String = "/app/helper") throws -> Data {
      var value: [String: Any] = ["enabled": true,
        "transport": ["type": "stdio", "command": command, "args": []]]
      if let timeout { value["tool_timeout_sec"] = timeout }
      return try JSONSerialization.data(withJSONObject: value)
    }
    XCTAssertTrue(CodexIntegration.clientConfigurationHint(try config(timeout: nil), helper: "/app/helper").contains("等待时间偏短"))
    XCTAssertTrue(CodexIntegration.clientConfigurationHint(try config(timeout: 300), helper: "/app/helper").contains("已就绪"))
    XCTAssertTrue(CodexIntegration.clientConfigurationHint(try config(timeout: 300, command: "/custom/helper"), helper: "/app/helper").contains("已保留"))
  }

  func testPermissionAndComponentMismatchHaveSpecificRecovery() throws {
    let denied = try JSONSerialization.data(withJSONObject: ["broker": "consent_required", "permission": "denied"])
    XCTAssertTrue(try CodexIntegration.diagnosticMessage(denied, exitCode: 0).contains("屏幕录制权限"))
    let mismatch = try JSONSerialization.data(withJSONObject: ["broker": "ready", "permission": "granted",
      "appVersion": "1.0.1", "helperVersion": "1.0.0"])
    XCTAssertTrue(try CodexIntegration.diagnosticMessage(mismatch, exitCode: 0).contains("组件能力不一致"))
  }

  func testLockedSessionHasRecoveryInsteadOfIncorrectConsentOrVersionInstructions() throws {
    let locked = try JSONSerialization.data(withJSONObject: ["broker": "unavailable",
      "permission": "granted", "diagnostics": ["screen_session_locked"]])
    XCTAssertEqual(DiagnosticConnection.from(locked).state, .screenLocked)
    let message = try CodexIntegration.diagnosticMessage(locked, exitCode: 0)
    XCTAssertTrue(message.contains("屏幕已锁定"))
    XCTAssertFalse(message.contains("组件能力不一致"))
  }
}
