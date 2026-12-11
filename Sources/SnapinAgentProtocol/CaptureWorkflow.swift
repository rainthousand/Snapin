import Foundation

public enum CaptureProcessAction: String, Codable, Sendable { case crop, compare, combine }
public enum CaptureLayout: String, Codable, Sendable { case horizontal, vertical }

public struct CaptureComparison: Codable, Equatable, Sendable {
  public var changedFraction: Double
  public var changedBounds: RectValue?
  public var threshold: Int
  public init(changedFraction: Double, changedBounds: RectValue? = nil, threshold: Int) {
    self.changedFraction = changedFraction; self.changedBounds = changedBounds; self.threshold = threshold
  }
}

public struct ProcessCaptureRequest: Codable, Equatable, Sendable {
  public var action: CaptureProcessAction
  public var captureIDs: [String]
  public var rect: RectValue?
  public var layout: CaptureLayout
  public var gap: Int
  public var threshold: Int
  public var ignoreRegions: [RectValue]
  public var previewFile: Bool
  public init(action: CaptureProcessAction, captureIDs: [String], rect: RectValue? = nil,
    layout: CaptureLayout = .horizontal, gap: Int = 16, threshold: Int = 24,
    ignoreRegions: [RectValue] = [], previewFile: Bool = false) {
    self.action = action; self.captureIDs = captureIDs; self.rect = rect; self.layout = layout
    self.gap = gap; self.threshold = threshold; self.ignoreRegions = ignoreRegions; self.previewFile = previewFile
  }
  private enum CodingKeys: String, CodingKey {
    case action, captureIDs = "capture_ids", rect, layout, gap, threshold
    case ignoreRegions = "ignore_regions", previewFile = "preview_file"
  }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["action", "capture_ids", "rect", "layout", "gap", "threshold", "ignore_regions", "preview_file"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    action = try c.decode(CaptureProcessAction.self, forKey: .action)
    captureIDs = try c.decode([String].self, forKey: .captureIDs)
    rect = try c.decodeIfPresent(RectValue.self, forKey: .rect)
    if rect != nil { try rejectUnknownEditFields(c.superDecoder(forKey: .rect), allowed: ["x", "y", "width", "height"]) }
    layout = try c.decodeIfPresent(CaptureLayout.self, forKey: .layout) ?? .horizontal
    gap = try c.decodeIfPresent(Int.self, forKey: .gap) ?? 16
    threshold = try c.decodeIfPresent(Int.self, forKey: .threshold) ?? 24
    ignoreRegions = try c.decodeIfPresent([RectValue].self, forKey: .ignoreRegions) ?? []
    if c.contains(.ignoreRegions), !(try c.decodeNil(forKey: .ignoreRegions)) {
      var regions = try c.nestedUnkeyedContainer(forKey: .ignoreRegions)
      while !regions.isAtEnd { try rejectUnknownEditFields(regions.superDecoder(), allowed: ["x", "y", "width", "height"]) }
    }
    previewFile = try c.decodeIfPresent(Bool.self, forKey: .previewFile) ?? false
    try validate()
  }
  public func validate() throws {
    let countOK = action == .crop ? captureIDs.count == 1 : action == .compare ? captureIDs.count == 2 : (2...3).contains(captureIDs.count)
    guard countOK, captureIDs.allSatisfy(CaptureAnnotation.validID), (0...128).contains(gap),
      (0...255).contains(threshold), ignoreRegions.count <= 32,
      (action == .crop) == (rect != nil), action == .compare || ignoreRegions.isEmpty,
      ([rect].compactMap { $0 } + ignoreRegions).allSatisfy(Self.validRect)
    else { throw AgentError(code: .invalidRequest, message: "Invalid processing parameters: crop requires one capture and rect; compare two; combine two or three. Geometry must be finite and positive; maximum 32 ignore regions.") }
  }
  private static func validRect(_ r: RectValue) -> Bool {
    r.x.isFinite && r.y.isFinite && r.width.isFinite && r.height.isFinite && r.x >= 0 && r.y >= 0
      && r.width > 0 && r.height > 0 && (r.x + r.width).isFinite && (r.y + r.height).isFinite
  }
}

public enum CaptureDeliveryAction: String, Codable, Sendable { case edit, copy, pin, export, attachment }
public enum CaptureDeliveryStatus: String, Codable, Sendable { case completed, cancelled }
public struct DeliverCaptureRequest: Codable, Equatable, Sendable {
  public var captureID: String
  public var action: CaptureDeliveryAction
  public var expectedRevision: Int?
  public var filename: String?
  public init(captureID: String, action: CaptureDeliveryAction, expectedRevision: Int? = nil, filename: String? = nil) {
    self.captureID = captureID; self.action = action; self.expectedRevision = expectedRevision
    self.filename = filename
  }
  private enum CodingKeys: String, CodingKey { case captureID = "capture_id", action, expectedRevision = "expected_revision", filename }
  public init(from decoder: Decoder) throws {
    try rejectUnknownEditFields(decoder, allowed: ["capture_id", "action", "expected_revision", "filename"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    captureID = try c.decode(String.self, forKey: .captureID)
    action = try c.decode(CaptureDeliveryAction.self, forKey: .action)
    expectedRevision = try c.decodeIfPresent(Int.self, forKey: .expectedRevision)
    filename = try c.decodeIfPresent(String.self, forKey: .filename)
    try validate()
  }
  public func validate() throws {
    guard CaptureAnnotation.validID(captureID), expectedRevision.map({ $0 >= 0 }) ?? true else {
      throw AgentError(code: .invalidRequest, message: "Invalid capture ID or revision.")
    }
    if let filename {
      guard action == .attachment, Self.validAttachmentFilename(filename) else {
        throw AgentError(code: .invalidRequest, message: "Use filename only for attachment. Supply a PNG basename, without a path.")
      }
    }
  }

  public static func validAttachmentFilename(_ name: String) -> Bool {
    let stem = name.lowercased().hasSuffix(".png") ? String(name.dropLast(4)) : name
    let characters = CharacterSet.alphanumerics.union(.nonBaseCharacters)
      .union(CharacterSet(charactersIn: " -_."))
    return !stem.isEmpty && name.utf8.count <= 180 && !stem.hasPrefix(".") && !stem.hasSuffix(".")
      && !name.contains("..") && stem == stem.trimmingCharacters(in: .whitespacesAndNewlines)
      && (name.lowercased().hasSuffix(".png") || !stem.contains("."))
      && stem.unicodeScalars.allSatisfy(characters.contains)
  }
}
public struct DeliveryResult: Codable, Equatable, Sendable {
  public var action: CaptureDeliveryAction
  public var status: CaptureDeliveryStatus
  public var captureID: String
  public var path: String?
  public init(action: CaptureDeliveryAction, status: CaptureDeliveryStatus, captureID: String, path: String? = nil) {
    self.action = action; self.status = status; self.captureID = captureID; self.path = path
  }
}
