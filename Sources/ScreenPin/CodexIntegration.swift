import Foundation
import Darwin

/// Runs only after an explicit Settings action. Uses Codex's configuration writer rather than
/// rewriting TOML; a different existing server named `snapin` is never silently replaced.
enum CodexIntegration {
  struct Status: Sendable {
    let message: String
    let configured: Bool
  }

  /// Checks the installed helper, not a client's cached tool list. Never rewrites config or TCC.
  @MainActor static func diagnose() async throws -> String {
    let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapin-mcp").path
    return try await Task.detached(priority: .userInitiated) {
      guard FileManager.default.isExecutableFile(atPath: helper) else {
        throw Failure("安装包缺少 MCP 组件，请重新安装 Snapin。")
      }
      let result = try run(helper, ["--diagnose"], timeout: 18)
      let health = try diagnosticMessage(result.data, exitCode: result.code)
      guard let cli = cliCandidates().first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return health }
      guard let configured = try? run(cli, ["mcp", "get", "snapin", "--json"]), configured.code == 0 else {
        return health + " 尚未配置 Codex，请点“连接 Codex”。"
      }
      return health + clientConfigurationHint(configured.data, helper: helper)
    }.value
  }

  /// A retained check result describes installed components only. Request recency belongs
  /// exclusively to SettingsPanel's live activity label; freezing it here becomes misleading
  /// as soon as another request arrives or ten minutes elapse (UI-MCP-STALE-01).
  static func diagnosticMessage(_ data: Data, exitCode: Int32) throws -> String {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Failure("连接检查未返回有效结果，请重新打开 Snapin 后重试。")
    }
    let error = object["error"] as? [String: Any]
    let reason = (error?["details"] as? [String: Any])?["reason"] as? String
    if reason == "screen_session_locked" {
      return "屏幕已锁定。解锁这台 Mac 后重试，无需重新授权或重装。"
    }
    if let error {
      let code = error["code"] as? String ?? "UNAVAILABLE"
      switch code {
      case "CONSENT_REQUIRED":
        if reason == "helper_identity_rejected" {
          throw Failure("客户端连接组件已过期，请在客户端重新连接 Snapin MCP。")
        }
        throw Failure("请先开启上方的本地 Agent 截图。")
      case "PERMISSION_REQUIRED": throw Failure("请先在系统设置中开启 Snapin 的屏幕录制权限。")
      default: throw Failure("Snapin 服务暂不可用，请重新打开 Snapin 后重试。")
      }
    }
    guard exitCode == 0 else { throw Failure("连接检查失败，请重新打开 Snapin 后重试。") }
    if (object["diagnostics"] as? [String])?.contains("screen_session_locked") == true {
      return "屏幕已锁定。解锁这台 Mac 后重试，无需重新授权或重装。"
    }
    guard object["permission"] as? String == "granted" else {
      return "服务正常；尚未获得屏幕录制权限。"
    }
    guard object["broker"] as? String == "ready" else {
      return "服务正常；请先开启上方的本地 Agent 截图。"
    }
    let version = DiagnosticMetadata.version(object["appVersion"] as? String) ?? "未知"
    let diagnostics = object["diagnostics"] as? [String] ?? []
    let helperVersion = DiagnosticMetadata.version(object["helperVersion"] as? String)
    if !diagnostics.isEmpty || (helperVersion != nil && helperVersion != version) {
      return "Snapin \(version) 可连接，但组件能力不一致。请重新安装同版本应用并重启客户端。"
    }
    return "Snapin \(version) 已安装组件正常，权限已就绪。检查不代表旧会话已刷新。"
  }

  static func clientConfigurationHint(_ data: Data, helper: String) -> String {
    guard matchesExisting(data, helper: helper) else {
      return " Codex 的同名配置不同或已停用，已保留；请在客户端确认。"
    }
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    if let timeout = object?["tool_timeout_sec"] as? Double, timeout >= CodexConfigRPC.minimumToolTimeout {
      return " Codex 等待时间已就绪。"
    }
    return " Codex 等待时间偏短，点“连接 Codex”可安全补齐。"
  }

  static func connect() async throws -> Status {
    try await Task.detached(priority: .userInitiated) {
      let fm = FileManager.default
      guard let cli = cliCandidates().first(where: { fm.isExecutableFile(atPath: $0) }) else {
        throw Failure("未找到 Codex。请先安装并打开 Codex。")
      }
      guard isInstalledApp(Bundle.main.bundleURL, home: fm.homeDirectoryForCurrentUser) else {
        throw Failure("请先将 Snapin 拖入应用程序目录，再连接 Codex。")
      }
      let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapin-mcp").path
      guard fm.isExecutableFile(atPath: helper) else {
        throw Failure("请使用已安装到应用程序目录的 Snapin。")
      }
      guard let skill = Bundle.main.resourceURL?.appendingPathComponent("CodexSkill"),
        fm.fileExists(atPath: skill.appendingPathComponent("SKILL.md").path) else {
        throw Failure("安装包缺少截图 Skill，请重新安装 Snapin。")
      }
      _ = try skillContents(at: skill)
      let existing = try run(cli, ["mcp", "get", "snapin", "--json"])
      if existing.code == 0 {
        guard matchesExisting(existing.data, helper: helper) else {
          throw Failure("已有不同或已停用的 snapin MCP 配置，已保留。请在 Codex 设置中确认后再连接。")
        }
      } else {
        // Distinguish a missing entry from parser/CLI failure before any configuration mutation.
        let inventory = try run(cli, ["mcp", "list", "--json"])
        guard inventory.code == 0,
          let entries = try JSONSerialization.jsonObject(with: inventory.data) as? [[String: Any]],
          !entries.contains(where: { $0["name"] as? String == "snapin" }) else {
          throw Failure("无法安全读取 Codex MCP 配置，已保留原设置。")
        }
        let result = try run(cli, ["mcp", "add", "snapin", "--", helper])
        guard result.code == 0 else { throw Failure("Codex 注册失败，现有设置未主动重写。请检查 Codex 配置。") }
      }
      // The official writer uses a versioned single-key update; never overwrite other servers,
      // managed/profile config, custom commands or a longer user-selected timeout.
      try CodexConfigRPC.ensureTimeout(cli: cli, helper: helper)
      let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map(URL.init(fileURLWithPath:))
        ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
      try installSkill(from: skill, into: home.appendingPathComponent("skills"))
      return Status(message: "MCP、截图 Skill 与等待时间已就绪。请在 Codex 重连 Snapin，或重新打开 Codex；不会自动开启截图权限。", configured: true)
    }.value
  }

  static func matchesExisting(_ data: Data, helper: String) -> Bool {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      var transport = object["transport"] as? [String: Any],
      transport["type"] as? String == "stdio",
      object["enabled"] as? Bool == true else { return false }
    transport["enabled"] = object["enabled"]
    return CodexConfigRPC.matches(transport, helper: helper)
  }

  private static func isAbsentOrEmpty(_ value: Any?) -> Bool {
    guard let value, !(value is NSNull) else { return true }
    if let dictionary = value as? [String: Any] { return dictionary.isEmpty }
    if let array = value as? [Any] { return array.isEmpty }
    return false
  }

  static func isInstalledApp(_ app: URL, home: URL) -> Bool {
    let path = app.resolvingSymlinksInPath().standardizedFileURL.path
    return ["/Applications/Snapin.app", home.appendingPathComponent("Applications/Snapin.app").path].contains(path)
  }

  private static let skillFiles = ["SKILL.md", "agents/openai.yaml", "references/setup.md"]
  static func skillContents(at root: URL) throws -> [Data] {
    try skillFiles.map { name in
      let url = root.appendingPathComponent(name)
      let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
      guard values.isRegularFile == true, values.isSymbolicLink != true,
        (values.fileSize ?? Int.max) <= 1_048_576 else {
        throw Failure("截图 Skill 文件不完整或不安全，请重新安装 Snapin。")
      }
      return try Data(contentsOf: url)
    }
  }

  static func installSkill(from source: URL, into root: URL) throws {
    let fm = FileManager.default
    let replacement = try skillContents(at: source)
    let target = root.appendingPathComponent("snapin-screenshot")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    if fm.fileExists(atPath: target.path) {
      let values = try target.resourceValues(forKeys: [.isSymbolicLinkKey])
      guard values.isSymbolicLink != true else { throw Failure("截图 Skill 是符号链接，已保留，请手动更新。") }
      if let existing = try? skillContents(at: target), existing == replacement { return }
      // An explicit connection action updates only this product's skill, preserving a recoverable
      // backup outside skills/ so Codex cannot discover a duplicate skill.
      let backup = root.deletingLastPathComponent().appendingPathComponent("snapin-skill-backups")
      try fm.createDirectory(at: backup, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let saved = backup.appendingPathComponent(UUID().uuidString)
      try fm.moveItem(at: target, to: saved)
      do { try fm.copyItem(at: source, to: target) }
      catch { try? fm.moveItem(at: saved, to: target); throw error }
    } else {
      try fm.copyItem(at: source, to: target)
    }
  }

  static func cliCandidates(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
    let bundled = [
      "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
      "/Applications/ChatGPT.app/Contents/Resources/codex",
      "/Applications/Codex.app/Contents/Resources/codex",
    ]
    return bundled + (environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin")
      .split(separator: ":").filter { $0.hasPrefix("/") }.map { String($0) + "/codex" }
  }

  static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 15) throws -> (code: Int32, data: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let descriptor = pipe.fileHandleForReading.fileDescriptor
    let flags = fcntl(descriptor, F_GETFL)
    _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
    defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    let deadline = Date().addingTimeInterval(timeout)
    // One bounded non-blocking reader owns the pipe. No background reader can survive timeout.
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count > 0 { output.append(contentsOf: buffer.prefix(min(count, max(0, 1_048_576 - output.count)))) }
      if !process.isRunning && count <= 0 { break }
      if Date() >= deadline {
        if process.isRunning {
          process.terminate()
          Thread.sleep(forTimeInterval: 0.1)
          if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
          process.waitUntilExit()
        }
        throw Failure("Codex 响应超时，请稍后重试。")
      }
      if count <= 0 { Thread.sleep(forTimeInterval: 0.01) }
    }
    return (process.terminationStatus, output)
  }
  struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
  }
}
