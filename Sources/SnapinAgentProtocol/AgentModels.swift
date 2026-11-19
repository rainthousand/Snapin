import Foundation

public enum AgentProtocolVersion {
  public static let current = 1
}

public struct AgentClientIdentity: Codable, Equatable, Sendable {
  /// Advisory connection feedback only. Peer signature and pairing-token validation remain
  /// authoritative; these optional fields never grant access or establish a client's tool list.
  public enum Transport: String, Codable, Sendable { case direct, installedHelperRelay }
  public var name: String
  public var version: String
  public var processIdentifier: Int32
  public var transport: Transport?
  public var toolsetVersion: String?

  public init(name: String, version: String, processIdentifier: Int32,
    transport: Transport? = nil, toolsetVersion: String? = nil) {
    self.name = name
    self.version = version
    self.processIdentifier = processIdentifier
    self.transport = transport
    self.toolsetVersion = toolsetVersion
  }
}

public enum ScreenCapturePermission: String, Codable, Sendable {
  case granted
  case denied
  case notDetermined = "not_determined"
  case unavailable
}

public enum BrokerAvailability: String, Codable, Sendable {
  case ready
  case consentRequired = "consent_required"
  case busy
  case stopped
}

public struct ScreenStatusResult: Codable, Equatable, Sendable {
  public var appVersion: String
  public var protocolVersion: Int
  public var permission: ScreenCapturePermission
  public var broker: BrokerAvailability
  public var activeGrantExpiresAt: Date?
  public var capabilities: [String]
  public var helperVersion: String?
  public var toolsetVersion: String?
  public var diagnostics: [String]?

  public init(
    appVersion: String, protocolVersion: Int = AgentProtocolVersion.current,
    permission: ScreenCapturePermission, broker: BrokerAvailability,
    activeGrantExpiresAt: Date? = nil, capabilities: [String] = [],
    helperVersion: String? = nil, toolsetVersion: String? = nil, diagnostics: [String]? = nil
  ) {
    self.appVersion = appVersion
    self.protocolVersion = protocolVersion
    self.permission = permission
    self.broker = broker
    self.activeGrantExpiresAt = activeGrantExpiresAt
    self.capabilities = capabilities
    self.helperVersion = helperVersion; self.toolsetVersion = toolsetVersion; self.diagnostics = diagnostics
  }
}

public struct PointValue: Codable, Equatable, Sendable {
  public var x: Double
  public var y: Double
  public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct SizeValue: Codable, Equatable, Sendable {
  public var width: Double
  public var height: Double
  public init(width: Double, height: Double) { self.width = width; self.height = height }
}

public struct RectValue: Codable, Equatable, Sendable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x; self.y = y; self.width = width; self.height = height
  }
}

public enum CaptureTargetKind: String, Codable, CaseIterable, Sendable {
  case display
  case window
}

public struct CaptureTargetDescriptor: Codable, Equatable, Sendable {
  /// Opaque, short-lived broker token. Clients must not treat it as a stable window identifier.
  public var token: String
  public var kind: CaptureTargetKind
  public var name: String?
  public var applicationName: String?
  public var bundleIdentifier: String?
  public var framePoints: RectValue
  public var scale: Double
  public var isFrontmost: Bool

  public init(
    token: String, kind: CaptureTargetKind, name: String? = nil,
    applicationName: String? = nil, bundleIdentifier: String? = nil,
    framePoints: RectValue, scale: Double, isFrontmost: Bool = false
  ) {
    self.token = token; self.kind = kind; self.name = name
    self.applicationName = applicationName; self.bundleIdentifier = bundleIdentifier
    self.framePoints = framePoints; self.scale = scale; self.isFrontmost = isFrontmost
  }
}

public struct ListCaptureTargetsRequest: Codable, Equatable, Sendable {
  public var kinds: [CaptureTargetKind]
  public var includeTitles: Bool

  public init(kinds: [CaptureTargetKind] = CaptureTargetKind.allCases, includeTitles: Bool = false) {
    self.kinds = kinds; self.includeTitles = includeTitles
  }

  private enum CodingKeys: String, CodingKey { case kinds, includeTitles = "include_titles" }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    kinds = try container.decodeIfPresent([CaptureTargetKind].self, forKey: .kinds) ?? CaptureTargetKind.allCases
    includeTitles = try container.decodeIfPresent(Bool.self, forKey: .includeTitles) ?? false
  }
}

public struct ListCaptureTargetsResult: Codable, Equatable, Sendable {
  public var targets: [CaptureTargetDescriptor]
  public var expiresAt: Date
  public init(targets: [CaptureTargetDescriptor], expiresAt: Date) {
    self.targets = targets; self.expiresAt = expiresAt
  }
}

public enum CoordinateSpace: String, Codable, Sendable {
  /// Global macOS screen points. The broker converts these to top-left image pixels.
  case screenPoints = "screen_points"
}

public enum CaptureTarget: Codable, Equatable, Sendable {
  case frontmostWindow
  case target(token: String)
  case currentDisplay
  case allDisplays
  case region(displayToken: String, rect: RectValue, coordinateSpace: CoordinateSpace)
  case userSelection
  case userScrolling

  private enum CodingKeys: String, CodingKey { case type, token, displayToken = "display_token", rect, coordinateSpace = "coordinate_space" }
  private enum Kind: String, Codable {
    case frontmostWindow = "frontmost_window"
    case target
    case currentDisplay = "current_display"
    case allDisplays = "all_displays"
    case region
    case userSelection = "user_selection"
    case userScrolling = "user_scrolling"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Kind.self, forKey: .type) {
    case .frontmostWindow: self = .frontmostWindow
    case .target: self = .target(token: try container.decode(String.self, forKey: .token))
    case .currentDisplay: self = .currentDisplay
    case .allDisplays: self = .allDisplays
    case .region:
      self = .region(
        displayToken: try container.decode(String.self, forKey: .displayToken),
        rect: try container.decode(RectValue.self, forKey: .rect),
        coordinateSpace: try container.decode(CoordinateSpace.self, forKey: .coordinateSpace))
    case .userSelection: self = .userSelection
    case .userScrolling: self = .userScrolling
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .frontmostWindow: try container.encode(Kind.frontmostWindow, forKey: .type)
    case .target(let token):
      try container.encode(Kind.target, forKey: .type); try container.encode(token, forKey: .token)
    case .currentDisplay: try container.encode(Kind.currentDisplay, forKey: .type)
    case .allDisplays: try container.encode(Kind.allDisplays, forKey: .type)
    case .region(let displayToken, let rect, let coordinateSpace):
      try container.encode(Kind.region, forKey: .type)
      try container.encode(displayToken, forKey: .displayToken)
      try container.encode(rect, forKey: .rect)
      try container.encode(coordinateSpace, forKey: .coordinateSpace)
    case .userSelection: try container.encode(Kind.userSelection, forKey: .type)
    case .userScrolling: try container.encode(Kind.userScrolling, forKey: .type)
    }
  }
}

public struct CaptureRequest: Codable, Equatable, Sendable {
  public var target: CaptureTarget
  public var purpose: String
  public var includeCursor: Bool
  public var includeOCR: Bool
  public var maximumDimension: Int?
  public var previewFile: Bool
  public var textOnly: Bool
  public var waitForStable: StableCaptureOptions?
  public var waitForText: TextCaptureOptions?

  public init(
    target: CaptureTarget = .frontmostWindow, purpose: String,
    includeCursor: Bool = false, includeOCR: Bool = false,
    maximumDimension: Int? = 2_048, previewFile: Bool = false,
    textOnly: Bool = false, waitForStable: StableCaptureOptions? = nil,
    waitForText: TextCaptureOptions? = nil
  ) {
    self.target = target; self.purpose = purpose; self.includeCursor = includeCursor
    self.includeOCR = includeOCR; self.maximumDimension = maximumDimension
    self.previewFile = previewFile
    self.textOnly = textOnly; self.waitForStable = waitForStable; self.waitForText = waitForText
  }

  private enum CodingKeys: String, CodingKey {
    case target, purpose
    case includeCursor = "include_cursor"
    case includeOCR = "include_ocr"
    case maximumDimension = "maximum_dimension"
    case previewFile = "preview_file"
    case textOnly = "text_only", waitForStable = "wait_for_stable", waitForText = "wait_for_text"
  }


  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    target = try container.decodeIfPresent(CaptureTarget.self, forKey: .target) ?? .frontmostWindow
    purpose = try container.decode(String.self, forKey: .purpose)
    includeCursor = try container.decodeIfPresent(Bool.self, forKey: .includeCursor) ?? false
    includeOCR = try container.decodeIfPresent(Bool.self, forKey: .includeOCR) ?? false
    maximumDimension = try container.decodeIfPresent(Int.self, forKey: .maximumDimension) ?? 2_048
    previewFile = try container.decodeIfPresent(Bool.self, forKey: .previewFile) ?? false
    textOnly = try container.decodeIfPresent(Bool.self, forKey: .textOnly) ?? false
    waitForStable = try container.decodeIfPresent(StableCaptureOptions.self, forKey: .waitForStable)
    waitForText = try container.decodeIfPresent(TextCaptureOptions.self, forKey: .waitForText)
    try validateWaitOptions()
  }

  public func validateWaitOptions() throws {
    try waitForText?.validate()
    try waitForStable?.validate()
    guard waitForText == nil || waitForStable == nil else {
      throw AgentError(code: .invalidRequest, message: "Choose one of wait_for_text and wait_for_stable.")
    }
    if (waitForText != nil || waitForStable != nil) && (target == .userSelection || target == .userScrolling) {
      throw AgentError(code: .invalidRequest, message: "Waiting is only supported for non-interactive capture targets.")
    }
  }
}

public struct GetLastCaptureRequest: Codable, Equatable, Sendable {
  public var includeOCR: Bool
  public var maximumDimension: Int?
  public var previewFile: Bool
  public init(includeOCR: Bool = false, maximumDimension: Int? = 2_048, previewFile: Bool = false) {
    self.includeOCR = includeOCR; self.maximumDimension = maximumDimension
    self.previewFile = previewFile
  }
  private enum CodingKeys: String, CodingKey {
    case includeOCR = "include_ocr"
    case maximumDimension = "maximum_dimension"
    case previewFile = "preview_file"
  }


  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    includeOCR = try container.decodeIfPresent(Bool.self, forKey: .includeOCR) ?? false
    maximumDimension = try container.decodeIfPresent(Int.self, forKey: .maximumDimension) ?? 2_048
    previewFile = try container.decodeIfPresent(Bool.self, forKey: .previewFile) ?? false
  }
}

public struct OCRBlock: Codable, Equatable, Sendable {
  public var text: String
  public var confidence: Double
  /// Pixel coordinates relative to the returned image, with a top-left origin.
  public var boundingBoxPixels: RectValue
  public init(text: String, confidence: Double, boundingBoxPixels: RectValue) {
    self.text = text; self.confidence = confidence; self.boundingBoxPixels = boundingBoxPixels
  }
}

public struct OCRDocument: Codable, Equatable, Sendable {
  public var text: String
  public var blocks: [OCRBlock]
  public init(text: String, blocks: [OCRBlock]) { self.text = text; self.blocks = blocks }
}

public struct CaptureImage: Codable, Equatable, Sendable {
  public var resourceURI: String?
  /// Opt-in, short-lived local preview. Never a user-selected or permanent destination.
  public var localPreviewPath: String?
  public var mimeType: String
  public var widthPixels: Int
  public var heightPixels: Int
  public var scale: Double
  public var sha256: String
  public var byteLength: Int
  /// Optional MCP-ready image payload. The broker may omit it and expose only resourceURI.
  public var base64Data: String?

  public init(
    resourceURI: String? = nil, mimeType: String = "image/png", widthPixels: Int, heightPixels: Int,
    scale: Double, sha256: String, byteLength: Int, base64Data: String? = nil,
    localPreviewPath: String? = nil
  ) {
    self.resourceURI = resourceURI; self.mimeType = mimeType
    self.localPreviewPath = localPreviewPath
    self.widthPixels = widthPixels; self.heightPixels = heightPixels; self.scale = scale
    self.sha256 = sha256; self.byteLength = byteLength; self.base64Data = base64Data
  }
}

public struct CaptureArtifact: Codable, Equatable, Sendable {
  public var captureID: String
  public var capturedAt: Date
  public var expiresAt: Date
  public var target: CaptureTargetDescriptor?
  public var screenFramePoints: RectValue
  public var image: CaptureImage
  public var ocr: OCRDocument?
  public var grantID: String
  public var untrustedVisualContent: Bool
  public var annotations: [CaptureAnnotation]?
  public var revision: Int?
  public var editingAvailable: Bool?
  public var sourcePixelSize: SizeValue?
  public var comparison: CaptureComparison?
  public var warnings: [String]?
  /// Only explicit text_only requests omit image bytes; ordinary captures must include pixels.
  public var imageOmitted: Bool?
  /// Up to 20 matching OCR lines in this frame's returned-image pixels, present only for wait_for_text.
  public var matchedTextBlocks: [OCRBlock]?

  public init(
    captureID: String, capturedAt: Date, expiresAt: Date,
    target: CaptureTargetDescriptor? = nil, screenFramePoints: RectValue,
    image: CaptureImage, ocr: OCRDocument? = nil, grantID: String,
    untrustedVisualContent: Bool = true, annotations: [CaptureAnnotation]? = nil, revision: Int? = nil,
    editingAvailable: Bool? = nil, sourcePixelSize: SizeValue? = nil,
    comparison: CaptureComparison? = nil, warnings: [String]? = nil
  ) {
    self.captureID = captureID; self.capturedAt = capturedAt; self.expiresAt = expiresAt
    self.target = target; self.screenFramePoints = screenFramePoints; self.image = image
    self.ocr = ocr; self.grantID = grantID
    self.untrustedVisualContent = untrustedVisualContent
    self.annotations = annotations; self.revision = revision
    self.editingAvailable = editingAvailable
    self.sourcePixelSize = sourcePixelSize; self.comparison = comparison
    self.warnings = warnings
  }
}

public enum AgentErrorCode: String, Codable, Sendable {
  case permissionRequired = "PERMISSION_REQUIRED"
  case consentRequired = "CONSENT_REQUIRED"
  case userDenied = "USER_DENIED"
  case targetNotFound = "TARGET_NOT_FOUND"
  case busy = "BUSY"
  case limitExceeded = "LIMIT_EXCEEDED"
  case expired = "EXPIRED"
  case cancelled = "CANCELLED"
  case invalidRequest = "INVALID_REQUEST"
  case unavailable = "UNAVAILABLE"
  case internalError = "INTERNAL_ERROR"
}

public struct AgentError: Error, Codable, Equatable, Sendable {
  public var code: AgentErrorCode
  public var message: String
  public var retryAfterMilliseconds: Int?
  public var details: [String: JSONValue]?

  public init(
    code: AgentErrorCode, message: String, retryAfterMilliseconds: Int? = nil,
    details: [String: JSONValue]? = nil
  ) {
    self.code = code; self.message = message
    self.retryAfterMilliseconds = retryAfterMilliseconds; self.details = details
  }
}
