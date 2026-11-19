import Foundation

/// Keep application, socket and MCP waits in the same order. A client must not give up
/// before the application can return its final image or an explicit failure.
public enum AgentRequestTiming {
  public static func operationTimeout(for payload: AgentRequestPayload) -> UInt64 {
    switch payload {
    case .capture(let request) where request.target == .userSelection: return 65
    case .capture(let request) where request.target == .userScrolling: return 125
    case .deliverCapture(let request) where request.action == .export: return 125
    default: return 20
    }
  }

  public static func serverReplyTimeout(for payload: AgentRequestPayload) -> Int {
    switch payload {
    case .capture(let request) where request.target == .userScrolling: return 130
    case .deliverCapture(let request) where request.action == .export: return 130
    default: return 75
    }
  }

  public static func clientResponseTimeout(for payload: AgentRequestPayload) -> Int {
    serverReplyTimeout(for: payload) + 5
  }
}
