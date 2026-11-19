import Foundation
import CoreFoundation
import Darwin

/// Use Codex's own versioned configuration writer, never a hand-written TOML rewrite.
/// Only invoked by the explicit Connect button; no threads, models or inference are started.
enum CodexConfigRPC {
  static let minimumToolTimeout: Double = 150

  static func ensureTimeout(cli: String, helper: String,
    environment: [String: String]? = nil) throws
  {
    let session = try Session(cli: cli, environment: environment)
    defer { session.close() }
    _ = try session.request("initialize", params: [
      "clientInfo": ["name": "snapin-setup", "version": "1"],
      "capabilities": ["experimentalApi": false],
    ])
    try session.notify("initialized")
    let snapshot = try session.request("config/read", params: ["includeLayers": true])
    let plan = try writePlan(snapshot, helper: helper)
    guard let plan else { return }
    _ = try session.request("config/value/write", params: plan)
    let updated = try session.request("config/read", params: ["includeLayers": false])
    guard let config = updated["config"] as? [String: Any],
      let servers = config["mcp_servers"] as? [String: Any],
      let entry = servers["snapin"] as? [String: Any], matches(entry, helper: helper),
      let timeout = timeout(entry), timeout >= minimumToolTimeout
    else { throw failure() }
  }

  static func writePlan(_ snapshot: [String: Any], helper: String) throws -> [String: Any]? {
    guard let config = snapshot["config"] as? [String: Any],
      let servers = config["mcp_servers"] as? [String: Any],
      let entry = servers["snapin"] as? [String: Any], matches(entry, helper: helper)
    else { throw failure() }
    if let rawTimeout = entry["tool_timeout_sec"], !(rawTimeout is NSNull), timeout(entry) == nil {
      throw failure()
    }
    guard let layers = snapshot["layers"] as? [[String: Any]] else { throw failure() }
    guard config["profile"] == nil || config["profile"] is NSNull else { throw failure() }
    // Do not try to override a project, profile, managed, or session definition of the
    // same server, even if its effective command happens to look like ours today.
    for other in layers where (other["name"] as? [String: Any])?["type"] as? String != "user" {
      guard let otherConfig = other["config"] as? [String: Any] else { throw failure() }
      if let otherServers = otherConfig["mcp_servers"] {
        guard let values = otherServers as? [String: Any], values["snapin"] == nil else { throw failure() }
      }
    }
    let userLayers = layers.filter { ($0["name"] as? [String: Any])?["type"] as? String == "user" }
    guard userLayers.count == 1, let layer = userLayers.first,
      let name = layer["name"] as? [String: Any],
      name["profile"] == nil || name["profile"] is NSNull,
      layer["disabledReason"] == nil || layer["disabledReason"] is NSNull,
      let file = name["file"] as? String, file.hasPrefix("/"), !file.contains("\0"),
      let version = layer["version"] as? String, validVersion(version),
      let userConfig = layer["config"] as? [String: Any],
      let userServers = userConfig["mcp_servers"] as? [String: Any],
      let userEntry = userServers["snapin"] as? [String: Any], matches(userEntry, helper: helper)
    else { throw failure() }
    if let rawTimeout = userEntry["tool_timeout_sec"], !(rawTimeout is NSNull), timeout(userEntry) == nil {
      throw failure()
    }
    if let current = timeout(entry), current >= minimumToolTimeout { return nil }
    return ["keyPath": "mcp_servers.snapin.tool_timeout_sec", "value": minimumToolTimeout,
      "mergeStrategy": "upsert", "expectedVersion": version, "filePath": file]
  }

  static func matches(_ entry: [String: Any], helper: String) -> Bool {
    guard helper.hasPrefix("/"), !helper.contains("\0"), entry["command"] as? String == helper,
      entry["url"] == nil || entry["url"] is NSNull,
      entry["cwd"] == nil || entry["cwd"] is NSNull else { return false }
    if let enabled = entry["enabled"], !(enabled is NSNull) {
      guard let number = enabled as? NSNumber,
        CFGetTypeID(number) == CFBooleanGetTypeID(), number.boolValue else { return false }
    }
    if let args = entry["args"], !(args is NSNull), (args as? [String])?.isEmpty != true { return false }
    if let env = entry["env"], !(env is NSNull), (env as? [String: Any])?.isEmpty != true { return false }
    if let vars = entry["env_vars"], !(vars is NSNull), (vars as? [String])?.isEmpty != true { return false }
    return true
  }

  private static func timeout(_ entry: [String: Any]) -> Double? {
    guard let value = entry["tool_timeout_sec"] as? NSNumber,
      CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite,
      value.doubleValue >= 0 else { return nil }
    return value.doubleValue
  }

  private static func validVersion(_ version: String) -> Bool {
    let prefix = "sha256:"
    return version.hasPrefix(prefix) && version.count == prefix.count + 64
      && version.dropFirst(prefix.count).allSatisfy { $0.isASCII && $0.isHexDigit }
  }

  private static func failure() -> CodexIntegration.Failure {
    .init("MCP 已注册，但无法安全设置等待时间。请更新 Codex，或将 snapin 的工具等待设为 150 秒后重连；原有配置已保留。")
  }

  private final class Session {
    let process = Process()
    private let input = Pipe(), output = Pipe()
    private var pending = Data()
    private var nextID = 0
    private var consumedBytes = 0
    private var closed = false
    private let terminated = DispatchGroup()
    private let deadline = DispatchTime.now().uptimeNanoseconds + 12_000_000_000

    init(cli: String, environment: [String: String]?) throws {
      let effectiveEnvironment = environment ?? ProcessInfo.processInfo.environment
      let configDirectory = effectiveEnvironment["CODEX_HOME"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
      var isDirectory: ObjCBool = false
      guard configDirectory.hasPrefix("/"), !configDirectory.contains("\0"),
        FileManager.default.fileExists(atPath: configDirectory, isDirectory: &isDirectory),
        isDirectory.boolValue else { throw failure() }
      process.executableURL = URL(fileURLWithPath: cli)
      process.arguments = ["app-server", "--listen", "stdio://"]
      process.environment = environment
      // Global setup must not inherit an unrelated host project's .codex/config.toml.
      // Existing CODEX_HOME is respected; never create or change it in the parent process.
      process.currentDirectoryURL = URL(fileURLWithPath: configDirectory, isDirectory: true)
      process.standardInput = input; process.standardOutput = output
      process.standardError = FileHandle.nullDevice
      terminated.enter()
      let exitGroup = terminated
      process.terminationHandler = { _ in exitGroup.leave() }
      do { try process.run() } catch {
        // Initializer failures do not reach the caller's defer. Release all four ends here.
        for handle in [input.fileHandleForReading, input.fileHandleForWriting,
          output.fileHandleForReading, output.fileHandleForWriting] { try? handle.close() }
        process.terminationHandler = nil
        terminated.leave()
        throw failure()
      }
      try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
      let descriptor = output.fileHandleForReading.fileDescriptor
      let writer = input.fileHandleForWriting.fileDescriptor
      let readerFlags = fcntl(descriptor, F_GETFL), writerFlags = fcntl(writer, F_GETFL)
      guard readerFlags >= 0, writerFlags >= 0,
        fcntl(descriptor, F_SETFL, readerFlags | O_NONBLOCK) == 0,
        fcntl(writer, F_SETFL, writerFlags | O_NONBLOCK) == 0,
        fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
        fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
        fcntl(writer, F_SETFD, FD_CLOEXEC) == 0 else {
        close()
        throw failure()
      }
    }

    func notify(_ method: String) throws { try write(["method": method]) }

    func request(_ method: String, params: [String: Any]) throws -> [String: Any] {
      nextID += 1
      try write(["id": nextID, "method": method, "params": params])
      while DispatchTime.now().uptimeNanoseconds < deadline {
        while let end = pending.firstIndex(of: 0x0A) {
          let frame = Data(pending[..<end]); pending.removeSubrange(...end)
          guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else { throw failure() }
          guard let identifier = object["id"] else {
            guard object["method"] is String else { throw failure() }
            continue // Never log protocol notifications or raw configuration payloads.
          }
          guard let numericID = identifier as? NSNumber,
            CFGetTypeID(numericID) != CFBooleanGetTypeID(),
            numericID.doubleValue == Double(nextID) else { throw failure() }
          let id = numericID.intValue
          guard id == nextID, object["error"] == nil,
            let result = object["result"] as? [String: Any] else { throw failure() }
          return result
        }
        var buffer = [UInt8](repeating: 0, count: 8_192)
        let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
        if count > 0 {
          consumedBytes += count
          guard consumedBytes <= 4 * 1_024 * 1_024 else { throw failure() }
          pending.append(contentsOf: buffer.prefix(count))
        } else if count == 0 || (!process.isRunning && count < 0) { throw failure() }
        else if errno != EAGAIN && errno != EINTR { throw failure() }
        else { Thread.sleep(forTimeInterval: 0.005) }
      }
      throw failure()
    }

    private func write(_ object: [String: Any]) throws {
      var bytes = try JSONSerialization.data(withJSONObject: object); bytes.append(0x0A)
      guard bytes.count <= 65_536 else { throw failure() }
      try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
          guard DispatchTime.now().uptimeNanoseconds < deadline else { throw failure() }
          let count = Darwin.write(input.fileHandleForWriting.fileDescriptor,
            raw.baseAddress!.advanced(by: offset), raw.count - offset)
          if count < 0 && errno == EINTR { continue }
          if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            Thread.sleep(forTimeInterval: 0.005)
            continue
          }
          guard count > 0 else { throw failure() }
          offset += count
        }
      }
    }

    func close() {
      guard !closed else { return }
      closed = true
      try? input.fileHandleForWriting.close()
      try? output.fileHandleForReading.close()
      if process.isRunning {
        process.terminate()
        _ = terminated.wait(timeout: .now() + .milliseconds(200))
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
      }
      // No unbounded waitUntilExit: even broken CLI shutdown must not hang the Connect action.
      _ = terminated.wait(timeout: .now() + .milliseconds(500))
    }

    deinit { close() }
  }
}
