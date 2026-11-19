import Darwin
import Foundation
import SnapinAgentProtocol

/// The UI process owns the only screen-capture permission. This server accepts authenticated,
/// same-user requests from the bundled stdio helper and never exposes a network listener.
final class AgentSocketServer: @unchecked Sendable {
  typealias Handler = @Sendable (AgentIPCRequest) async -> AgentIPCResponse

  private let socketURL: URL
  private let peerValidator: AgentPeerValidator
  private let signatureValidator: AgentCodeSignatureValidator
  private let queue = DispatchQueue(label: "local.screenpin.agent.socket", qos: .userInitiated)
  private let connectionQueue = DispatchQueue(label: "local.screenpin.agent.connections",
    qos: .userInitiated, attributes: .concurrent)
  private let lock = NSLock()
  private var descriptor: Int32 = -1
  private var source: DispatchSourceRead?
  private var generation: UUID?
  private var socketIdentity: AgentSocketPathIdentity?
  private var activeConnections = 0
  private let maximumConnections = 8

  init(socketURL: URL, peerValidator: AgentPeerValidator = AgentPeerValidator(),
    signatureValidator: AgentCodeSignatureValidator = AgentCodeSignatureValidator())
  {
    self.socketURL = socketURL
    self.peerValidator = peerValidator
    self.signatureValidator = signatureValidator
  }

  deinit { stop() }

  func start(handler: @escaping Handler) throws {
    lock.lock()
    defer { lock.unlock() }
    guard descriptor < 0 else { return }
    try removeStaleSocket()

    let path = socketURL.path.utf8CString
    guard path.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
      throw AgentSocketFailure.pathTooLong
    }
    let listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else { throw AgentSocketFailure.system("socket", errno) }
    _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      destination.initializeMemory(as: CChar.self, repeating: 0)
      path.withUnsafeBytes { source in destination.copyBytes(from: source) }
    }
    let bound = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0 else {
      let code = errno; Darwin.close(listener); throw AgentSocketFailure.system("bind", code)
    }
    guard chmod(socketURL.path, mode_t(0o600)) == 0 else {
      let code = errno; Darwin.close(listener); unlink(socketURL.path)
      throw AgentSocketFailure.system("protect-socket", code)
    }
    guard Darwin.listen(listener, 8) == 0 else {
      let code = errno; Darwin.close(listener); unlink(socketURL.path)
      throw AgentSocketFailure.system("listen", code)
    }
    _ = fcntl(listener, F_SETFL, O_NONBLOCK)
    descriptor = listener
    let generation = UUID()
    self.generation = generation
    socketIdentity = AgentSocketPathIdentity(socketURL: socketURL)
    let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
    source.setEventHandler { [weak self] in
      self?.acceptAvailable(listener: listener, generation: generation, handler: handler)
    }
    // Closing only after the source's last event prevents a stopped listener descriptor
    // from being reused for an unrelated file while an old accept handler still runs.
    source.setCancelHandler { Darwin.close(listener) }
    self.source = source
    source.resume()
  }

  func stop() {
    lock.lock()
    descriptor = -1
    generation = nil
    let currentSource = source
    source = nil
    let ownedSocket = socketIdentity
    socketIdentity = nil
    currentSource?.cancel()
    // A stop/restart, or another broker replacing this path, must not unlink the new socket.
    if ownedSocket?.stillOwns(socketURL: socketURL) == true { unlink(socketURL.path) }
    lock.unlock()
  }

  private func acceptAvailable(listener: Int32, generation: UUID, handler: @escaping Handler) {
    while true {
      lock.lock()
      let isCurrent = descriptor == listener && self.generation == generation
      lock.unlock()
      guard isCurrent else { return }
      let client = Darwin.accept(listener, nil, nil)
      if client < 0 {
        if errno == EINTR { continue }
        return
      }
      // Darwin inherits the listener's O_NONBLOCK flag. Client IO uses bounded blocking
      // operations on Dispatch threads; otherwise a large PNG write can fail with EAGAIN
      // after only its first chunk, leaving the helper with a truncated JSON response.
      let flags = fcntl(client, F_GETFL)
      guard flags >= 0, fcntl(client, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
        Darwin.close(client)
        continue
      }
      _ = fcntl(client, F_SETFD, FD_CLOEXEC)
      do {
        try peerValidator.validate(socketDescriptor: client)
        try signatureValidator.validate(socketDescriptor: client)
      } catch {
        // No request is read or dispatched for an untrusted peer. A tiny nonblocking
        // diagnostic lets updated helpers explain stale connections after app updates.
        Self.rejectUntrustedPeer(client,
          diagnosticReason: (error as? AgentCodeSignatureValidationError)?.diagnosticReason)
        Darwin.close(client)
        continue
      }
      lock.lock()
      guard self.generation == generation, activeConnections < maximumConnections else {
        lock.unlock()
        Self.rejectBusyPeer(client)
        Darwin.close(client)
        continue
      }
      activeConnections += 1
      lock.unlock()
      connectionQueue.async { [weak self] in
        defer { self?.connectionFinished() }
        Self.serve(client, handler: handler)
      }
    }
  }

  static func rejectUntrustedPeer(_ descriptor: Int32, diagnosticReason: String? = nil) {
    var details: [String: JSONValue] = ["reason": .string("helper_identity_rejected"),
      "recovery": .string("reconnect_mcp")]
    if let diagnosticReason { details["trustFailure"] = .string(diagnosticReason) }
    let response = AgentIPCResponse(id: "peer-rejected", error: AgentError(
      code: .consentRequired,
      message: "Snapin could not verify this MCP helper. Reconnect the MCP client after updating Snapin.",
      details: details))
    sendPreflightDiagnostic(response, to: descriptor)
  }

  static func rejectBusyPeer(_ descriptor: Int32) {
    sendPreflightDiagnostic(AgentIPCResponse(id: "connection-rejected", error: AgentError(
      code: .unavailable, message: "Snapin is busy with other Agent requests. Try again shortly.",
      details: ["reason": .string("broker_busy"), "retryable": .bool(true)])), to: descriptor)
  }

  private static func sendPreflightDiagnostic(_ response: AgentIPCResponse, to descriptor: Int32) {
    var noSigPipe: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
      socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
    guard var bytes = try? JSONEncoder().encode(response), bytes.count < 1_024 else { return }
    bytes.append(0x0A)
    // Never block the accept queue on an unauthenticated process, and never retry.
    bytes.withUnsafeBytes { buffer in
      _ = Darwin.send(descriptor, buffer.baseAddress, buffer.count, MSG_DONTWAIT | MSG_NOSIGNAL)
    }
  }

  private static func serve(_ descriptor: Int32, handler: @escaping Handler) {
    defer { Darwin.close(descriptor) }
    var noSigPipe: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
      socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    let response: AgentIPCResponse
    do {
      let requestData = try readLine(from: descriptor)
      let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
      let request = try decoder.decode(AgentIPCRequest.self, from: requestData)
      // Blocking Unix IO stays on Dispatch threads, never the Swift cooperative executor.
      let pending = AgentSocketReply()
      let work = Task { pending.finish(await handler(request)) }
      let waitSeconds = Double(AgentRequestTiming.serverReplyTimeout(for: request.payload))
      let deadline = DispatchTime.now() + waitSeconds
      var ready = false
      while DispatchTime.now() < deadline {
        if pending.ready.wait(timeout: .now() + 0.05) == .success { ready = true; break }
        if AgentSocketDisconnect.hasDisconnected(descriptor) {
          // This task belongs exclusively to this accepted socket. Its cancellation cannot
          // release a newer broker request's activity or clear another capture's cache.
          work.cancel()
          return
        }
      }
      if ready, let reply = pending.value {
        response = reply
      } else {
        work.cancel()
        response = AgentIPCResponse(id: request.id,
          error: AgentError(code: .unavailable, message: "Snapin capture timed out."))
      }
    } catch {
      response = AgentIPCResponse(id: "invalid", error: AgentError(
        code: .invalidRequest, message: "Invalid local Agent request."))
    }
    do {
      let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
      var data = try encoder.encode(response)
      guard data.count <= AgentIPCFraming.maximumResponseBytes else { return }
      data.append(0x0A)
      try writeAll(data, to: descriptor)
    } catch {
      return
    }
  }

  private static func readLine(from descriptor: Int32) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
    while result.count <= AgentIPCFraming.maximumRequestBytes {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw AgentSocketFailure.unexpectedEOF }
      if let newline = buffer[..<count].firstIndex(of: 0x0A) {
        guard result.count + newline <= AgentIPCFraming.maximumRequestBytes else {
          throw AgentSocketFailure.payloadTooLarge
        }
        result.append(contentsOf: buffer[..<newline])
        return result
      }
      guard result.count + count <= AgentIPCFraming.maximumRequestBytes else {
        throw AgentSocketFailure.payloadTooLarge
      }
      result.append(contentsOf: buffer[..<count])
    }
    throw AgentSocketFailure.payloadTooLarge
  }

  private static func writeAll(_ data: Data, to descriptor: Int32) throws {
    var sent = 0
    try data.withUnsafeBytes { bytes in
      while sent < data.count {
        let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: sent), data.count - sent)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw AgentSocketFailure.system("write", errno) }
        sent += count
      }
    }
  }

  private func removeStaleSocket() throws {
    var information = stat()
    guard lstat(socketURL.path, &information) == 0 else {
      if errno == ENOENT { return }
      throw AgentSocketFailure.system("inspect-socket", errno)
    }
    guard information.st_uid == geteuid(),
      information.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
    else { throw AgentSocketFailure.unsafeExistingPath }
    guard unlink(socketURL.path) == 0 else {
      throw AgentSocketFailure.system("remove-stale-socket", errno)
    }
  }

  private func connectionFinished() {
    lock.lock()
    activeConnections = max(0, activeConnections - 1)
    lock.unlock()
  }
}

enum AgentSocketDisconnect {
  static func hasDisconnected(_ descriptor: Int32) -> Bool {
    var state = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
    guard Darwin.poll(&state, 1, 0) > 0 else { return false }
    if state.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return true }
    guard state.revents & Int16(POLLIN) != 0 else { return false }
    var byte: UInt8 = 0
    // Peek does not consume the client's data or block a Dispatch thread.
    let count = Darwin.recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
    return count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
  }
}

struct AgentSocketPathIdentity: Equatable {
  let device: dev_t
  let inode: ino_t

  init?(socketURL: URL) {
    var information = stat()
    guard lstat(socketURL.path, &information) == 0,
      information.st_uid == geteuid(),
      information.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK)
    else { return nil }
    device = information.st_dev
    inode = information.st_ino
  }

  func stillOwns(socketURL: URL) -> Bool { Self(socketURL: socketURL) == self }
}

private final class AgentSocketReply: @unchecked Sendable {
  let ready = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var response: AgentIPCResponse?
  var value: AgentIPCResponse? {
    lock.lock(); defer { lock.unlock() }
    return response
  }
  func finish(_ value: AgentIPCResponse) {
    lock.lock(); response = value; lock.unlock()
    ready.signal()
  }
}

enum AgentSocketFailure: Error, LocalizedError {
  case pathTooLong
  case unsafeExistingPath
  case unexpectedEOF
  case payloadTooLarge
  case system(String, Int32)

  var errorDescription: String? {
    switch self {
    case .pathTooLong: "Agent socket path is too long."
    case .unsafeExistingPath: "Agent socket path is occupied by an unsafe file."
    case .unexpectedEOF: "Agent request ended unexpectedly."
    case .payloadTooLarge: "Agent request exceeds the safety limit."
    case .system(let operation, let code): "Agent socket operation \(operation) failed (\(code))."
    }
  }
}
