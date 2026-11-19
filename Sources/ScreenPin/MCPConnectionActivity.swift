import Foundation
import SnapinAgentProtocol

/// One content-free, in-memory observation. This is recent activity, not a persistent connection
/// or proof that a particular client's cached tools were refreshed. Never persist identities,
/// process IDs, request IDs, titles, paths, arguments, tokens or screenshot/OCR content.
@MainActor
final class MCPConnectionActivity {
  static let shared = MCPConnectionActivity()
  static let didChange = Notification.Name("SnapinMCPRecentRequestDidChange")
  static let recentSeconds = 600

  struct Snapshot: Encodable, Equatable, Sendable {
    enum State: String, Encodable, Sendable { case notObserved, recent, expired }
    enum Transport: String, Encodable, Sendable { case direct, relay, legacyUnknown }
    let state: State
    let transport: Transport?
    let helperVersion: String?
    let toolsetVersion: String?
    /// Rounded elapsed time, capped at ten minutes. No wall-clock timestamp is exported.
    let ageSeconds: Int?

    func message(installedVersion: String?) -> String {
      guard state != .notObserved else { return "尚未收到客户端请求" }
      guard state == .recent else { return "最近 10 分钟未收到客户端请求" }
      let age = ageSeconds ?? 0
      let when = age < 60 ? "刚刚" : "\(age / 60) 分钟前"
      if transport == .relay {
        return "\(when)收到旧连接的转接请求；新工具需在客户端重新连接"
      }
      if transport == .legacyUnknown {
        return "\(when)收到兼容连接请求；客户端工具列表未知"
      }
      if let helperVersion, let installedVersion, helperVersion != installedVersion {
        return "\(when)收到旧版组件的请求；请在客户端重新连接"
      }
      return "\(when)收到客户端请求；工具列表以客户端为准"
    }
  }

  private var last: (uptime: TimeInterval, transport: Snapshot.Transport,
    helperVersion: String?, toolsetVersion: String?)?

  /// Called only after the socket's signed-peer and pairing-token checks. Health checks are
  /// deliberately excluded, including old helpers' relayed --diagnose calls: checking our own
  /// installed component must never manufacture evidence of an actual client request.
  func record(client: AgentClientIdentity, payload: AgentRequestPayload,
    uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    if case .screenStatus = payload { return }
    guard uptime.isFinite, uptime >= 0 else { return }
    let transport: Snapshot.Transport
    switch client.transport {
    case .direct: transport = .direct
    case .installedHelperRelay: transport = .relay
    case nil: transport = .legacyUnknown
    }
    last = (uptime, transport, DiagnosticMetadata.version(client.version),
      DiagnosticMetadata.version(client.toolsetVersion))
    NotificationCenter.default.post(name: Self.didChange, object: self)
  }

  func snapshot(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Snapshot {
    guard let last else {
      return Snapshot(state: .notObserved, transport: nil, helperVersion: nil,
        toolsetVersion: nil, ageSeconds: nil)
    }
    let elapsed = uptime - last.uptime
    let age = !elapsed.isFinite || elapsed < 0 ? Self.recentSeconds
      : Int(min(Double(Self.recentSeconds), elapsed))
    return Snapshot(state: age < Self.recentSeconds ? .recent : .expired,
      transport: last.transport, helperVersion: last.helperVersion,
      toolsetVersion: last.toolsetVersion, ageSeconds: age)
  }
}
