import AppKit
import Darwin
import UniformTypeIdentifiers

struct DiagnosticEnvironment: Codable, Sendable {
  let appVersion: String
  let build: String
  let osVersion: String
  let architecture: String
  let displayCount: Int
  let displayScales: [Double]
  let screenPermission: Bool
  let agentEnabled: Bool
}

enum DiagnosticMetadata {
  static func version(_ value: String?) -> String? {
    guard let value, !value.isEmpty, value.utf8.count <= 32,
      value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 45 }) else { return nil }
    return value
  }
}

struct DiagnosticConnection: Codable, Sendable {
  enum State: String, Codable { case ready, unavailable, permissionRequired, consentRequired, incompatible, screenLocked }
  let state: State
  let appVersion: String?
  let helperVersion: String?
  let toolsetVersion: String?

  /// Parse only known metadata. Never serialize arbitrary helper errors/diagnostic messages.
  static func from(_ data: Data) -> Self {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return Self(state: .unavailable, appVersion: nil, helperVersion: nil, toolsetVersion: nil)
    }
    func version(_ key: String) -> String? {
      DiagnosticMetadata.version(object[key] as? String)
    }
    let error = (object["error"] as? [String: Any])?["code"] as? String
    let state: State
    if (object["diagnostics"] as? [String])?.contains("screen_session_locked") == true
      || ((object["error"] as? [String: Any])?["details"] as? [String: Any])?["reason"] as? String == "screen_session_locked" { state = .screenLocked }
    else if error == "PERMISSION_REQUIRED" || object["permission"] as? String == "denied" { state = .permissionRequired }
    else if error == "CONSENT_REQUIRED" || object["broker"] as? String == "consent_required" { state = .consentRequired }
    else if let values = object["diagnostics"] as? [String], !values.isEmpty { state = .incompatible }
    else if let appVersion = version("appVersion"), let helperVersion = version("helperVersion"),
      appVersion != helperVersion { state = .incompatible }
    else if object["broker"] as? String == "ready" { state = .ready }
    else { state = .unavailable }
    return Self(state: state, appVersion: version("appVersion"),
      helperVersion: version("helperVersion"), toolsetVersion: version("toolsetVersion"))
  }
}

struct AppDiagnosticReport: Encodable, Sendable {
  let schemaVersion = 1
  let environment: DiagnosticEnvironment
  let connection: DiagnosticConnection
  let performance: [PerformanceSummary]
  let recentOperations: [PerformanceSample]
  let recentClientRequest: MCPConnectionActivity.Snapshot?

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(self)
  }
}

@MainActor
enum AppDiagnostics {
  private static var exporting = false
  static func export() {
    guard !exporting else { return }
    exporting = true
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let environment = DiagnosticEnvironment(
      appVersion: DiagnosticMetadata.version(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "unknown",
      build: DiagnosticMetadata.version(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "unknown",
      osVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
      architecture: architecture, displayCount: NSScreen.screens.count,
      displayScales: NSScreen.screens.map { Double($0.backingScaleFactor) },
      screenPermission: CGPreflightScreenCaptureAccess(), agentEnabled: AppPreferences.shared.agentCaptureEnabled)
    let samples = PerformanceLedger.shared.snapshot()
    let recentRequest = MCPConnectionActivity.shared.snapshot()
    Task {
      let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapin-mcp").path
      let connection = await Task.detached(priority: .utility) {
        let data = (try? CodexIntegration.run(helper, ["--diagnose"], timeout: 18).data) ?? Data()
        return DiagnosticConnection.from(data)
      }.value
      let report = AppDiagnosticReport(environment: environment, connection: connection,
        performance: PerformanceLedger.summaries(samples), recentOperations: samples,
        recentClientRequest: recentRequest)
      let panel = NSSavePanel()
      panel.title = "导出诊断报告"
      panel.message = "仅包含版本、权限状态、固定结果码和耗时。不含截图、识别文字、窗口标题或凭据。"
      panel.allowedContentTypes = [.json]
      panel.nameFieldStringValue = "Snapin-diagnostics.json"
      panel.begin { response in
        guard response == .OK, let url = panel.url else { exporting = false; return }
        Task { @MainActor in
          defer { exporting = false }
          do {
            let data = try report.encoded()
            try await Task.detached(priority: .utility) {
              try DiagnosticExportWriter.write(data, to: url)
            }.value
            FeedbackNotice.shared.show("诊断报告已导出")
          } catch { Feedback.show("无法导出诊断报告，请选择其他位置后重试。") }
        }
      }
    }
  }

  private static var architecture: String {
    #if arch(arm64)
    "arm64"
    #else
    "x86_64"
    #endif
  }
}

enum DiagnosticExportError: Error, Equatable {
  case invalidDestination, unsafeDestination, reportTooLarge, writeFailed
}

/// Called only after the user confirms NSSavePanel. The user-selected destination never comes
/// from an Agent request. No screenshot path, raw log, exception message or credential is read.
enum DiagnosticExportWriter {
  static let maximumBytes = 1_024 * 1_024

  static func write(_ data: Data, to url: URL) throws {
    guard data.count <= maximumBytes else { throw DiagnosticExportError.reportTooLarge }
    guard url.isFileURL, url.path.hasPrefix("/"), !url.lastPathComponent.isEmpty,
      url.lastPathComponent != ".", url.lastPathComponent != ".." else {
      throw DiagnosticExportError.invalidDestination
    }
    let directory = try SecureDirectoryDescriptor.openDirectory(url.deletingLastPathComponent())
    defer { close(directory) }
    let name = url.lastPathComponent
    try validateDestination(name, in: directory)
    let temporary = ".snapin-diagnostics-\(UUID().uuidString).tmp"
    let descriptor = openat(directory, temporary,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard descriptor >= 0 else { throw DiagnosticExportError.writeFailed }
    defer {
      close(descriptor)
      _ = unlinkat(directory, temporary, 0)
    }
    // Set permissions on the open file, before the first byte is written. Do not rely on umask
    // or fix a published file's permissions afterwards (which leaves a disclosure window).
    guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw DiagnosticExportError.writeFailed }
    try data.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress else { return }
      var written = 0
      while written < buffer.count {
        let count = Darwin.write(descriptor, base.advanced(by: written), buffer.count - written)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw DiagnosticExportError.writeFailed }
        written += count
      }
    }
    guard fsync(descriptor) == 0 else { throw DiagnosticExportError.writeFailed }
    try validateDestination(name, in: directory)
    // rename replaces the directory entry itself, never follows a destination symlink. Both
    // sides are anchored to the same directory descriptor, even if an ancestor was renamed.
    guard renameat(directory, temporary, directory, name) == 0 else {
      throw DiagnosticExportError.writeFailed
    }
    _ = fsync(directory)
  }

  private static func validateDestination(_ name: String, in directory: Int32) throws {
    var metadata = stat()
    if fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
      guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
        throw DiagnosticExportError.unsafeDestination
      }
    } else if errno != ENOENT {
      throw DiagnosticExportError.writeFailed
    }
  }

}

/// Open a user-selected absolute directory, traversing every component without following links.
enum SecureDirectoryDescriptor {
  static func openDirectory(_ url: URL) throws -> Int32 {
    guard url.isFileURL, url.path.hasPrefix("/") else { throw DiagnosticExportError.unsafeDestination }
    var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw DiagnosticExportError.writeFailed }
    var components = Array(url.pathComponents.dropFirst())
    // Foundation deliberately preserves macOS's /var and /tmp spellings even after
    // resolvingSymlinksInPath(). Support only these fixed, root-owned system aliases.
    // Verify their exact link, then open the explicit physical components with NOFOLLOW;
    // arbitrary user aliases (including aliases deeper below /var) remain rejected.
    if let first = components.first, first == "var" || first == "tmp" {
      var metadata = stat()
      guard fstatat(descriptor, first, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
        close(descriptor)
        throw DiagnosticExportError.unsafeDestination
      }
      if metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = readlinkat(descriptor, first, &bytes, bytes.count)
        let target = count > 0 ? String(decoding: bytes.prefix(count), as: UTF8.self) : ""
        guard metadata.st_uid == 0, target == "private/\(first)" || target == "/private/\(first)" else {
          close(descriptor)
          throw DiagnosticExportError.unsafeDestination
        }
        components.insert("private", at: 0)
      }
    }
    for component in components {
      guard component != "..", component != "." else {
        close(descriptor)
        throw DiagnosticExportError.unsafeDestination
      }
      let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      close(descriptor)
      guard next >= 0 else { throw DiagnosticExportError.unsafeDestination }
      descriptor = next
    }
    return descriptor
  }
}
