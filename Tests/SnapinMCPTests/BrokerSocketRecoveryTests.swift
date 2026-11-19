import Darwin
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import SnapinMCP

/// Exercise real Unix IO using only a private test directory. These tests never
/// use the installed app's pairing token, broker, clipboard, or screen capture.
final class BrokerSocketRecoveryTests: XCTestCase {
  func testObservationRetriesOneDisconnectedExchangeThenSucceeds() throws {
    let broker = try PrivateTestBroker(replies: [.disconnect, .status])
    defer { broker.dispose() }
    let result = try broker.client.send(.screenStatus)
    XCTAssertEqual(result, .screenStatus(PrivateTestBroker.status))
    broker.assertFinished()
    XCTAssertEqual(broker.requests.map(\.payload.method), [.screenStatus, .screenStatus])
    XCTAssertEqual(broker.requests.first?.id, broker.requests.last?.id)
  }

  func testAmbiguousCaptureIsNotReplayedAndNextExplicitRequestWorks() throws {
    let broker = try PrivateTestBroker(replies: [.disconnect, .status])
    defer { broker.dispose() }
    XCTAssertThrowsError(try broker.client.send(.capture(CaptureRequest(
      target: .userSelection, purpose: "private transport test")))) {
      XCTAssertEqual($0 as? BrokerClientFailure, .transportFailed("unexpected EOF"))
    }
    XCTAssertEqual(try broker.client.send(.screenStatus), .screenStatus(PrivateTestBroker.status))
    broker.assertFinished()
    XCTAssertEqual(broker.requests.map(\.payload.method), [.capture, .screenStatus])
    XCTAssertNotEqual(broker.requests.first?.id, broker.requests.last?.id)
  }

  func testMalformedOrIncompatibleResponseIsNotRetriedAndLaterRequestWorks() throws {
    for reply in [PrivateTestBroker.Reply.malformed, .wrongProtocol, .bothOutcomes, .wrongID] {
      let broker = try PrivateTestBroker(replies: [reply, .status])
      defer { broker.dispose() }
      XCTAssertThrowsError(try broker.client.send(.screenStatus)) {
        XCTAssertEqual($0 as? BrokerClientFailure, .mismatchedResponse)
      }
      XCTAssertEqual(try broker.client.send(.screenStatus), .screenStatus(PrivateTestBroker.status))
      broker.assertFinished()
      XCTAssertEqual(broker.requests.count, 2)
      XCTAssertNotEqual(broker.requests.first?.id, broker.requests.last?.id)
    }
  }

  func testCancellationInterruptsPendingSocketAndCannotCancelNextRequest() throws {
    let broker = try PrivateTestBroker(replies: [.waitForDisconnect, .status])
    defer { broker.dispose() }
    let token = MCPRequestCancellation()
    let cancellationFinished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      if broker.requestReceived.wait(timeout: .now() + 2) == .success { token.cancel() }
      cancellationFinished.signal()
    }
    XCTAssertThrowsError(try MCPRequestContext.$cancellation.withValue(token) {
      try broker.client.send(.capture(CaptureRequest(
        target: .userSelection, purpose: "private cancellation test")))
    }) {
      XCTAssertEqual(($0 as? AgentError)?.code, .cancelled)
    }
    XCTAssertEqual(cancellationFinished.wait(timeout: .now() + 2), .success)
    // The previous token has detached its descriptor; a late notification cannot
    // shut down a descriptor reused by this new explicit operation.
    token.cancel()
    XCTAssertEqual(try broker.client.send(.screenStatus), .screenStatus(PrivateTestBroker.status))
    broker.assertFinished()
    XCTAssertEqual(broker.requests.map(\.payload.method), [.capture, .screenStatus])
  }
}

private final class PrivateTestBroker: @unchecked Sendable {
  enum Reply: Sendable { case status, disconnect, malformed, wrongProtocol, bothOutcomes, wrongID, waitForDisconnect }
  static let status = ScreenStatusResult(appVersion: "test", permission: .granted, broker: .ready)
  let requestReceived = DispatchSemaphore(value: 0)
  private let completed = DispatchSemaphore(value: 0)
  private let root: URL
  private let listener: Int32
  private let socketURL: URL
  private let lock = NSLock()
  private var recorded: [AgentIPCRequest] = []
  private var errors: [String] = []
  var requests: [AgentIPCRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
  let client: UnixSocketBrokerClient

  init(replies: [Reply]) throws {
    root = URL(fileURLWithPath: "/private/tmp/snp-wire-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    socketURL = root.appendingPathComponent("broker.sock")
    let tokenURL = root.appendingPathComponent("token")
    try Data("private-test-token".utf8).write(to: tokenURL)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
    client = UnixSocketBrokerClient(socket: socketURL, tokenURL: tokenURL)
    listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else { throw POSIXError(.ENFILE) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = socketURL.path.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
    }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard bound == 0, chmod(socketURL.path, mode_t(0o600)) == 0,
      Darwin.listen(listener, 4) == 0 else { throw POSIXError(.EIO) }
    DispatchQueue.global().async { [self] in
      defer { completed.signal() }
      do { for reply in replies { try serve(reply) } }
      catch { lock.lock(); errors.append(String(describing: error)); lock.unlock() }
    }
  }

  func assertFinished(file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(completed.wait(timeout: .now() + 3), .success, file: file, line: line)
    completed.signal()
    lock.lock(); let failures = errors; lock.unlock()
    XCTAssertEqual(failures, [], file: file, line: line)
  }

  func dispose() {
    // Every accept/read has a two-second bound; avoid closing a descriptor that
    // its worker might still be using or having it reused by another test.
    if completed.wait(timeout: .now() + 3) == .success {
      Darwin.close(listener)
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func serve(_ reply: Reply) throws {
    var available = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&available, 1, 2_000) > 0 else { throw POSIXError(.ETIMEDOUT) }
    let descriptor = Darwin.accept(listener, nil, nil)
    guard descriptor >= 0 else { throw POSIXError(.ECONNABORTED) }
    defer { Darwin.close(descriptor) }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout,
      socklen_t(MemoryLayout.size(ofValue: timeout)))
    var noSigPipe: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
      socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
    let request = try readRequest(descriptor)
    lock.lock(); recorded.append(request); lock.unlock()
    requestReceived.signal()
    if case .disconnect = reply { return }
    if case .waitForDisconnect = reply {
      var byte: UInt8 = 0
      guard Darwin.read(descriptor, &byte, 1) == 0 else { throw POSIXError(.ETIMEDOUT) }
      return
    }
    var response = AgentIPCResponse(id: request.id, result: .screenStatus(Self.status))
    switch reply {
    case .wrongProtocol: response.protocolVersion += 1
    case .wrongID: response.id = "another-request"
    case .bothOutcomes: response.error = AgentError(code: .unavailable, message: "test")
    default: break
    }
    var data = try reply == .malformed ? Data("broken JSON".utf8) : JSONEncoder().encode(response)
    data.append(0x0A)
    try BrokerRelayFraming.write(data, to: descriptor)
  }

  private func readRequest(_ descriptor: Int32) throws -> AgentIPCRequest {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while result.count <= AgentIPCFraming.maximumRequestBytes {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      guard count > 0 else { throw POSIXError(.EIO) }
      if let newline = buffer[..<count].firstIndex(of: 0x0A) {
        result.append(contentsOf: buffer[..<newline])
        return try JSONDecoder().decode(AgentIPCRequest.self, from: result)
      }
      result.append(contentsOf: buffer[..<count])
    }
    throw POSIXError(.EMSGSIZE)
  }
}
