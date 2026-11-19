import Darwin
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

final class AgentConnectionReliabilityTests: XCTestCase {
  private let appURL = URL(fileURLWithPath: "/Applications/Snapin.app")
  private var helperURL: URL { appURL.appendingPathComponent("Contents/Helpers/snapin-mcp") }

  func testTrustPolicyAcceptsOnlyCurrentInstallationAndMatchingCertificate() throws {
    let policy = AgentHelperTrustPolicy(helperURL: helperURL, helperIdentifier: "local.screenpin.mcp")
    let app = identity("local.screenpin.app", appURL.appendingPathComponent("Contents/MacOS/ScreenPin"))
    try policy.validate(peer: identity("local.screenpin.mcp", helperURL), application: app)
    for rejectedURL in [
      URL(fileURLWithPath: "/tmp/old/Snapin.rollback/Contents/Helpers/snapin-mcp"),
      URL(fileURLWithPath: "/Applications/Snapin-copy.app/Contents/Helpers/snapin-mcp"),
      URL(fileURLWithPath: "/tmp/snapin-mcp"),
    ] {
      XCTAssertThrowsError(try policy.validate(peer: identity("local.screenpin.mcp", rejectedURL),
        application: app)) {
        XCTAssertEqual($0 as? AgentCodeSignatureValidationError, .unexpectedExecutable)
      }
    }
    XCTAssertThrowsError(try policy.validate(peer: identity("local.other.mcp", helperURL),
      application: app)) {
      XCTAssertEqual($0 as? AgentCodeSignatureValidationError, .unexpectedIdentifier)
    }
    for certificate in [nil, Data(), Data([99])] as [Data?] {
      XCTAssertThrowsError(try policy.validate(peer: identity("local.screenpin.mcp", helperURL,
        certificate: certificate), application: app)) {
        XCTAssertEqual($0 as? AgentCodeSignatureValidationError, .certificateMismatch)
      }
    }
  }

  func testStoppingServerThatNeverStartedDoesNotRemoveAnotherSocket() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("broker.sock")
    let socket = try boundSocket(at: url)
    defer { Darwin.close(socket) }
    AgentSocketServer(socketURL: url).stop()
    XCTAssertNotNil(AgentSocketPathIdentity(socketURL: url))
  }

  func testStoppingOldServerDoesNotUnlinkReplacementSocket() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("broker.sock")
    let replacementURL = root.appendingPathComponent("next.sock")
    let server = AgentSocketServer(socketURL: url)
    try server.start(handler: statusReply)
    let oldIdentity = try XCTUnwrap(AgentSocketPathIdentity(socketURL: url))
    let replacement = try boundSocket(at: replacementURL)
    defer { Darwin.close(replacement) }
    try FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: replacementURL, to: url)
    XCTAssertFalse(oldIdentity.stillOwns(socketURL: url))
    server.stop()
    XCTAssertNotNil(AgentSocketPathIdentity(socketURL: url))
  }

  func testRepeatedStopStartKeepsNewSocketAndRemovesOnlyOwnedSocket() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("broker.sock")
    let server = AgentSocketServer(socketURL: url)
    defer { server.stop() }
    for _ in 0..<10 {
      try server.start(handler: statusReply)
      XCTAssertNotNil(AgentSocketPathIdentity(socketURL: url))
      server.stop()
      XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    try server.start(handler: statusReply)
    XCTAssertNotNil(AgentSocketPathIdentity(socketURL: url))
  }

  func testRejectionDiagnosticExplainsUpgradeWithoutLeakingPathOrCertificate() throws {
    let response = try diagnostic { descriptor in
      AgentSocketServer.rejectUntrustedPeer(descriptor,
        diagnosticReason: AgentCodeSignatureValidationError.unexpectedExecutable.diagnosticReason)
    }
    XCTAssertEqual(response.error?.details?["trustFailure"], .string("helper_installation_changed"))
    XCTAssertEqual(response.error?.details?["recovery"], .string("reconnect_mcp"))
    XCTAssertEqual(response.error?.details?["reason"], .string("helper_identity_rejected"))
    XCTAssertFalse(String(decoding: try JSONEncoder().encode(response), as: UTF8.self).contains("/Users/"))
  }

  func testBusyPreflightIsAnExplicitErrorNotASilentEOF() throws {
    let response = try diagnostic { AgentSocketServer.rejectBusyPeer($0) }
    XCTAssertEqual(response.id, "connection-rejected")
    XCTAssertNil(response.result)
    XCTAssertEqual(response.error?.code, .unavailable)
    XCTAssertEqual(response.error?.details?["reason"], .string("broker_busy"))
  }

  private func identity(_ identifier: String, _ executable: URL,
    certificate: Data? = Data([1, 2, 3])) -> AgentSignedProcessIdentity
  {
    AgentSignedProcessIdentity(identifier: identifier, executable: executable,
      leafCertificate: certificate)
  }

  private func temporaryDirectory() throws -> URL {
    let root = URL(fileURLWithPath: "/tmp/snp-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return root
  }

  private func boundSocket(at url: URL) throws -> Int32 {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.ENFILE) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = url.path.utf8CString
    guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
      Darwin.close(descriptor)
      throw POSIXError(.ENAMETOOLONG)
    }
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      path.withUnsafeBytes { destination.copyBytes(from: $0) }
    }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      Darwin.close(descriptor)
      throw failure
    }
    return descriptor
  }

  private func diagnostic(_ send: (Int32) -> Void) throws -> AgentIPCResponse {
    var sockets: [Int32] = [-1, -1]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
    defer { sockets.forEach { Darwin.close($0) } }
    send(sockets[0])
    var bytes = [UInt8](repeating: 0, count: 1_024)
    let count = recv(sockets[1], &bytes, bytes.count, MSG_DONTWAIT)
    XCTAssertGreaterThan(count, 0)
    return try JSONDecoder().decode(AgentIPCResponse.self, from: Data(bytes.prefix(max(0, count))))
  }
}

private let statusReply: AgentSocketServer.Handler = { request in
  AgentIPCResponse(id: request.id, result: .screenStatus(ScreenStatusResult(
    appVersion: "1.0.0", permission: .denied, broker: .ready)))
}
