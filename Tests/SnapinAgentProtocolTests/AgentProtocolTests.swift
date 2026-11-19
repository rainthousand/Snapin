import Foundation
import Testing
@testable import SnapinAgentProtocol

@Test func captureRequestDefaultsRoundTrip() throws {
  let input = Data(#"{"target":{"type":"current_display"},"purpose":"verify UI"}"#.utf8)
  let request = try JSONDecoder().decode(CaptureRequest.self, from: input)
  #expect(request.target == .currentDisplay)
  #expect(request.includeCursor == false)
  #expect(request.includeOCR == false)
  #expect(request.maximumDimension == 2_048)
  #expect(request.previewFile == false)
  #expect(try JSONDecoder().decode(CaptureRequest.self,
    from: JSONEncoder().encode(request)) == request)
}

@Test func previewFileIsExplicitOptIn() throws {
  let request = try JSONDecoder().decode(CaptureRequest.self,
    from: Data(#"{"purpose":"show screenshot","preview_file":true}"#.utf8))
  #expect(request.previewFile)
  let last = try JSONDecoder().decode(GetLastCaptureRequest.self, from: Data("{}".utf8))
  #expect(!last.previewFile)
  let opted = GetLastCaptureRequest(previewFile: true)
  #expect(try JSONDecoder().decode(GetLastCaptureRequest.self,
    from: JSONEncoder().encode(opted)).previewFile)
}

@Test func ipcEnvelopeRoundTripDoesNotLoseAuthentication() throws {
  let request = AgentIPCRequest(
    id: "request-1",
    client: AgentClientIdentity(name: "test", version: "1", processIdentifier: 42),
    authenticationToken: "private-token",
    payload: .listCaptureTargets(ListCaptureTargetsRequest()))
  let decoded = try JSONDecoder().decode(AgentIPCRequest.self,
    from: JSONEncoder().encode(request))
  #expect(decoded == request)
  #expect(decoded.payload.method == .listCaptureTargets)
}

@Test func connectionFeedbackMetadataKeepsOlderIdentityPayloadsCompatible() throws {
  let old = try JSONDecoder().decode(AgentClientIdentity.self,
    from: Data(#"{"name":"snapin-mcp","version":"1.0.2","processIdentifier":42}"#.utf8))
  #expect(old.transport == nil)
  #expect(old.toolsetVersion == nil)
  let current = AgentClientIdentity(name: "snapin-mcp", version: "1.0.3", processIdentifier: 42,
    transport: .installedHelperRelay, toolsetVersion: "3")
  #expect(try JSONDecoder().decode(AgentClientIdentity.self,
    from: JSONEncoder().encode(current)) == current)
}

@Test func regionTargetRoundTripKeepsCoordinateSpace() throws {
  let target = CaptureTarget.region(
    displayToken: "opaque", rect: RectValue(x: -40, y: 10, width: 320, height: 200),
    coordinateSpace: .screenPoints)
  let decoded = try JSONDecoder().decode(CaptureTarget.self,
    from: JSONEncoder().encode(target))
  #expect(decoded == target)
}
