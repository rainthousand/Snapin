import Foundation

public enum AgentMethod: String, Codable, Sendable {
  case screenStatus = "screen_status"
  case listCaptureTargets = "list_capture_targets"
  case capture
  case getLastCapture = "get_last_capture"
  case editCapture = "edit_capture"
  case processCapture = "process_capture"
  case deliverCapture = "deliver_capture"
  case findText = "find_text"
}

public enum AgentRequestPayload: Codable, Equatable, Sendable {
  case screenStatus
  case listCaptureTargets(ListCaptureTargetsRequest)
  case capture(CaptureRequest)
  case getLastCapture(GetLastCaptureRequest)
  case editCapture(EditCaptureRequest)
  case processCapture(ProcessCaptureRequest)
  case deliverCapture(DeliverCaptureRequest)
  case findText(FindTextRequest)

  public var method: AgentMethod {
    switch self {
    case .screenStatus: .screenStatus
    case .listCaptureTargets: .listCaptureTargets
    case .capture: .capture
    case .getLastCapture: .getLastCapture
    case .editCapture: .editCapture
    case .processCapture: .processCapture
    case .deliverCapture: .deliverCapture
    case .findText: .findText
    }
  }

  private enum CodingKeys: String, CodingKey { case method, params }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(AgentMethod.self, forKey: .method) {
    case .screenStatus: self = .screenStatus
    case .listCaptureTargets:
      self = .listCaptureTargets(try container.decode(ListCaptureTargetsRequest.self, forKey: .params))
    case .capture: self = .capture(try container.decode(CaptureRequest.self, forKey: .params))
    case .getLastCapture:
      self = .getLastCapture(try container.decode(GetLastCaptureRequest.self, forKey: .params))
    case .editCapture:
      self = .editCapture(try container.decode(EditCaptureRequest.self, forKey: .params))
    case .processCapture:
      self = .processCapture(try container.decode(ProcessCaptureRequest.self, forKey: .params))
    case .deliverCapture:
      self = .deliverCapture(try container.decode(DeliverCaptureRequest.self, forKey: .params))
    case .findText: self = .findText(try container.decode(FindTextRequest.self, forKey: .params))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(method, forKey: .method)
    switch self {
    case .screenStatus: try container.encode([String: String](), forKey: .params)
    case .listCaptureTargets(let request): try container.encode(request, forKey: .params)
    case .capture(let request): try container.encode(request, forKey: .params)
    case .getLastCapture(let request): try container.encode(request, forKey: .params)
    case .editCapture(let request): try container.encode(request, forKey: .params)
    case .processCapture(let request): try container.encode(request, forKey: .params)
    case .deliverCapture(let request): try container.encode(request, forKey: .params)
    case .findText(let request): try container.encode(request, forKey: .params)
    }
  }
}

public struct AgentIPCRequest: Codable, Equatable, Sendable {
  public var protocolVersion: Int
  public var id: String
  public var client: AgentClientIdentity
  public var authenticationToken: String?
  public var payload: AgentRequestPayload

  public init(
    protocolVersion: Int = AgentProtocolVersion.current, id: String = UUID().uuidString,
    client: AgentClientIdentity, authenticationToken: String? = nil,
    payload: AgentRequestPayload
  ) {
    self.protocolVersion = protocolVersion; self.id = id; self.client = client
    self.authenticationToken = authenticationToken; self.payload = payload
  }
}

public enum AgentResultPayload: Codable, Equatable, Sendable {
  case screenStatus(ScreenStatusResult)
  case listCaptureTargets(ListCaptureTargetsResult)
  case capture(CaptureArtifact)
  case getLastCapture(CaptureArtifact?)
  case editCapture(CaptureArtifact)
  case processCapture(CaptureArtifact)
  case deliverCapture(DeliveryResult)
  case findText(FindTextResult)

  private enum CodingKeys: String, CodingKey { case method, value }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(AgentMethod.self, forKey: .method) {
    case .screenStatus: self = .screenStatus(try container.decode(ScreenStatusResult.self, forKey: .value))
    case .listCaptureTargets:
      self = .listCaptureTargets(try container.decode(ListCaptureTargetsResult.self, forKey: .value))
    case .capture: self = .capture(try container.decode(CaptureArtifact.self, forKey: .value))
    case .getLastCapture:
      self = .getLastCapture(try container.decodeIfPresent(CaptureArtifact.self, forKey: .value))
    case .editCapture:
      self = .editCapture(try container.decode(CaptureArtifact.self, forKey: .value))
    case .processCapture:
      self = .processCapture(try container.decode(CaptureArtifact.self, forKey: .value))
    case .deliverCapture:
      self = .deliverCapture(try container.decode(DeliveryResult.self, forKey: .value))
    case .findText: self = .findText(try container.decode(FindTextResult.self, forKey: .value))
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .screenStatus(let value):
      try container.encode(AgentMethod.screenStatus, forKey: .method); try container.encode(value, forKey: .value)
    case .listCaptureTargets(let value):
      try container.encode(AgentMethod.listCaptureTargets, forKey: .method); try container.encode(value, forKey: .value)
    case .capture(let value):
      try container.encode(AgentMethod.capture, forKey: .method); try container.encode(value, forKey: .value)
    case .getLastCapture(let value):
      try container.encode(AgentMethod.getLastCapture, forKey: .method); try container.encodeIfPresent(value, forKey: .value)
    case .editCapture(let value):
      try container.encode(AgentMethod.editCapture, forKey: .method); try container.encode(value, forKey: .value)
    case .processCapture(let value):
      try container.encode(AgentMethod.processCapture, forKey: .method); try container.encode(value, forKey: .value)
    case .deliverCapture(let value):
      try container.encode(AgentMethod.deliverCapture, forKey: .method); try container.encode(value, forKey: .value)
    case .findText(let value):
      try container.encode(AgentMethod.findText, forKey: .method); try container.encode(value, forKey: .value)
    }
  }
}

public struct AgentIPCResponse: Codable, Equatable, Sendable {
  public var protocolVersion: Int
  public var id: String
  public var result: AgentResultPayload?
  public var error: AgentError?

  public init(
    protocolVersion: Int = AgentProtocolVersion.current, id: String,
    result: AgentResultPayload? = nil, error: AgentError? = nil
  ) {
    self.protocolVersion = protocolVersion; self.id = id
    self.result = result; self.error = error
  }
}

/// The socket protocol is one compact JSON document per line. Encoded base64 must not contain newlines.
public enum AgentIPCFraming {
  public static let maximumRequestBytes = 64 * 1_024
  public static let maximumResponseBytes = 20 * 1_024 * 1_024
  public static let maximumPayloadBytes = maximumResponseBytes
}
