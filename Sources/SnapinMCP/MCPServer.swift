import Foundation
import Darwin
import SnapinAgentProtocol

final class MCPServer: @unchecked Sendable {
  private let broker: UnixSocketBrokerClient
  private let decoder = JSONDecoder()
  private let encoder = JSONEncoder()
  private let outputLock = NSLock()
  private let registry = MCPRequestRegistry()
  private let worker = DispatchQueue(label: "local.snapin.mcp.request")
  private let work = DispatchGroup()

  init(broker: UnixSocketBrokerClient = UnixSocketBrokerClient()) {
    self.broker = broker
  }

  func run() {
    let input = BoundedStdioReader()
    while let frame = input.nextFrame(maximumBytes: AgentIPCFraming.maximumRequestBytes) {
      guard case .data(let data) = frame else {
        write(.failure(id: .null, code: -32700, message: "Invalid or oversized JSON-RPC request."))
        continue
      }
      do {
        let request = try decoder.decode(JSONRPCRequest.self, from: data)
        guard request.jsonrpc == "2.0" else {
          write(.failure(id: request.id ?? .null, code: -32600, message: "jsonrpc must be 2.0."))
          continue
        }
        // Keep stdin responsive while a screenshot waits for visual stability or human input.
        // Cancellation is scoped to one currently active request ID, never a future request.
        guard let id = request.id else {
          if request.method == "notifications/cancelled",
            let cancelledID = request.params?.objectValue?["requestId"] {
            registry.cancel(id: cancelledID)
          }
          continue
        }
        if request.method == "tools/call" {
          guard let token = registry.begin(id: id) else {
            write(.success(id: id, result: MCPToolResult.failure(
              AgentError(code: .busy, message: "Another MCP request is active. No operation was queued."))))
            continue
          }
          work.enter()
          worker.async { [self] in
            defer { registry.finish(token); work.leave() }
            let response = MCPRequestContext.$cancellation.withValue(token) {
              handle(request, id: id)
            }
            registry.finish(token)
            write(response)
          }
        } else { write(handle(request, id: id)) }
      } catch {
        write(.failure(id: .null, code: -32700, message: "Could not parse JSON-RPC request."))
      }
    }
    registry.close()
    _ = work.wait(timeout: .now() + 2)
  }

  private func handle(_ request: JSONRPCRequest, id: JSONValue) -> JSONRPCResponse {
    do {
      switch request.method {
      case "initialize":
        return .success(id: id, result: .object([
          "protocolVersion": .string("2025-06-18"),
          "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
          "serverInfo": .object(["name": .string("snapin-mcp"), "version": .string(MCPToolCatalog.helperVersion)]),
        ]))
      case "ping": return .success(id: id, result: .object([:]))
      case "tools/list": return .success(id: id, result: MCPToolCatalog.tools)
      case "tools/call":
        let result = try callTool(params: request.params)
        try MCPRequestContext.cancellation?.check()
        return .success(id: id, result: result)
      default: return .failure(id: id, code: -32601, message: "Method not found: \(request.method)")
      }
    } catch let error as AgentError {
      if MCPRequestContext.cancellation?.isCancelled == true {
        return .success(id: id, result: MCPToolResult.failure(
          AgentError(code: .cancelled, message: "MCP request cancelled.")))
      }
      return .success(id: id, result: MCPToolResult.failure(error))
    } catch let error as BrokerClientFailure {
      if MCPRequestContext.cancellation?.isCancelled == true {
        return .success(id: id, result: MCPToolResult.failure(
          AgentError(code: .cancelled, message: "MCP request cancelled.")))
      }
      let agentError = AgentError(code: .unavailable, message: error.localizedDescription)
      return .success(id: id, result: MCPToolResult.failure(agentError))
    } catch {
      if MCPRequestContext.cancellation?.isCancelled == true {
        return .success(id: id, result: MCPToolResult.failure(
          AgentError(code: .cancelled, message: "MCP request cancelled.")))
      }
      return .failure(id: id, code: -32602, message: "Invalid tool arguments.")
    }
  }

  private func callTool(params: JSONValue?) throws -> JSONValue {
    try MCPRequestContext.cancellation?.check()
    guard let object = params?.objectValue,
      case .string(let name)? = object["name"], MCPToolCatalog.names.contains(name)
    else { throw AgentError(code: .invalidRequest, message: "A supported tool name is required.") }
    let arguments = object["arguments"] ?? .object([:])
    switch name {
    case "screen_status":
      guard case .screenStatus(var status) = try broker.send(.screenStatus) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      status = MCPDiagnostics.enrich(status)
      return try MCPToolResult.success(status)
    case "list_capture_targets":
      let input = try arguments.decode(ListCaptureTargetsRequest.self)
      guard case .listCaptureTargets(let targets) = try broker.send(.listCaptureTargets(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      return try MCPToolResult.success(targets)
    case "capture":
      let input = try arguments.decode(CaptureRequest.self)
      if input.waitForText != nil {
        // Older apps ignore new JSON fields. Never let them capture/write a preview
        // immediately when the caller requested a later matching frame.
        guard case .screenStatus(let status) = try broker.send(.screenStatus),
          status.capabilities.contains("wait_for_text") else {
          throw AgentError(code: .unavailable, message: "Update Snapin and reconnect MCP to wait for text.")
        }
      }
      guard case .capture(let artifact) = try broker.send(.capture(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      if let options = input.waitForText { try MCPToolResult.validateTextMatch(artifact, options: options) }
      return try MCPToolResult.success(artifact, artifact: artifact)
    case "find_text":
      let input = try arguments.decode(FindTextRequest.self)
      guard case .findText(let result) = try broker.send(.findText(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      return try MCPToolResult.success(result)
    case "edit_capture":
      let input = try arguments.decode(EditCaptureRequest.self)
      let artifact = try Self.editCapture(input, send: broker.send)
      return try MCPToolResult.success(artifact, artifact: artifact)
    case "get_last_capture":
      let input = try arguments.decode(GetLastCaptureRequest.self)
      guard case .getLastCapture(let artifact) = try broker.send(.getLastCapture(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      guard let artifact else { return MCPToolResult.noCapture() }
      return try MCPToolResult.success(artifact, artifact: artifact)
    case "process_capture":
      let input = try arguments.decode(ProcessCaptureRequest.self)
      guard case .processCapture(let artifact) = try broker.send(.processCapture(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      return try MCPToolResult.success(artifact, artifact: artifact)
    case "deliver_capture":
      let input = try arguments.decode(DeliverCaptureRequest.self)
      if input.action == .attachment {
        guard case .screenStatus(let status) = try broker.send(.screenStatus),
          status.capabilities.contains("task_attachment") else {
          throw AgentError(code: .unavailable, message: "Update Snapin and reconnect MCP to save task attachments.")
        }
      }
      guard case .deliverCapture(let result) = try broker.send(.deliverCapture(input)) else {
        throw AgentError(code: .internalError, message: "Unexpected broker response.")
      }
      if input.action == .attachment {
        guard result.action == .attachment, result.captureID == input.captureID, result.status == .completed,
          let path = result.path, path.hasPrefix("/"), path.lowercased().hasSuffix(".png") else {
          throw AgentError(code: .internalError, message: "The app did not confirm an attachment path.")
        }
        return try MCPToolResult.success(result, message: "Saved PNG attachment at \(path)")
      }
      return try MCPToolResult.success(result)
    default:
      throw AgentError(code: .invalidRequest, message: "Unsupported tool.")
    }
  }

  static func editCapture(_ input: EditCaptureRequest,
    send: (AgentRequestPayload) throws -> AgentResultPayload) throws -> CaptureArtifact {
    if input.action == .annotateText {
      guard case .screenStatus(let status) = try send(.screenStatus),
        status.capabilities.contains("text_annotation") else {
        throw AgentError(code: .unavailable, message: "Update Snapin and reconnect MCP for precise text annotations.")
      }
    }
    guard case .editCapture(let artifact) = try send(.editCapture(input)) else {
      throw AgentError(code: .internalError, message: "Unexpected broker response.")
    }
    if let target = input.textTarget {
      guard artifact.captureID == input.captureID,
        artifact.annotations?.contains(where: { $0.id == target.id && $0.kind == target.kind && $0.rect != nil }) == true else {
        throw AgentError(code: .internalError, message: "The app returned an image without the requested text annotation.")
      }
    }
    return artifact
  }

  private func write(_ response: JSONRPCResponse) {
    outputLock.lock(); defer { outputLock.unlock() }
    guard var data = try? encoder.encode(response) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
  }
}

private enum StdioFrame {
  case data(Data)
  case oversized
}

/// `Swift.readLine` allocates before a size check. This reader enforces the MCP request limit while
/// consuming stdin, and discards an oversized frame through its newline without retaining it.
private final class BoundedStdioReader {
  private var pending = Data()
  private var discarding = false
  private var reachedEOF = false

  func nextFrame(maximumBytes: Int) -> StdioFrame? {
    while true {
      if let newline = pending.firstIndex(of: 0x0A) {
        let line = Data(pending[..<newline])
        pending.removeSubrange(...newline)
        if discarding {
          discarding = false
          return .oversized
        }
        return line.count <= maximumBytes ? .data(line) : .oversized
      }
      if reachedEOF {
        guard !pending.isEmpty || discarding else { return nil }
        let line = pending
        pending.removeAll(keepingCapacity: true)
        if discarding { discarding = false; return .oversized }
        return line.count <= maximumBytes ? .data(line) : .oversized
      }
      if discarding {
        pending.removeAll(keepingCapacity: true)
      } else if pending.count > maximumBytes {
        discarding = true
        pending.removeAll(keepingCapacity: true)
      }
      // FileHandle.readData(ofLength:) may wait to fill its requested buffer on a live pipe.
      // POSIX read returns the bytes currently available, so a short JSON line is handled
      // immediately even when the MCP client keeps stdin open for the next request.
      var buffer = [UInt8](repeating: 0, count: 8 * 1_024)
      let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      if count <= 0 { reachedEOF = true } else { pending.append(contentsOf: buffer[..<count]) }
    }
  }
}
