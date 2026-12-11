import Foundation
import Testing
@testable import SnapinAgentProtocol

@Test func editRequestDefaultsAndIPCRoundTrip() throws {
  let json = #"{"capture_id":"abc-123","operations":[{"action":"add","annotation":{"id":"error","kind":"rect","rect":{"x":10,"y":20,"width":100,"height":60}}}]}"#
  let request = try JSONDecoder().decode(EditCaptureRequest.self, from: Data(json.utf8))
  #expect(request.action == .apply)
  #expect(!request.previewFile)
  #expect(request.operations[0].annotation?.lineWidth == 3)
  try request.operations[0].annotation?.validate(width: 200, height: 200)
  let payload = AgentRequestPayload.editCapture(request)
  #expect(try JSONDecoder().decode(AgentRequestPayload.self, from: JSONEncoder().encode(payload)) == payload)
}

@Test func editingRejectsInvalidGeometryAndStyle() throws {
  let good = CaptureAnnotation(id: "a", kind: .rect, rect: RectValue(x: 0, y: 0, width: 100, height: 100))
  try good.validate(width: 100, height: 100)
  for rect in [RectValue(x: -1, y: 0, width: 10, height: 10),
    RectValue(x: 0, y: 0, width: .infinity, height: 10),
    RectValue(x: .nan, y: 0, width: 10, height: 10),
    RectValue(x: 99, y: 0, width: 10, height: 10),
    RectValue(x: 0, y: 0, width: 0, height: 10)] {
    var annotation = good; annotation.rect = rect
    #expect(throws: AgentError.self) { try annotation.validate(width: 100, height: 100) }
  }
  var bad = good; bad.lineWidth = .nan
  #expect(throws: AgentError.self) { try bad.validate(width: 100, height: 100) }
  bad = good; bad.color = "#FF000080"
  #expect(throws: AgentError.self) { try bad.validate(width: 100, height: 100) }
}

@Test func editingValidatesActionsAndLimits() throws {
  try EditCaptureRequest(captureID: "test", action: .undo).validate()
  #expect(throws: AgentError.self) { try EditCaptureRequest(captureID: "../test").validate() }
  #expect(throws: AgentError.self) { try EditCaptureRequest(captureID: "test").validate() }
  let operation = CaptureEditOperation(action: .delete, id: "a")
  #expect(throws: AgentError.self) {
    try EditCaptureRequest(captureID: "test", operations: Array(repeating: operation, count: 101)).validate()
  }
  #expect(throws: AgentError.self) {
    try EditCaptureRequest(captureID: "test", action: .undo, operations: [operation]).validate()
  }
  let longText = CaptureAnnotation(id: "t", kind: .text,
    rect: RectValue(x: 0, y: 0, width: 100, height: 100), text: String(repeating: "a", count: 2_001))
  #expect(throws: AgentError.self) { try longText.validate(width: 100, height: 100) }
  let arrow = CaptureAnnotation(id: "arrow", kind: .arrow,
    start: PointValue(x: 20, y: 20), end: PointValue(x: 80, y: 80))
  try arrow.validate(width: 100, height: 100)
}

@Test func editingRejectsUnknownFields() throws {
  for json in [
    #"{"capture_id":"a","action":"undo","output_path":"/tmp/a"}"#,
    #"{"capture_id":"a","operations":[{"action":"delete","id":"a","extra":true}]}"#,
    #"{"capture_id":"a","operations":[{"action":"add","annotation":{"id":"a","kind":"rect","extra":true}}]}"#,
    #"{"capture_id":"a","operations":[{"action":"add","annotation":{"id":"a","kind":"rect","rect":{"x":0,"y":0,"width":10,"height":10,"space":"screen"}}}]}"#,
  ] {
    #expect(throws: AgentError.self) { try JSONDecoder().decode(EditCaptureRequest.self, from: Data(json.utf8)) }
  }
}

@Test func textAnnotationRoundTripsAndRejectsAmbiguousInputContracts() throws {
  let good = EditCaptureRequest(captureID: "cap", action: .annotateText, expectedRevision: 0,
    textTarget: .init(id: "test", kind: .highlight, query: "921878", occurrence: 2))
  #expect(try JSONDecoder().decode(EditCaptureRequest.self, from: JSONEncoder().encode(good)) == good)
  for json in [
    #"{"capture_id":"cap","action":"annotate_text"}"#,
    #"{"capture_id":"cap","action":"undo","text_target":{"id":"m","kind":"rect","query":"text"}}"#,
    #"{"capture_id":"cap","action":"annotate_text","text_target":{"id":"m","kind":"rect","query":"text","occurrence":2}}"#,
    #"{"capture_id":"cap","action":"annotate_text","text_target":{"id":"m","kind":"rect","query":"  "}}"#,
    #"{"capture_id":"cap","action":"annotate_text","text_target":{"id":"m","kind":"blur","query":"text"}}"#,
    #"{"capture_id":"cap","action":"annotate_text","text_target":{"id":"m","kind":"rect","query":"text","x":0}}"#,
    #"{"capture_id":"cap","action":"annotate_text","text_target":{"id":"m","kind":"rect","query":"t"},"operations":[{"action":"delete","id":"x"}]}"#
  ] {
    #expect(throws: AgentError.self) { try JSONDecoder().decode(EditCaptureRequest.self, from: Data(json.utf8)) }
  }
}
