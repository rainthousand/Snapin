import XCTest
@testable import ScreenPin

final class CodexIntegrationTests: XCTestCase {
  func testExistingConfigurationConflictsAreNotOverwritten() {
    func configuration(_ command: String, enabled: Bool = true, args: [String] = []) -> Data {
      try! JSONSerialization.data(withJSONObject: ["enabled": enabled,
        "transport": ["type": "stdio", "command": command, "args": args]])
    }
    XCTAssertTrue(CodexIntegration.matchesExisting(configuration("/app/helper"), helper: "/app/helper"))
    XCTAssertFalse(CodexIntegration.matchesExisting(configuration("/other/helper"), helper: "/app/helper"))
    XCTAssertFalse(CodexIntegration.matchesExisting(configuration("/app/helper", enabled: false), helper: "/app/helper"))
    XCTAssertFalse(CodexIntegration.matchesExisting(configuration("/app/helper", args: ["--custom"]), helper: "/app/helper"))
    XCTAssertFalse(CodexIntegration.matchesExisting(Data("bad".utf8), helper: "/app/helper"))
    for extra: [String: Any] in [["env": ["SNAPIN_ROOT": "/tmp"]], ["env_vars": ["TOKEN"]], ["cwd": "/tmp"]] {
      let transport = ["type": "stdio", "command": "/app/helper"] as [String: Any]
      let data = try! JSONSerialization.data(withJSONObject: ["enabled": true,
        "transport": transport.merging(extra) { _, new in new }])
      XCTAssertFalse(CodexIntegration.matchesExisting(data, helper: "/app/helper"))
    }
  }

  func testOnlyInstalledAppPathsAreAccepted() {
    let home = URL(fileURLWithPath: "/Users/example")
    for path in ["/Applications/Snapin.app", "/Users/example/Applications/Snapin.app"] {
      XCTAssertTrue(CodexIntegration.isInstalledApp(URL(fileURLWithPath: path), home: home))
    }
    for path in ["/Volumes/Snapin/Snapin.app", "/tmp/build/Snapin.app"] {
      XCTAssertFalse(CodexIntegration.isInstalledApp(URL(fileURLWithPath: path), home: home))
    }
  }

  func testCLIReaderCompletesAndTimesOutWithoutHanging() throws {
    let result = try CodexIntegration.run("/bin/echo", ["hello"])
    XCTAssertEqual(result.code, 0)
    XCTAssertEqual(String(data: result.data, encoding: .utf8), "hello\n")
    let start = Date()
    XCTAssertThrowsError(try CodexIntegration.run("/bin/sleep", ["5"], timeout: 0.05))
    XCTAssertLessThan(Date().timeIntervalSince(start), 2)
  }
  func testCandidatesIgnoreRelativePathEntries() {
    let paths = CodexIntegration.cliCandidates(environment: ["PATH": ".:relative:/opt/custom/bin"])
    XCTAssertTrue(paths.contains("/opt/custom/bin/codex"))
    XCTAssertFalse(paths.contains("./codex"))
    XCTAssertTrue(paths.allSatisfy { $0.hasPrefix("/") })
  }

  func testSkillUpdatePreservesBackupAndUnrelatedSkills() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    let root = directory.appendingPathComponent("codex/skills")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    try fm.createDirectory(at: source.appendingPathComponent("agents"), withIntermediateDirectories: true)
    try fm.createDirectory(at: source.appendingPathComponent("references"), withIntermediateDirectories: true)
    try Data("yaml".utf8).write(to: source.appendingPathComponent("agents/openai.yaml"))
    try Data("setup".utf8).write(to: source.appendingPathComponent("references/setup.md"))
    try Data("version one".utf8).write(to: source.appendingPathComponent("SKILL.md"))
    try CodexIntegration.installSkill(from: source, into: root)
    let unrelated = root.appendingPathComponent("other")
    try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
    try Data("version two".utf8).write(to: source.appendingPathComponent("SKILL.md"))
    try CodexIntegration.installSkill(from: source, into: root)
    XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("snapin-screenshot/SKILL.md"), encoding: .utf8), "version two")
    XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
    let backups = directory.appendingPathComponent("codex/snapin-skill-backups")
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path).count, 1)
    try Data("new setup".utf8).write(to: source.appendingPathComponent("references/setup.md"))
    try CodexIntegration.installSkill(from: source, into: root)
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups.path).count, 2)
    XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("snapin-screenshot/references/setup.md"), encoding: .utf8), "new setup")
    try fm.removeItem(at: source.appendingPathComponent("agents/openai.yaml"))
    XCTAssertThrowsError(try CodexIntegration.installSkill(from: source, into: root))
    XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("snapin-screenshot/agents/openai.yaml").path))
  }

  func testSkillSymlinkIsNotReplaced() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: directory) }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let target = directory.appendingPathComponent("snapin-screenshot")
    try fm.createSymbolicLink(at: target, withDestinationURL: directory)
    XCTAssertThrowsError(try CodexIntegration.installSkill(from: directory, into: directory))
    XCTAssertTrue(try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
  }
}
