import Darwin
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

final class AgentSocketRejectionTests: XCTestCase {
  func testUntrustedPeerReceivesBoundedDiagnosticWithoutSendingRequest() throws {
    var sockets: [Int32] = [-1, -1]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
    defer { sockets.forEach { close($0) } }
    AgentSocketServer.rejectUntrustedPeer(sockets[0])
    var bytes = [UInt8](repeating: 0, count: 1_024)
    let count = recv(sockets[1], &bytes, bytes.count, MSG_DONTWAIT)
    XCTAssertGreaterThan(count, 0)
    guard count > 0 else { return }
    XCTAssertLessThan(count, 1_024)
    XCTAssertEqual(bytes[count - 1], 0x0A)
    let response = try JSONDecoder().decode(AgentIPCResponse.self, from: Data(bytes[..<count]))
    XCTAssertEqual(response.id, "peer-rejected")
    XCTAssertNil(response.result)
    XCTAssertEqual(response.error?.code, .consentRequired)
    XCTAssertEqual(response.error?.details?["reason"], .string("helper_identity_rejected"))
  }

  func testClosedPeerDoesNotRaiseSIGPIPE() {
    var sockets: [Int32] = [-1, -1]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
    close(sockets[1])
    defer { close(sockets[0]) }
    AgentSocketServer.rejectUntrustedPeer(sockets[0])
  }
}
