import Darwin
import Foundation
import SnapinAgentProtocol

/// Each request owns its token. shutdown and detach are locked together so a late notification
/// can never touch an OS descriptor recycled for the next request. The owner alone closes it.
final class MCPRequestCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var descriptor: Int32?
  private var child: Process?
  var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
  func check() throws {
    if isCancelled { throw AgentError(code: .cancelled, message: "MCP request cancelled.") }
  }
  func attach(descriptor: Int32) {
    lock.lock(); defer { lock.unlock() }
    self.descriptor = descriptor
    if cancelled { Darwin.shutdown(descriptor, SHUT_RDWR) }
  }
  func detach(descriptor: Int32) {
    lock.lock(); defer { lock.unlock() }
    if self.descriptor == descriptor { self.descriptor = nil }
  }
  func attach(child: Process) {
    lock.lock(); defer { lock.unlock() }
    self.child = child
    if cancelled, child.isRunning { child.terminate() }
  }
  func detach(child: Process) {
    lock.lock(); defer { lock.unlock() }
    if self.child === child { self.child = nil }
  }
  func cancel() {
    lock.lock(); defer { lock.unlock() }
    cancelled = true
    if let descriptor { Darwin.shutdown(descriptor, SHUT_RDWR) }
    // Keep the actual Process, not a cached pid_t. Foundation tracks termination/reaping
    // for this instance; never send a signal to a raw PID after it may have been reused.
    if let child, child.isRunning { child.terminate() }
  }
}

enum MCPRequestContext {
  @TaskLocal static var cancellation: MCPRequestCancellation?
}

/// Exactly one active tools/call; no unbounded queue retaining attacker-controlled arguments.
final class MCPRequestRegistry: @unchecked Sendable {
  private let lock = NSLock()
  private var active: (id: JSONValue, token: MCPRequestCancellation)?
  private var closed = false
  func begin(id: JSONValue) -> MCPRequestCancellation? {
    lock.lock(); defer { lock.unlock() }
    guard !closed, active == nil else { return nil }
    let token = MCPRequestCancellation(); active = (id, token); return token
  }
  func finish(_ token: MCPRequestCancellation) {
    lock.lock(); defer { lock.unlock() }
    if active?.token === token { active = nil }
  }
  func cancel(id: JSONValue) {
    lock.lock(); defer { lock.unlock() }
    if active?.id == id { active?.token.cancel() }
  }
  func close() {
    lock.lock(); defer { lock.unlock() }
    closed = true; active?.token.cancel()
  }
}
