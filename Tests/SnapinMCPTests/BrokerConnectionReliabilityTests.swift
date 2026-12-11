import Darwin
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import SnapinMCP

final class BrokerConnectionReliabilityTests: XCTestCase {
  func testConnectionFeedbackDistinguishesCurrentHelperFromUnknownOriginRelay() {
    XCTAssertEqual(UnixSocketBrokerClient.connectionTransport(arguments: ["snapin-mcp"]), .direct)
    XCTAssertEqual(UnixSocketBrokerClient.connectionTransport(arguments: ["snapin-mcp", "--diagnose"]), .direct)
    XCTAssertEqual(UnixSocketBrokerClient.connectionTransport(arguments:
      ["snapin-mcp", BrokerInstalledHelper.relayArgument]), .installedHelperRelay)
  }

  func testOnlyObservationalRequestsMayRetryAnAmbiguousDisconnect() {
    let readOnly: [AgentRequestPayload] = [.screenStatus,
      .listCaptureTargets(ListCaptureTargetsRequest()), .getLastCapture(GetLastCaptureRequest())]
    for request in readOnly {
      XCTAssertTrue(BrokerTransportPolicy.mayRetry(payload: request,
        after: BrokerClientFailure.transportFailed("unexpected EOF")))
      XCTAssertTrue(BrokerTransportPolicy.mayRetry(payload: request,
        after: BrokerClientFailure.connectionFailed(ECONNRESET)))
      XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: request,
        after: BrokerClientFailure.connectionFailed(EACCES)))
      XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: request,
        after: BrokerClientFailure.mismatchedResponse))
      XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: request,
        after: AgentError(code: .permissionRequired, message: "No permission")))
    }
    let mutation: [AgentRequestPayload] = [
      .capture(CaptureRequest(target: .frontmostWindow, purpose: "test")),
      .capture(CaptureRequest(target: .userSelection, purpose: "test")),
      .capture(CaptureRequest(target: .userScrolling, purpose: "test")),
      .editCapture(EditCaptureRequest(captureID: "a", action: .undo)),
      .processCapture(ProcessCaptureRequest(action: .compare, captureIDs: ["a", "b"])),
    ] + CaptureDeliveryAction.allTestActions.map {
      .deliverCapture(DeliverCaptureRequest(captureID: "a", action: $0))
    }
    for request in mutation {
      XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: request,
        after: BrokerClientFailure.transportFailed("unexpected EOF")))
    }
  }

  func testClientWaitAlwaysOutlastsApplicationAndServerDeadlines() {
    let requests: [AgentRequestPayload] = [.screenStatus,
      .capture(CaptureRequest(target: .frontmostWindow, purpose: "test")),
      .capture(CaptureRequest(target: .userSelection, purpose: "test")),
      .capture(CaptureRequest(target: .userScrolling, purpose: "test")),
    ] + CaptureDeliveryAction.allTestActions.map {
      .deliverCapture(DeliverCaptureRequest(captureID: "a", action: $0))
    }
    for request in requests {
      XCTAssertGreaterThan(BrokerTransportPolicy.responseTimeout(for: request),
        AgentRequestTiming.serverReplyTimeout(for: request))
      XCTAssertGreaterThan(AgentRequestTiming.serverReplyTimeout(for: request),
        Int(AgentRequestTiming.operationTimeout(for: request)))
    }
  }

  func testDirectAndRelayedResponsesRequireCurrentProtocolAndExactlyOneOutcome() throws {
    let status = AgentResultPayload.screenStatus(ScreenStatusResult(
      appVersion: "test", permission: .granted, broker: .ready))
    let failure = AgentError(code: .unavailable, message: "test")
    let valid = AgentIPCResponse(id: "request", result: status)
    XCTAssertEqual(try BrokerResponseValidation.decode(JSONEncoder().encode(valid)), valid)
    let validFailure = AgentIPCResponse(id: "request", error: failure)
    XCTAssertEqual(try BrokerResponseValidation.decode(JSONEncoder().encode(validFailure)), validFailure)
    for invalid in [
      AgentIPCResponse(protocolVersion: AgentProtocolVersion.current + 1, id: "request", result: status),
      AgentIPCResponse(id: "request", result: status, error: failure),
      AgentIPCResponse(id: "request"),
    ] {
      XCTAssertThrowsError(try BrokerResponseValidation.decode(JSONEncoder().encode(invalid))) {
        XCTAssertEqual($0 as? BrokerClientFailure, .mismatchedResponse)
      }
    }
    for invalidJSON in [Data("broken".utf8), Data("{}".utf8)] {
      XCTAssertThrowsError(try BrokerResponseValidation.decode(invalidJSON)) {
        XCTAssertEqual($0 as? BrokerClientFailure, .mismatchedResponse)
      }
    }
  }

  func testPrivateRelayRequiresExactlyOneCompleteBoundedMessage() throws {
    XCTAssertEqual(try framed(Data("{}\n".utf8), limit: 2), Data("{}".utf8))
    for bytes in [Data(), Data("{}".utf8), Data("\n".utf8),
      Data("{}\n{}\n".utf8), Data("{}\nextra".utf8), Data("123\n".utf8)] {
      XCTAssertThrowsError(try framed(bytes, limit: 2))
    }
  }

  func testPrivateRelayRejectsOversizeBeforeDecoding() throws {
    XCTAssertThrowsError(try framed(Data(repeating: 65, count: 8_192), limit: 256)) {
      XCTAssertEqual($0 as? BrokerClientFailure, .responseTooLarge)
    }
  }

  func testReplacementMustUseExactInstalledPathsAndBothMatchingSigners() {
    let signed = Data([1, 2, 3])
    let old = helper(URL(fileURLWithPath: "/private/rollback/Snapin.rollback/Contents/Helpers/snapin-mcp"), signed)
    let current = helper(BrokerInstalledHelper.helperURL, signed)
    let app = application(signed)
    XCTAssertTrue(BrokerInstalledHelper.trustedReplacement(running: old, installed: current,
      application: app))
    for path in ["/tmp/snapin-mcp", "/Applications/Other.app/Contents/Helpers/snapin-mcp",
      "/private/rollback/Snapin.rollback/Contents/Helpers/snapin-mcp"] {
      XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: old,
        installed: helper(URL(fileURLWithPath: path), signed), application: app))
    }
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: old,
      installed: helper(BrokerInstalledHelper.helperURL, Data([4])), application: app))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: old,
      installed: current, application: application(Data([4]))))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: helper(BrokerInstalledHelper.helperURL, nil),
      installed: helper(BrokerInstalledHelper.helperURL, nil), application: application(nil)))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: helper(BrokerInstalledHelper.helperURL, Data()),
      installed: helper(BrokerInstalledHelper.helperURL, Data()), application: application(Data())))
  }

  func testReplacementRejectsUnexpectedSignedIdentifiers() {
    let signed = Data([1, 2, 3])
    let current = helper(BrokerInstalledHelper.helperURL, signed)
    let app = application(signed)
    let wrongHelper = BrokerHelperIdentity(identifier: "local.not-snapin.mcp",
      executable: BrokerInstalledHelper.helperURL, certificate: signed, codeHash: Data([8]))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: wrongHelper,
      installed: current, application: app))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: current,
      installed: wrongHelper, application: app))
    let wrongApp = BrokerHelperIdentity(identifier: "local.not-snapin.app", executable: app.executable,
      certificate: signed, codeHash: Data([8]))
    XCTAssertFalse(BrokerInstalledHelper.trustedReplacement(running: current,
      installed: current, application: wrongApp))
  }

  func testReplacementPathValidationRejectsSymlinkedHelper() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnapinRelayTest-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let actual = root.appendingPathComponent("actual-helper")
    let alias = root.appendingPathComponent("helper-alias")
    try Data([1]).write(to: actual)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
    // The temporary directory itself can contain macOS /var -> /private/var aliases.
    XCTAssertTrue(BrokerInstalledHelper.hasCanonicalPath(actual.resolvingSymlinksInPath()))
    XCTAssertFalse(BrokerInstalledHelper.hasCanonicalPath(alias))
  }

  private func helper(_ url: URL, _ certificate: Data?) -> BrokerHelperIdentity {
    BrokerHelperIdentity(identifier: "local.screenpin.mcp", executable: url,
      certificate: certificate, codeHash: Data([7]))
  }

  private func application(_ certificate: Data?) -> BrokerHelperIdentity {
    BrokerHelperIdentity(identifier: "local.screenpin.app",
      executable: BrokerInstalledHelper.applicationURL.appendingPathComponent("Contents/MacOS/ScreenPin"),
      certificate: certificate, codeHash: Data([8]))
  }

  private func framed(_ data: Data, limit: Int) throws -> Data {
    let pipe = Pipe()
    try pipe.fileHandleForWriting.write(contentsOf: data)
    try pipe.fileHandleForWriting.close()
    defer { try? pipe.fileHandleForReading.close() }
    return try BrokerRelayFraming.readSingleMessage(from: pipe.fileHandleForReading.fileDescriptor,
      maximumBytes: limit)
  }
}

private extension CaptureDeliveryAction {
  static var allTestActions: [Self] { [.copy, .pin, .edit, .export, .attachment] }
}
