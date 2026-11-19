import Foundation
import Testing
@testable import SnapinAgentProtocol

@Test func processingDefaultsAndIPCRoundTrip() throws {
  let json = #"{"action":"crop","capture_ids":["capture-1"],"rect":{"x":1,"y":2,"width":20,"height":30}}"#
  let value = try JSONDecoder().decode(ProcessCaptureRequest.self, from: Data(json.utf8))
  #expect(value.layout == .horizontal && value.gap == 16 && value.threshold == 24)
  #expect(value.ignoreRegions.isEmpty && !value.previewFile)
  let payload = AgentRequestPayload.processCapture(value)
  #expect(try JSONDecoder().decode(AgentRequestPayload.self, from: JSONEncoder().encode(payload)) == payload)
  let scroll = CaptureRequest(target: .userScrolling, purpose: "Capture long page")
  #expect(try JSONDecoder().decode(CaptureRequest.self, from: JSONEncoder().encode(scroll)) == scroll)
}

@Test func processingRejectsInvalidActionsAndBounds() throws {
  let rect = RectValue(x: 0, y: 0, width: 10, height: 10)
  for request in [
    ProcessCaptureRequest(action: .crop, captureIDs: ["a"]),
    ProcessCaptureRequest(action: .crop, captureIDs: ["a", "b"], rect: rect),
    ProcessCaptureRequest(action: .crop, captureIDs: ["../a"], rect: rect),
    ProcessCaptureRequest(action: .compare, captureIDs: ["a"]),
    ProcessCaptureRequest(action: .combine, captureIDs: ["a", "b", "c", "d"]),
    ProcessCaptureRequest(action: .combine, captureIDs: ["a", "b"], rect: rect),
    ProcessCaptureRequest(action: .combine, captureIDs: ["a", "b"], gap: 129),
    ProcessCaptureRequest(action: .compare, captureIDs: ["a", "b"], threshold: -1),
    ProcessCaptureRequest(action: .compare, captureIDs: ["a", "b"], ignoreRegions: Array(repeating: rect, count: 33)),
    ProcessCaptureRequest(action: .crop, captureIDs: ["a"], rect: RectValue(x: .nan, y: 0, width: 1, height: 1)),
    ProcessCaptureRequest(action: .crop, captureIDs: ["a"], rect: RectValue(x: 0, y: 0, width: 0, height: 1)),
  ] { #expect(throws: AgentError.self) { try request.validate() } }
  try ProcessCaptureRequest(action: .compare, captureIDs: ["a", "b"], threshold: 255, ignoreRegions: [rect]).validate()
  try ProcessCaptureRequest(action: .combine, captureIDs: ["a", "b", "c"], layout: .vertical, gap: 0).validate()
}

@Test func workflowRejectsUnknownFieldsAndArbitraryPaths() throws {
  for json in [
    #"{"action":"combine","capture_ids":["a","b"],"output_path":"/tmp/a"}"#,
    #"{"action":"crop","capture_ids":["a"],"rect":{"x":0,"y":0,"width":1,"height":1,"space":"screen"}}"#,
    #"{"action":"compare","capture_ids":["a","b"],"ignore_regions":[{"x":0,"y":0,"width":1,"height":1,"extra":true}]}"#,
  ] { #expect(throws: AgentError.self) { try JSONDecoder().decode(ProcessCaptureRequest.self, from: Data(json.utf8)) } }
  #expect(throws: AgentError.self) {
    try JSONDecoder().decode(DeliverCaptureRequest.self, from: Data(#"{"capture_id":"a","action":"export","path":"/tmp/a.png"}"#.utf8))
  }
}

@Test func deliveryRoundTripAndRevisionValidation() throws {
  let request = DeliverCaptureRequest(captureID: "capture-1", action: .edit, expectedRevision: 2)
  try request.validate()
  let payload = AgentRequestPayload.deliverCapture(request)
  #expect(try JSONDecoder().decode(AgentRequestPayload.self, from: JSONEncoder().encode(payload)) == payload)
  #expect(throws: AgentError.self) { try DeliverCaptureRequest(captureID: "a", action: .copy, expectedRevision: -1).validate() }
  let result = AgentResultPayload.deliverCapture(DeliveryResult(action: .export, status: .cancelled, captureID: "a"))
  #expect(try JSONDecoder().decode(AgentResultPayload.self, from: JSONEncoder().encode(result)) == result)
}

@Test func numberAndSpotlightValidation() throws {
  let rect = RectValue(x: 0, y: 0, width: 40, height: 40)
  for text in ["1", "99", "999"] {
    try CaptureAnnotation(id: "step", kind: .number, rect: rect, text: text).validate(width: 100, height: 100)
  }
  for text in ["0", "1000", "01", "-1", "1\n", "one", ""] {
    #expect(throws: AgentError.self) { try CaptureAnnotation(id: "step", kind: .number, rect: rect, text: text).validate(width: 100, height: 100) }
  }
  try CaptureAnnotation(id: "focus", kind: .spotlight, rect: rect).validate(width: 100, height: 100)
  #expect(throws: AgentError.self) { try CaptureAnnotation(id: "focus", kind: .spotlight, rect: rect, text: "extra").validate(width: 100, height: 100) }
}

@Test func statusAdditionsRemainBackwardCompatible() throws {
  let old = #"{"appVersion":"0.11.0","protocolVersion":1,"permission":"granted","broker":"ready","capabilities":[]}"#
  let status = try JSONDecoder().decode(ScreenStatusResult.self, from: Data(old.utf8))
  #expect(status.helperVersion == nil && status.toolsetVersion == nil && status.diagnostics == nil)
}
