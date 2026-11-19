import Foundation

/// Visual quietness, not a promise that a web page has finished loading.
public struct StableCaptureOptions: Codable, Equatable, Sendable {
  public var quietMilliseconds: Int
  public var timeoutMilliseconds: Int
  public init(quietMilliseconds: Int = 500, timeoutMilliseconds: Int = 5_000) {
    self.quietMilliseconds = quietMilliseconds; self.timeoutMilliseconds = timeoutMilliseconds
  }
  private enum CodingKeys: String, CodingKey {
    case quietMilliseconds = "quiet_ms", timeoutMilliseconds = "timeout_ms"
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    quietMilliseconds = try c.decodeIfPresent(Int.self, forKey: .quietMilliseconds) ?? 500
    timeoutMilliseconds = try c.decodeIfPresent(Int.self, forKey: .timeoutMilliseconds) ?? 5_000
    try validate()
  }
  public func validate() throws {
    guard (250...3_000).contains(quietMilliseconds),
      (1_000...10_000).contains(timeoutMilliseconds), quietMilliseconds < timeoutMilliseconds
    else { throw AgentError(code: .invalidRequest, message: "Stable capture requires quiet_ms 250–3000, timeout_ms 1000–10000, and quiet_ms < timeout_ms.") }
  }
}

public enum TextMatchMode: String, Codable, Sendable { case contains, exact }
public struct TextCaptureOptions: Codable, Equatable, Sendable {
  public var query: String
  public var match: TextMatchMode
  public var caseSensitive: Bool
  public var timeoutMilliseconds: Int

  public init(query: String, match: TextMatchMode = .contains,
    caseSensitive: Bool = false, timeoutMilliseconds: Int = 5_000) {
    self.query = query; self.match = match; self.caseSensitive = caseSensitive
    self.timeoutMilliseconds = timeoutMilliseconds
  }
  private enum CodingKeys: String, CodingKey {
    case query, match, caseSensitive = "case_sensitive", timeoutMilliseconds = "timeout_ms"
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    query = try c.decode(String.self, forKey: .query)
    match = try c.decodeIfPresent(TextMatchMode.self, forKey: .match) ?? .contains
    caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    timeoutMilliseconds = try c.decodeIfPresent(Int.self, forKey: .timeoutMilliseconds) ?? 5_000
    try validate()
  }
  public func validate() throws {
    guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.count <= 240,
      (1_000...10_000).contains(timeoutMilliseconds) else {
      throw AgentError(code: .invalidRequest, message: "wait_for_text requires a query of 1–240 characters and timeout_ms 1000–10000.")
    }
  }
}

extension TextMatchMode {
  public func matches(_ text: String, query: String, caseSensitive: Bool) -> Bool {
    let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
    switch self {
    case .exact: return text.compare(query, options: options) == .orderedSame
    case .contains: return text.range(of: query, options: options) != nil
    }
  }
}

public struct FindTextRequest: Codable, Equatable, Sendable {
  public var captureID: String
  public var query: String
  public var match: TextMatchMode
  public var caseSensitive: Bool
  public var maximumMatches: Int
  public var expectedRevision: Int?
  public init(captureID: String, query: String, match: TextMatchMode = .contains,
    caseSensitive: Bool = false, maximumMatches: Int = 20, expectedRevision: Int? = nil) {
    self.captureID = captureID; self.query = query; self.match = match
    self.caseSensitive = caseSensitive; self.maximumMatches = maximumMatches
    self.expectedRevision = expectedRevision
  }
  private enum CodingKeys: String, CodingKey {
    case captureID = "capture_id", query, match, caseSensitive = "case_sensitive"
    case maximumMatches = "maximum_matches", expectedRevision = "expected_revision"
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    captureID = try c.decode(String.self, forKey: .captureID)
    query = try c.decode(String.self, forKey: .query)
    match = try c.decodeIfPresent(TextMatchMode.self, forKey: .match) ?? .contains
    caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    maximumMatches = try c.decodeIfPresent(Int.self, forKey: .maximumMatches) ?? 20
    expectedRevision = try c.decodeIfPresent(Int.self, forKey: .expectedRevision)
    try validate()
  }
  public func validate() throws {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
    guard (1...64).contains(captureID.count), captureID.unicodeScalars.allSatisfy(allowed.contains),
      !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.count <= 240,
      (1...100).contains(maximumMatches), expectedRevision.map({ $0 >= 0 }) ?? true
    else { throw AgentError(code: .invalidRequest, message: "Use a valid capture_id, 1–240 character query and maximum_matches 1–100.") }
  }
}

public struct FindTextResult: Codable, Equatable, Sendable {
  public var captureID: String
  public var revision: Int?
  public var imageSizePixels: SizeValue
  /// Entire recognized line boxes in returned-image pixels, never character-level hit targets.
  public var matches: [OCRBlock]
  public var totalMatches: Int
  public var truncated: Bool
  public var untrustedVisualContent: Bool = true
  public var coordinateSpace = "returned_image_pixels_top_left"
  public var boundsKind = "recognized_line"
  public init(captureID: String, revision: Int?, imageSizePixels: SizeValue,
    matches: [OCRBlock], totalMatches: Int) {
    self.captureID = captureID; self.revision = revision; self.imageSizePixels = imageSizePixels
    self.matches = matches; self.totalMatches = totalMatches; self.truncated = matches.count < totalMatches
  }
}
