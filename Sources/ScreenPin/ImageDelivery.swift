import CoreGraphics
import Foundation

enum ImageDeliveryError: Error {
  case busy, encodingFailed
}

/// ImageIO cannot interrupt an encode already in native code. All human-facing copy/export
/// preparation shares this budget, including cancelled jobs until their native work exits.
private final class ImageDeliveryBudget: @unchecked Sendable {
  static let shared = ImageDeliveryBudget()
  private let lock = NSLock()
  private var running = 0
  func acquire() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard running < 2 else { return false }
    running += 1
    return true
  }
  func release() { lock.lock(); running -= 1; lock.unlock() }
}

enum ImageDelivery {
  static func preparePNG(_ image: CGImage,
    presentation: ScreenshotPresentationOptions? = nil) async throws -> Data {
    try await prepare {
      let output: CGImage
      if let presentation {
        guard let decorated = ScreenshotPresentationRenderer.render(image, options: presentation)
        else { throw ImageDeliveryError.encodingFailed }
        output = decorated
      } else { output = image }
      try Task.checkCancellation()
      return try ImageEncoding.png(output)
    }
  }

  /// The selected destination remains untouched while bytes are written. The caller must
  /// recheck its live UI generation immediately before `commit`, then always discard staging.
  static func stage(_ data: Data, for destination: URL) async throws -> AgentDeliveryFile {
    try await prepareValue({ try AgentDeliveryFile.stage(data, for: destination) },
      discardOnCancellation: { $0.discard() })
  }

  static func prepare(_ work: @escaping @Sendable () throws -> Data) async throws -> Data {
    try await prepareValue(work)
  }

  /// Shared bounded executor for both encoded bytes and staged exports. A native operation
  /// may finish after cancellation, so owned resources are discarded before losing its result.
  /// If `work` throws, it remains responsible for cleaning resources it never returned.
  static func prepareValue<Value: Sendable>(
    _ work: @escaping @Sendable () throws -> Value,
    discardOnCancellation: @escaping @Sendable (Value) -> Void = { _ in }
  ) async throws -> Value {
    try Task.checkCancellation()
    guard ImageDeliveryBudget.shared.acquire() else { throw ImageDeliveryError.busy }
    let worker = Task.detached(priority: .userInitiated) {
      defer { ImageDeliveryBudget.shared.release() }
      try Task.checkCancellation()
      return try autoreleasepool(invoking: work)
    }
    return try await withTaskCancellationHandler {
      let result = try await worker.value
      if Task.isCancelled {
        discardOnCancellation(result)
        throw CancellationError()
      }
      return result
    } onCancel: { worker.cancel() }
  }
}

/// One explicit action per UI owner. Duplicated shortcuts/clicks are ignored while preparing;
/// replacing content or closing the owner invalidates a result even if native work finishes.
@MainActor
final class ImageDeliveryOperation {
  private var request: UUID?
  private var task: Task<Void, Never>?
  var onCancel: (() -> Void)?

  func begin() -> UUID? {
    guard request == nil else { return nil }
    let next = UUID(); request = next
    return next
  }
  func isCurrent(_ token: UUID) -> Bool { request == token }
  func attach(_ task: Task<Void, Never>, for token: UUID) {
    guard isCurrent(token) else { task.cancel(); return }
    self.task = task
  }
  func finish(_ token: UUID) {
    guard isCurrent(token) else { return }
    request = nil; task = nil; onCancel = nil
  }
  func invalidate() {
    request = nil
    task?.cancel(); task = nil
    let cancel = onCancel; onCancel = nil
    cancel?()
  }
}
