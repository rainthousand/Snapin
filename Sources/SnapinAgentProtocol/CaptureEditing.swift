import Foundation

private struct EditCodingKey: CodingKey {
  var stringValue: String
  var intValue: Int? { nil }
  init?(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}
func rejectUnknownEditFields(_ decoder: Decoder, allowed: Set<String>) throws {
  let keys = try decoder.container(keyedBy: EditCodingKey.self).allKeys.map(\.stringValue)
  guard Set(keys).isSubset(of: allowed) else {
    throw AgentError(code: .invalidRequest, message: "Unknown screenshot-edit field.")
  }
}

public enum CaptureAnnotationKind: String, Codable, CaseIterable, Sendable {
  case rect, roundedRect = "rounded_rect", ellipse, arrow, line, text, highlight, mosaic, blur, redact, number, spotlight
}

/// Geometry is in returned-image pixels, with a top-left origin (never global screen points).
public struct CaptureAnnotation: Codable, Equatable, Sendable {
  public var id: String
  public var kind: CaptureAnnotationKind
  public var rect: RectValue?
  public var start: PointValue?
  public var end: PointValue?
  public var text: String?
  public var color: String
  public var lineWidth: Double
  public var fontSize: Double

  public init(id: String, kind: CaptureAnnotationKind, rect: RectValue? = nil,
    start: PointValue? = nil, end: PointValue? = nil, text: String? = nil,
    color: String = "#FF3B30", lineWidth: Double = 3, fontSize: Double = 24) {
    self.id = id; self.kind = kind; self.rect = rect; self.start = start; self.end = end
    self.text = text; self.color = color; self.lineWidth = lineWidth; self.fontSize = fontSize
  }
  private enum CodingKeys: String, CodingKey {
    case id, kind, rect, start, end, text, color, lineWidth = "line_width", fontSize = "font_size"
  }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["id", "kind", "rect", "start", "end", "text", "color", "line_width", "font_size"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    for key in [CodingKeys.rect, .start, .end] where c.contains(key) {
      if try c.decodeNil(forKey: key) { continue }
      try rejectUnknownEditFields(c.superDecoder(forKey: key), allowed: key == .rect ? ["x", "y", "width", "height"] : ["x", "y"])
    }
    id = try c.decode(String.self, forKey: .id); kind = try c.decode(CaptureAnnotationKind.self, forKey: .kind)
    rect = try c.decodeIfPresent(RectValue.self, forKey: .rect)
    start = try c.decodeIfPresent(PointValue.self, forKey: .start)
    end = try c.decodeIfPresent(PointValue.self, forKey: .end)
    text = try c.decodeIfPresent(String.self, forKey: .text)
    color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#FF3B30"
    lineWidth = try c.decodeIfPresent(Double.self, forKey: .lineWidth) ?? 3
    fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 24
  }

  public func validate(width: Int, height: Int) throws {
    func fail(_ message: String) -> AgentError { AgentError(code: .invalidRequest, message: message) }
    guard Self.validID(id), color.range(of: "^#[0-9a-fA-F]{6}\\z", options: .regularExpression) != nil,
      lineWidth.isFinite, (1...64).contains(lineWidth), fontSize.isFinite, (8...256).contains(fontSize),
      width > 0, height > 0 else { throw fail("Invalid annotation ID, color, or style.") }
    if let text, text.count > 2_000 { throw fail("Annotation text exceeds 2000 characters.") }
    func pointOK(_ p: PointValue) -> Bool {
      p.x.isFinite && p.y.isFinite && p.x >= 0 && p.y >= 0 && p.x <= Double(width) && p.y <= Double(height)
    }
    if kind == .line || kind == .arrow {
      guard let start, let end, pointOK(start), pointOK(end), start != end, rect == nil, text == nil
      else { throw fail("Line and arrow require distinct start/end points inside the image.") }
    } else {
      guard let rect, start == nil, end == nil, rect.width.isFinite, rect.height.isFinite,
        rect.width > 0, rect.height > 0, pointOK(PointValue(x: rect.x, y: rect.y)),
        pointOK(PointValue(x: rect.x + rect.width, y: rect.y + rect.height))
      else { throw fail("Annotation rect must be finite, positive and inside the image.") }
      if kind == .text {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw fail("Text annotation requires nonempty text.") }
      } else if kind == .number {
        guard let text, text.range(of: "^[1-9][0-9]{0,2}\\z", options: .regularExpression) != nil
        else { throw fail("Number annotations require text containing an integer 1–999.") }
      } else if text != nil { throw fail("Only text and number annotations accept text.") }
    }
  }
  public static func validID(_ id: String) -> Bool {
    id.range(of: "^[A-Za-z0-9_-]{1,64}\\z", options: .regularExpression) != nil
  }
}

public enum CaptureEditAction: String, Codable, Sendable { case apply, undo, redo, annotateText = "annotate_text" }

public struct TextAnnotationTarget: Codable, Equatable, Sendable {
  public static let maximumCandidates = 32
  public let id: String
  public let kind: CaptureAnnotationKind
  public let query: String
  public let occurrence: Int?
  public let caseSensitive: Bool

  public init(id: String, kind: CaptureAnnotationKind, query: String, occurrence: Int? = nil,
    caseSensitive: Bool = false) {
    self.id = id; self.kind = kind; self.query = query
    self.occurrence = occurrence; self.caseSensitive = caseSensitive
  }

  private enum CodingKeys: String, CodingKey { case id, kind, query, occurrence, caseSensitive = "case_sensitive" }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["id", "kind", "query", "occurrence", "case_sensitive"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(id: c.decode(String.self, forKey: .id), kind: c.decode(CaptureAnnotationKind.self, forKey: .kind),
      query: c.decode(String.self, forKey: .query), occurrence: c.decodeIfPresent(Int.self, forKey: .occurrence),
      caseSensitive: c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false)
  }

  func validate(expectedRevision: Int?) throws {
    guard CaptureAnnotation.validID(id), [.rect, .ellipse, .highlight, .redact].contains(kind),
      (1...240).contains(query.count), query.utf8.count <= 1024,
      query.rangeOfCharacter(from: .controlCharacters) == nil,
      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      occurrence.map({ (1...Self.maximumCandidates).contains($0) && expectedRevision != nil }) ?? true else {
      throw AgentError(code: .invalidRequest, message: "Invalid text target. Use one literal query, a supported mark and a stable ID. An occurrence requires its expected_revision.")
    }
  }
}

public enum CaptureEditOperationAction: String, Codable, Sendable { case add, update, delete }
public struct CaptureEditOperation: Codable, Equatable, Sendable {
  public var action: CaptureEditOperationAction
  public var annotation: CaptureAnnotation?
  public var id: String?
  public init(action: CaptureEditOperationAction, annotation: CaptureAnnotation? = nil, id: String? = nil) {
    self.action = action; self.annotation = annotation; self.id = id
  }
  private enum CodingKeys: String, CodingKey { case action, annotation, id }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["action", "annotation", "id"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    action = try c.decode(CaptureEditOperationAction.self, forKey: .action)
    annotation = try c.decodeIfPresent(CaptureAnnotation.self, forKey: .annotation)
    id = try c.decodeIfPresent(String.self, forKey: .id)
  }
}

public struct EditCaptureRequest: Codable, Equatable, Sendable {
  public static let maxAnnotations = 200
  public var captureID: String
  public var action: CaptureEditAction
  public var operations: [CaptureEditOperation]
  public var textTarget: TextAnnotationTarget?
  public var previewFile: Bool
  public var expectedRevision: Int?
  public init(captureID: String, action: CaptureEditAction = .apply,
    operations: [CaptureEditOperation] = [], previewFile: Bool = false, expectedRevision: Int? = nil,
    textTarget: TextAnnotationTarget? = nil) {
    self.captureID = captureID; self.action = action; self.operations = operations; self.textTarget = textTarget
    self.previewFile = previewFile; self.expectedRevision = expectedRevision
  }
  private enum CodingKeys: String, CodingKey {
    case captureID = "capture_id", action, operations, textTarget = "text_target", previewFile = "preview_file", expectedRevision = "expected_revision"
  }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["capture_id", "action", "operations", "text_target", "preview_file", "expected_revision"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    captureID = try c.decode(String.self, forKey: .captureID)
    action = try c.decodeIfPresent(CaptureEditAction.self, forKey: .action) ?? .apply
    operations = try c.decodeIfPresent([CaptureEditOperation].self, forKey: .operations) ?? []
    textTarget = try c.decodeIfPresent(TextAnnotationTarget.self, forKey: .textTarget)
    previewFile = try c.decodeIfPresent(Bool.self, forKey: .previewFile) ?? false
    expectedRevision = try c.decodeIfPresent(Int.self, forKey: .expectedRevision)
    try validate()
  }
  public func validate() throws {
    guard CaptureAnnotation.validID(captureID), expectedRevision.map({ $0 >= 0 }) ?? true,
      (action == .annotateText) == (textTarget != nil), operations.count <= 100,
      action == .apply ? !operations.isEmpty : operations.isEmpty else {
      throw AgentError(code: .invalidRequest, message: "Invalid capture ID, revision or edit arguments. Apply takes 1–100 operations; annotate_text takes a text_target only.")
    }
    try textTarget?.validate(expectedRevision: expectedRevision)
    for op in operations {
      switch op.action {
      case .add, .update:
        guard op.id == nil, let annotation = op.annotation, CaptureAnnotation.validID(annotation.id) else {
          throw AgentError(code: .invalidRequest, message: "Add/update requires a complete annotation with a stable ID.")
        }
      case .delete:
        guard op.annotation == nil, let id = op.id, CaptureAnnotation.validID(id) else {
          throw AgentError(code: .invalidRequest, message: "Delete requires only an annotation ID.")
        }
      }
    }
  }
}
