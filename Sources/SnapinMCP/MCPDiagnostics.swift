import Foundation
import Darwin
import SnapinAgentProtocol

enum MCPDiagnostics {
  static func enrich(_ value: ScreenStatusResult) -> ScreenStatusResult {
    var status = value
    status.helperVersion = MCPToolCatalog.helperVersion
    status.toolsetVersion = MCPToolCatalog.toolsetVersion
    var diagnostics = status.diagnostics ?? []
    let missing = ["edit_capture", "process_capture", "deliver_capture", "user_scrolling", "text_annotation", "task_attachment"].filter { !status.capabilities.contains($0) }
    if !missing.isEmpty { diagnostics.append("App service lacks capabilities: \(missing.joined(separator: ", ")). Update/relaunch Snapin; reconnect this MCP client after helper updates.") }
    if status.protocolVersion != AgentProtocolVersion.current { diagnostics.append("App and helper protocol versions differ; update both and reconnect MCP.") }
    status.diagnostics = diagnostics
    return status
  }

  static func run() {
    // Bound even a stalled launch/socket read. This diagnostic never requests screen pixels.
    let deadline = DispatchWorkItem {
      let result: JSONValue = .object(["error": .object(["code": .string("UNAVAILABLE"), "message": .string("Snapin connection check timed out after 15 seconds.")])])
      output(result)
      exit(1)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: deadline)
    defer { deadline.cancel() }
    do {
      guard case .screenStatus(let status) = try UnixSocketBrokerClient().send(.screenStatus) else {
        throw AgentError(code: .internalError, message: "Unexpected status response.")
      }
      output(try enrich(status).jsonValue())
    } catch {
      let failure = (error as? AgentError) ?? AgentError(code: .unavailable, message: error.localizedDescription)
      output(.object(["error": (try? failure.jsonValue()) ?? .string("UNAVAILABLE"),
        "helperVersion": .string(MCPToolCatalog.helperVersion), "toolsetVersion": .string(MCPToolCatalog.toolsetVersion)]))
    }
  }
  private static func output(_ value: JSONValue) {
    guard var data = try? JSONEncoder().encode(value) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
  }
}
