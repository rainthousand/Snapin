import Darwin
import Foundation
import Security
import SnapinAgentProtocol

enum BrokerClientFailure: LocalizedError, Equatable {
  case tokenUnavailable
  case invalidSocketPath
  case connectionFailed(Int32)
  case transportFailed(String)
  case responseTooLarge
  case mismatchedResponse

  var errorDescription: String? {
    switch self {
    case .tokenUnavailable: "Snapin pairing token is unavailable or has unsafe permissions. Pair the MCP client in Snapin first."
    case .invalidSocketPath: "Snapin agent socket path is too long."
    case .connectionFailed(let code): "Could not connect to Snapin agent broker (errno \(code))."
    case .transportFailed(let detail): "Snapin agent broker transport failed: \(detail)"
    case .responseTooLarge: "Snapin agent broker response exceeded the safety limit."
    case .mismatchedResponse: "Snapin agent broker returned a mismatched response."
    }
  }
}

struct UnixSocketBrokerClient {
  static let defaultAgentDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Snapin/Agent", isDirectory: true)

  let socketURL: URL
  let tokenURL: URL

  init(socket socketURL: URL? = nil, tokenURL: URL? = nil) {
    let directory = Self.defaultAgentDirectory
    self.socketURL = socketURL ?? directory.appendingPathComponent("snapin.sock")
    self.tokenURL = tokenURL ?? directory.appendingPathComponent("pairing-token")
  }

  func send(_ payload: AgentRequestPayload) throws -> AgentResultPayload {
    try MCPRequestContext.cancellation?.check()
    // A long-lived MCP stdio process may survive replacement of its containing app.
    // Decide before opening a socket; never replay a request after uncertain delivery.
    if usesDefaultEndpoints, let helper = try BrokerInstalledHelper.replacementIfNeeded() {
      return try Self.relay(payload, through: helper)
    }
    return try sendDirect(payload)
  }

  private var usesDefaultEndpoints: Bool {
    socketURL == Self.defaultAgentDirectory.appendingPathComponent("snapin.sock")
      && tokenURL == Self.defaultAgentDirectory.appendingPathComponent("pairing-token")
  }

  private func sendDirect(_ payload: AgentRequestPayload) throws -> AgentResultPayload {
    let token: String
    do {
      token = try readPairingToken()
    } catch {
      try MCPRequestContext.cancellation?.check()
      Self.launchApplication()
      var discovered: String?
      for _ in 0..<20 {
        try MCPRequestContext.cancellation?.check()
        usleep(100_000)
        if let value = try? readPairingToken() { discovered = value; break }
      }
      guard let discovered else { throw error }
      token = discovered
    }
    let request = AgentIPCRequest(
      client: AgentClientIdentity(
        name: "snapin-mcp", version: MCPToolCatalog.helperVersion,
        processIdentifier: ProcessInfo.processInfo.processIdentifier,
        transport: Self.connectionTransport(arguments: CommandLine.arguments),
        toolsetVersion: MCPToolCatalog.toolsetVersion),
      authenticationToken: token, payload: payload)
    // Only observational requests may be retried after an ambiguous transport failure.
    // A request that can open a selection, copy, edit, pin, or export is never replayed.
    let response: AgentIPCResponse
    do { response = try exchange(request) }
    catch {
      try MCPRequestContext.cancellation?.check()
      guard BrokerTransportPolicy.mayRetry(payload: payload, after: error) else { throw error }
      usleep(150_000)
      try MCPRequestContext.cancellation?.check()
      response = try exchange(request)
    }
    // This fixed, data-free refusal precedes request parsing, so it cannot carry
    // our request ID. Accept only its specific error, never an uncorrelated result.
    if response.id == "peer-rejected", response.result == nil,
      let error = response.error, error.code == .consentRequired,
      error.details?["reason"] == .string("helper_identity_rejected")
    { throw error }
    if response.id == "connection-rejected", response.result == nil,
      let error = response.error, error.code == .unavailable,
      error.details?["reason"] == .string("broker_busy")
    { throw error }
    guard response.id == request.id else { throw BrokerClientFailure.mismatchedResponse }
    if let error = response.error { throw error }
    guard let result = response.result else { throw BrokerClientFailure.mismatchedResponse }
    return result
  }

  /// A relayed request says nothing about the original parent's version or cached tool list.
  /// Old parents forward only the payload, so do not label their replacement helper as direct.
  static func connectionTransport(arguments: [String]) -> AgentClientIdentity.Transport {
    arguments.dropFirst().contains(BrokerInstalledHelper.relayArgument)
      ? .installedHelperRelay : .direct
  }

  private func exchange(_ request: AgentIPCRequest) throws -> AgentIPCResponse {
    let descriptor: Int32
    do {
      descriptor = try connectSocket()
    } catch {
      try MCPRequestContext.cancellation?.check()
      Self.launchApplication()
      var connected: Int32?
      for _ in 0..<20 {
        try MCPRequestContext.cancellation?.check()
        usleep(100_000)
        if let socket = try? connectSocket() { connected = socket; break }
      }
      guard let connected else { throw error }
      descriptor = connected
    }
    let cancellation = MCPRequestContext.cancellation
    cancellation?.attach(descriptor: descriptor)
    defer { cancellation?.detach(descriptor: descriptor); Darwin.close(descriptor) }
    try cancellation?.check()
    // Retry only connection establishment. Once any request bytes have been written,
    // a timeout/EOF is ambiguous: replaying could launch a second capture or selection.
    var noSigPipe: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
    // The broker allows 75 seconds (130 for long capture/export). A former 25-second
    // default caused valid OCR/large captures to finish after the client had disconnected.
    var timeout = timeval(tv_sec: BrokerTransportPolicy.responseTimeout(for: request.payload),
      tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    var bytes = Array(try Self.encoder.encode(request))
    bytes.append(0x0A)
    try writeAll(bytes, to: descriptor)
    let response = try readLine(from: descriptor)
    return try BrokerResponseValidation.decode(response)
  }

  private func connectSocket() throws -> Int32 {
    var information = stat()
    guard lstat(socketURL.path, &information) == 0 else {
      throw BrokerClientFailure.connectionFailed(errno)
    }
    guard information.st_uid == geteuid(),
      information.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK),
      information.st_mode & mode_t(0o077) == 0
    else { throw BrokerClientFailure.connectionFailed(EACCES) }
    let path = socketURL.path.utf8CString
    guard path.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
      throw BrokerClientFailure.invalidSocketPath
    }
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw BrokerClientFailure.connectionFailed(errno) }
    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.initializeMemory(as: CChar.self, repeating: 0)
      path.withUnsafeBytes { source in buffer.copyBytes(from: source) }
    }
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let code = errno; Darwin.close(descriptor); throw BrokerClientFailure.connectionFailed(code)
    }
    var peerUser: uid_t = 0
    var peerGroup: gid_t = 0
    guard getpeereid(descriptor, &peerUser, &peerGroup) == 0, peerUser == geteuid() else {
      Darwin.close(descriptor); throw BrokerClientFailure.connectionFailed(EACCES)
    }
    var timeout = timeval(tv_sec: 25, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    return descriptor
  }

  /// Private, one-shot Agent IPC entry point. The parent forwards only a typed payload,
  /// never a token or request JSON through argv, the environment, or diagnostic logs.
  /// Bypassing send() here deliberately prevents chains of helper relays during upgrades.
  static func runSingleRequestRelayIfRequested() -> Bool {
    guard CommandLine.arguments.dropFirst().contains(BrokerInstalledHelper.relayArgument) else {
      return false
    }
    let deadline = DispatchWorkItem { _exit(1) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 145, execute: deadline)
    defer { deadline.cancel() }
    let response: AgentIPCResponse
    do {
      guard CommandLine.arguments.count == 2 else {
        throw AgentError(code: .invalidRequest, message: "Invalid private helper invocation.")
      }
      let data = try BrokerRelayFraming.readSingleMessage(
        from: STDIN_FILENO, maximumBytes: AgentIPCFraming.maximumRequestBytes)
      let payload = try decoder.decode(AgentRequestPayload.self, from: data)
      let result = try UnixSocketBrokerClient().sendDirect(payload)
      response = AgentIPCResponse(id: BrokerInstalledHelper.relayResponseID, result: result)
    } catch {
      response = AgentIPCResponse(id: BrokerInstalledHelper.relayResponseID,
        error: (error as? AgentError) ?? AgentError(code: .unavailable,
          message: "Snapin's current helper could not complete the request.",
          details: ["reason": .string("helper_relay_failed")]))
    }
    if var data = try? encoder.encode(response), data.count <= AgentIPCFraming.maximumResponseBytes {
      data.append(0x0A)
      _ = try? BrokerRelayFraming.write(data, to: STDOUT_FILENO)
    }
    return true
  }

  private static func relay(_ payload: AgentRequestPayload, through helper: URL) throws
    -> AgentResultPayload
  {
    var data = try encoder.encode(payload)
    guard data.count <= AgentIPCFraming.maximumRequestBytes else {
      throw AgentError(code: .invalidRequest, message: "Agent request exceeds the safety limit.")
    }
    data.append(0x0A)
    let process = Process()
    process.executableURL = helper
    process.arguments = [BrokerInstalledHelper.relayArgument]
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let deadline = DispatchWorkItem {
      // The child belongs exclusively to this request. SIGKILL also interrupts a
      // blocked pipe/socket; waitUntilExit below always reaps it, including timeouts.
      if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
    }
    try process.run()
    let cancellation = MCPRequestContext.cancellation
    cancellation?.attach(child: process)
    try? input.fileHandleForReading.close()
    try? output.fileHandleForWriting.close()
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    // --diagnose has its own 15-second process deadline. Reap a stalled relay before
    // that outer deadline can exit the diagnostic parent and leave an orphan child.
    let relayTimeout = CommandLine.arguments.contains("--diagnose") ? 12
      : BrokerTransportPolicy.responseTimeout(for: payload) + 2
    DispatchQueue.global().asyncAfter(
      deadline: .now() + Double(relayTimeout),
      execute: deadline)
    defer {
      cancellation?.detach(child: process)
      deadline.cancel()
      try? input.fileHandleForWriting.close()
      try? output.fileHandleForReading.close()
      if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
      process.waitUntilExit()
    }
    try BrokerRelayFraming.write(data, to: input.fileHandleForWriting.fileDescriptor)
    try input.fileHandleForWriting.close()
    let bytes = try BrokerRelayFraming.readSingleMessage(
      from: output.fileHandleForReading.fileDescriptor,
      maximumBytes: AgentIPCFraming.maximumResponseBytes)
    cancellation?.detach(child: process)
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
      throw AgentError(code: .unavailable, message: "Snapin helper update handoff failed. Reconnect MCP.",
        details: ["reason": .string("helper_relay_failed"), "recovery": .string("reconnect_mcp")])
    }
    let response = try BrokerResponseValidation.decode(bytes)
    guard response.id == BrokerInstalledHelper.relayResponseID else {
      throw BrokerClientFailure.mismatchedResponse
    }
    if let error = response.error { throw error }
    guard let result = response.result else { throw BrokerClientFailure.mismatchedResponse }
    return result
  }

  private func readPairingToken() throws -> String {
    let descriptor = open(tokenURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw BrokerClientFailure.tokenUnavailable }
    defer { Darwin.close(descriptor) }
    var information = stat()
    guard fstat(descriptor, &information) == 0,
      information.st_uid == geteuid(),
      information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
      information.st_mode & mode_t(0o077) == 0,
      information.st_size > 0, information.st_size <= 128
    else { throw BrokerClientFailure.tokenUnavailable }
    var bytes = [UInt8](repeating: 0, count: Int(information.st_size))
    var offset = 0
    let byteCount = bytes.count
    while offset < byteCount {
      let count = bytes.withUnsafeMutableBytes {
        Darwin.read(descriptor, $0.baseAddress!.advanced(by: offset), byteCount - offset)
      }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw BrokerClientFailure.tokenUnavailable }
      offset += count
    }
    guard let token = String(data: Data(bytes), encoding: .utf8), !token.isEmpty else {
      throw BrokerClientFailure.tokenUnavailable
    }
    return token
  }

  private func writeAll(_ bytes: [UInt8], to descriptor: Int32) throws {
    var written = 0
    while written < bytes.count {
      let count = bytes.withUnsafeBytes {
        Darwin.write(descriptor, $0.baseAddress!.advanced(by: written), bytes.count - written)
      }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw BrokerClientFailure.transportFailed("write errno \(errno)") }
      written += count
    }
  }

  private func readLine(from descriptor: Int32) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 8_192)
    while result.count <= AgentIPCFraming.maximumResponseBytes {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      if count < 0 { throw BrokerClientFailure.transportFailed("read errno \(errno)") }
      guard count > 0 else { throw BrokerClientFailure.transportFailed("unexpected EOF") }
      if let newline = buffer[..<count].firstIndex(of: 0x0A) {
        guard result.count + newline <= AgentIPCFraming.maximumResponseBytes else {
          throw BrokerClientFailure.responseTooLarge
        }
        result.append(contentsOf: buffer[..<newline])
        return result
      }
      result.append(contentsOf: buffer[..<count])
    }
    throw BrokerClientFailure.responseTooLarge
  }

  private static func launchApplication() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // Launch this helper's containing app, not an arbitrary old build indexed under the same ID.
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var path = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&path, &size) == 0 else { return }
    let appURL = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard appURL.pathExtension == "app" else { return }
    process.arguments = ["-gj", appURL.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try? process.run()
  }

  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; return encoder
  }()
  private static let decoder: JSONDecoder = {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
  }()
}

enum BrokerResponseValidation {
  /// A helper can outlive its app during replacement. Validate the same envelope on
  /// direct sockets and update relays, before treating either result as successful.
  /// Malformed broker JSON is a transport failure, not invalid caller arguments;
  /// it is deliberately not eligible for automatic replay of an operation.
  static func decode(_ data: Data) throws -> AgentIPCResponse {
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    guard let response = try? decoder.decode(AgentIPCResponse.self, from: data),
      response.protocolVersion == AgentProtocolVersion.current,
      (response.result == nil) != (response.error == nil)
    else { throw BrokerClientFailure.mismatchedResponse }
    return response
  }
}

enum BrokerTransportPolicy {
  static func mayRetry(payload: AgentRequestPayload, after error: Error) -> Bool {
    switch payload {
    case .screenStatus, .listCaptureTargets, .getLastCapture: break
    default: return false
    }
    guard let failure = error as? BrokerClientFailure else { return false }
    switch failure {
    case .connectionFailed(let code):
      return [ENOENT, ECONNREFUSED, ECONNRESET, EPIPE, ETIMEDOUT].contains(code)
    case .transportFailed: return true
    default: return false
    }
  }

  static func responseTimeout(for payload: AgentRequestPayload) -> Int {
    AgentRequestTiming.clientResponseTimeout(for: payload)
  }
}

struct BrokerHelperIdentity: Equatable {
  let identifier: String
  let executable: URL
  let certificate: Data?
  let codeHash: Data
}

enum BrokerInstalledHelper {
  static let applicationURL = URL(fileURLWithPath: "/Applications/Snapin.app", isDirectory: true)
  static let helperURL = applicationURL.appendingPathComponent("Contents/Helpers/snapin-mcp")
  static let relayArgument = "--broker-single-request"
  static let relayResponseID = "single-request-relay"

  static func replacementIfNeeded() throws -> URL? {
    // Never discover helpers by bundle ID, PATH, rollback directory, or request JSON.
    // Only a helper originally launched at this exact installation may hand off to it.
    guard launchExecutableURL() == helperURL else { return nil }
    guard hasCanonicalPath(helperURL), hasCanonicalPath(applicationURL) else {
      throw untrustedReplacement()
    }
    var runningCode: SecCode?
    guard SecCodeCopySelf([], &runningCode) == errSecSuccess, let runningCode,
      SecCodeCheckValidity(runningCode, [], nil) == errSecSuccess
    else { throw untrustedReplacement() }
    var runningStaticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(runningCode, [], &runningStaticCode) == errSecSuccess,
      let runningStaticCode
    else { throw untrustedReplacement() }
    let running = try identity(of: runningStaticCode)
    var installedCode: SecStaticCode?
    guard SecStaticCodeCreateWithPath(helperURL as CFURL, [], &installedCode) == errSecSuccess,
      let installedCode
    else { throw untrustedReplacement() }
    let installed = try identity(of: installedCode)
    // The common case does not validate the complete app resource seal on every call.
    // The socket server will still independently validate the actual running peer.
    guard running.executable.standardizedFileURL != helperURL
      || running.codeHash != installed.codeHash else { return nil }

    let strictFlags = SecCSFlags(rawValue:
      kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    guard SecStaticCodeCheckValidity(installedCode, strictFlags, nil) == errSecSuccess else {
      throw untrustedReplacement()
    }
    var installedApplication: SecStaticCode?
    guard SecStaticCodeCreateWithPath(applicationURL as CFURL, [], &installedApplication) == errSecSuccess,
      let installedApplication,
      SecStaticCodeCheckValidity(installedApplication, strictFlags, nil) == errSecSuccess
    else { throw untrustedReplacement() }
    let application = try identity(of: installedApplication)
    guard trustedReplacement(running: running, installed: installed, application: application) else {
      throw untrustedReplacement()
    }
    return helperURL
  }

  static func trustedReplacement(running: BrokerHelperIdentity, installed: BrokerHelperIdentity,
    application: BrokerHelperIdentity) -> Bool
  {
    guard running.identifier == "local.screenpin.mcp", installed.identifier == "local.screenpin.mcp",
      application.identifier == "local.screenpin.app",
      installed.executable.standardizedFileURL == helperURL,
      application.executable.standardizedFileURL
        == applicationURL.appendingPathComponent("Contents/MacOS/ScreenPin"),
      let trustedCertificate = running.certificate, !trustedCertificate.isEmpty,
      installed.certificate == trustedCertificate, application.certificate == trustedCertificate,
      !running.codeHash.isEmpty, !installed.codeHash.isEmpty
    else { return false }
    return true
  }

  static func hasCanonicalPath(_ url: URL) -> Bool {
    url.standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
  }

  private static func identity(of code: SecStaticCode) throws -> BrokerHelperIdentity {
    var information: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
      &information) == errSecSuccess, let values = information as? [String: Any],
      let identifier = values[kSecCodeInfoIdentifier as String] as? String,
      let executable = values[kSecCodeInfoMainExecutable as String] as? URL,
      let codeHash = values[kSecCodeInfoUnique as String] as? Data
    else { throw untrustedReplacement() }
    let certificate = (values[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
      .map { SecCertificateCopyData($0) as Data }
    return BrokerHelperIdentity(identifier: identifier, executable: executable,
      certificate: certificate, codeHash: codeHash)
  }

  private static func launchExecutableURL() -> URL? {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    guard size > 0, size <= 32_768 else { return nil }
    var bytes = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&bytes, &size) == 0 else { return nil }
    return URL(fileURLWithPath: String(cString: bytes)).standardizedFileURL
  }

  private static func untrustedReplacement() -> AgentError {
    AgentError(code: .consentRequired,
      message: "Snapin's installed MCP helper changed and could not be verified. Reinstall Snapin and reconnect MCP.",
      details: ["reason": .string("helper_update_untrusted"),
        "recovery": .string("reinstall_and_reconnect_mcp")])
  }
}

enum BrokerRelayFraming {
  /// Unlike the general socket protocol this private pipe must reach EOF after exactly
  /// one bounded JSON line; trailing requests/output are rejected rather than ignored.
  static func readSingleMessage(from descriptor: Int32, maximumBytes: Int) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 8_192)
    var hasNewline = false
    while true {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw BrokerClientFailure.transportFailed("relay read failed") }
      if count == 0 {
        guard hasNewline, !result.isEmpty else {
          throw BrokerClientFailure.transportFailed("incomplete relay response")
        }
        return result
      }
      guard !hasNewline else { throw BrokerClientFailure.mismatchedResponse }
      if let newline = buffer[..<count].firstIndex(of: 0x0A) {
        guard newline == count - 1 else { throw BrokerClientFailure.mismatchedResponse }
        guard result.count + newline <= maximumBytes else { throw BrokerClientFailure.responseTooLarge }
        result.append(contentsOf: buffer[..<newline])
        hasNewline = true
      } else {
        guard result.count + count <= maximumBytes else { throw BrokerClientFailure.responseTooLarge }
        result.append(contentsOf: buffer[..<count])
      }
    }
  }

  static func write(_ data: Data, to descriptor: Int32) throws {
    var written = 0
    try data.withUnsafeBytes { bytes in
      while written < data.count {
        let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: written),
          data.count - written)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw BrokerClientFailure.transportFailed("relay write failed") }
        written += count
      }
    }
  }
}
