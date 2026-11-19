import Foundation
import XCTest

@testable import ScreenPin

final class CodexConnectionSetupTests: XCTestCase {
  private let helper = "/Applications/Snapin.app/Contents/Helpers/snapin-mcp"
  private let version = "sha256:" + String(repeating: "a", count: 64)

  private func entry(_ extras: [String: Any] = [:]) -> [String: Any] {
    var result: [String: Any] = ["command": helper, "args": [String](),
      "env": [String: String](), "env_vars": [String](), "enabled": true]
    result.merge(extras) { _, value in value }
    return result
  }

  private func snapshot(_ entry: [String: Any]? = nil) -> [String: Any] {
    let server = entry ?? self.entry()
    let config: [String: Any] = ["mcp_servers": ["snapin": server]]
    return ["config": config, "origins": [String: Any](), "layers": [
      ["name": ["type": "user", "file": "/tmp/snapin-isolated/config.toml"],
        "version": version, "config": config]
    ]]
  }

  func testPlanOnlyWritesTimeoutWithVersionedSingleKeyUpdate() throws {
    let plan = try XCTUnwrap(CodexConfigRPC.writePlan(snapshot(), helper: helper))
    XCTAssertEqual(Set(plan.keys), ["keyPath", "value", "mergeStrategy", "expectedVersion", "filePath"])
    XCTAssertEqual(plan["keyPath"] as? String, "mcp_servers.snapin.tool_timeout_sec")
    XCTAssertEqual(plan["value"] as? Double, 150)
    XCTAssertEqual(plan["mergeStrategy"] as? String, "upsert")
    XCTAssertEqual(plan["expectedVersion"] as? String, version)
    XCTAssertEqual(plan["filePath"] as? String, "/tmp/snapin-isolated/config.toml")
  }

  func testExistingLongerTimeoutNeverGetsShortenedOrRewritten() throws {
    for value in [150.0, 151.5, 900.0] {
      XCTAssertNil(try CodexConfigRPC.writePlan(snapshot(entry(["tool_timeout_sec": value])), helper: helper))
    }
    for value in [0.0, 30.0, 149.9] {
      XCTAssertNotNil(try CodexConfigRPC.writePlan(snapshot(entry(["tool_timeout_sec": value])), helper: helper))
    }
  }

  func testMalformedTimeoutAndBooleanNumberAreRejected() {
    for value: Any in [true, false, "150", -1, Double.nan, Double.infinity, [150], ["seconds": 150]] {
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(snapshot(entry(["tool_timeout_sec": value])), helper: helper))
    }
  }

  func testOwnServerMatchAcceptsOnlyAbsentOrStrictlyEmptyLaunchOverrides() {
    XCTAssertTrue(CodexConfigRPC.matches(["command": helper], helper: helper))
    XCTAssertTrue(CodexConfigRPC.matches(entry(), helper: helper))
    XCTAssertTrue(CodexConfigRPC.matches(entry(["args": NSNull(), "env": NSNull(),
      "env_vars": NSNull(), "enabled": NSNull()]), helper: helper))
    let invalid: [(String, Any)] = [
      ("command", "/usr/bin/other"), ("url", "http://localhost:1234"), ("cwd", "/tmp"),
      ("enabled", false), ("enabled", 1), ("enabled", 0), ("enabled", "true"),
      ("enabled", [true]), ("args", ""), ("args", [String: String]()), ("args", [1]),
      ("args", ["--custom"]), ("env", ["TOKEN": "private"]), ("env", [String]()),
      ("env", ""), ("env_vars", ["TOKEN"]), ("env_vars", [String: String]()), ("env_vars", ""),
    ]
    for (key, value) in invalid {
      XCTAssertFalse(CodexConfigRPC.matches(entry([key: value]), helper: helper), "Reject malformed/custom \(key)")
    }
    XCTAssertFalse(CodexConfigRPC.matches(["command": "snapin-mcp"], helper: "snapin-mcp"))
  }

  func testEffectiveAndRawUserEntryMustBothBelongToSnapin() {
    for bad in [entry(["enabled": false]), entry(["args": ["--custom"]]),
      entry(["env": ["TOKEN": "private"]]), entry(["command": "/usr/bin/other"])] {
      var value = snapshot()
      var layers = value["layers"] as! [[String: Any]]
      layers[0]["config"] = ["mcp_servers": ["snapin": bad]]
      value["layers"] = layers
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(value, helper: helper))
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(snapshot(bad), helper: helper))
    }
  }

  func testProfileAndManagedDefinitionsFailClosedEvenWithLongTimeout() {
    for timeout in [30.0, 900.0] {
      for type in ["project", "system", "mdm", "enterpriseManaged", "sessionFlags",
        "legacyManagedConfigTomlFromFile", "legacyManagedConfigTomlFromMdm"] {
        var value = snapshot(entry(["tool_timeout_sec": timeout]))
        var layers = value["layers"] as! [[String: Any]]
        layers.append(["name": ["type": type], "version": version,
          "config": ["mcp_servers": ["snapin": entry()]]])
        value["layers"] = layers
        XCTAssertThrowsError(try CodexConfigRPC.writePlan(value, helper: helper), "Reject \(type) override")
      }
      var selected = snapshot(entry(["tool_timeout_sec": timeout]))
      var config = selected["config"] as! [String: Any]
      config["profile"] = "custom"
      selected["config"] = config
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(selected, helper: helper))
      var profiled = snapshot(entry(["tool_timeout_sec": timeout]))
      var layers = profiled["layers"] as! [[String: Any]]
      layers[0]["name"] = ["type": "user", "file": "/tmp/snapin-isolated/config.toml", "profile": "custom"]
      profiled["layers"] = layers
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(profiled, helper: helper))
    }
  }

  func testUnrelatedManagedServerDoesNotBlockSingleUserSetting() throws {
    var value = snapshot()
    var layers = value["layers"] as! [[String: Any]]
    layers.append(["name": ["type": "system"], "version": version,
      "config": ["mcp_servers": ["other": ["command": "/usr/bin/true"]]]])
    value["layers"] = layers
    XCTAssertNotNil(try CodexConfigRPC.writePlan(value, helper: helper))
  }

  func testMissingDuplicateDisabledOrUnversionedUserLayerIsRejected() {
    var noLayers = snapshot(); noLayers["layers"] = NSNull()
    XCTAssertThrowsError(try CodexConfigRPC.writePlan(noLayers, helper: helper))
    var duplicate = snapshot()
    let users = duplicate["layers"] as! [[String: Any]]
    duplicate["layers"] = users + users
    XCTAssertThrowsError(try CodexConfigRPC.writePlan(duplicate, helper: helper))
    for invalid in ["", "sha256:", "sha256:abc", "md5:" + String(repeating: "a", count: 64),
      "sha256:" + String(repeating: "g", count: 64)] {
      var value = snapshot(); var layers = value["layers"] as! [[String: Any]]
      layers[0]["version"] = invalid; value["layers"] = layers
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(value, helper: helper))
    }
    var disabled = snapshot(); var layers = disabled["layers"] as! [[String: Any]]
    layers[0]["disabledReason"] = "managed"; disabled["layers"] = layers
    XCTAssertThrowsError(try CodexConfigRPC.writePlan(disabled, helper: helper))
  }

  func testInvalidUserPathsAndMalformedLayersFailWithoutExposingConfiguration() {
    for path in ["config.toml", "/tmp/config\0.toml"] {
      var value = snapshot(); var layers = value["layers"] as! [[String: Any]]
      layers[0]["name"] = ["type": "user", "file": path]; value["layers"] = layers
      XCTAssertThrowsError(try CodexConfigRPC.writePlan(value, helper: helper))
    }
    var malformed = snapshot(); var layers = malformed["layers"] as! [[String: Any]]
    layers.append(["name": ["type": "system"], "config": "private-user-config"])
    malformed["layers"] = layers
    XCTAssertThrowsError(try CodexConfigRPC.writePlan(malformed, helper: helper)) { error in
      XCTAssertFalse(error.localizedDescription.contains("private-user-config"))
      XCTAssertFalse(error.localizedDescription.contains(self.helper))
    }
  }

  func testMissingCodexHomeIsNotCreatedAndNoCLIIsLaunched() {
    let nonexistent = FileManager.default.temporaryDirectory
      .appendingPathComponent("snapin-no-create-test-\(UUID().uuidString)").path
    XCTAssertFalse(FileManager.default.fileExists(atPath: nonexistent))
    XCTAssertThrowsError(try CodexConfigRPC.ensureTimeout(cli: "/never-launch-this-codex",
      helper: helper, environment: ["CODEX_HOME": nonexistent]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: nonexistent))
  }

  /// Explicit opt-in only. Uses a disposable CODEX_HOME, no auth, thread, model or inference.
  /// Root can run with SNAPIN_TEST_CODEX_CLI=/absolute/path/to/codex.
  func testOfficialConfigRPCInIsolatedHomeChangesOnlyTimeoutAndIsIdempotent() throws {
    let cli = try integrationCLI()
    try withIsolatedConfig(timeout: 30) { config, environment in
      try CodexConfigRPC.ensureTimeout(cli: cli, helper: helper, environment: environment)
      let changed = try String(contentsOf: config, encoding: .utf8)
      XCTAssertTrue(changed.contains("# Snapin isolated RPC sentinel"))
      XCTAssertTrue(changed.contains("[mcp_servers.other]"))
      XCTAssertTrue(changed.contains("/usr/bin/true"))
      XCTAssertTrue(changed.contains(helper))
      let bytes = try Data(contentsOf: config)
      try CodexConfigRPC.ensureTimeout(cli: cli, helper: helper, environment: environment)
      XCTAssertEqual(try Data(contentsOf: config), bytes, "An already valid timeout must not rewrite TOML")
    }
    try withIsolatedConfig(timeout: 900) { config, environment in
      let bytes = try Data(contentsOf: config)
      try CodexConfigRPC.ensureTimeout(cli: cli, helper: helper, environment: environment)
      XCTAssertEqual(try Data(contentsOf: config), bytes, "Preserve the user's longer timeout")
    }
  }

  func testOfficialConfigRPCDisabledServerIsUntouched() throws {
    let cli = try integrationCLI()
    try withIsolatedConfig(timeout: 30, enabled: false) { config, environment in
      let bytes = try Data(contentsOf: config)
      XCTAssertThrowsError(try CodexConfigRPC.ensureTimeout(cli: cli, helper: helper, environment: environment))
      XCTAssertEqual(try Data(contentsOf: config), bytes)
    }
  }

  private func integrationCLI() throws -> String {
    guard let cli = ProcessInfo.processInfo.environment["SNAPIN_TEST_CODEX_CLI"] else {
      throw XCTSkip("Official Codex RPC integration is opt-in and never uses the real Codex home")
    }
    guard cli.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: cli) else {
      XCTFail("SNAPIN_TEST_CODEX_CLI must be an absolute executable path")
      throw NSError(domain: "SnapinCodexConfigTest", code: 1)
    }
    return cli
  }

  private func withIsolatedConfig(timeout: Int, enabled: Bool = true,
    _ body: (URL, [String: String]) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("snapin-codex-config-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = directory.appendingPathComponent("config.toml")
    let original = """
    # Snapin isolated RPC sentinel
    [mcp_servers.snapin]
    command = "\(helper)"
    tool_timeout_sec = \(timeout)
    enabled = \(enabled ? "true" : "false")

    [mcp_servers.other]
    command = "/usr/bin/true"
    """
    try Data(original.utf8).write(to: config, options: .atomic)
    // Start with only non-secret process necessities, never copy auth/provider/token variables.
    var environment: [String: String] = ["CODEX_HOME": directory.path,
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "RUST_LOG": "off"]
    if let temporary = ProcessInfo.processInfo.environment["TMPDIR"] { environment["TMPDIR"] = temporary }
    try body(config, environment)
  }
}
