import CoreGraphics
import Foundation

/// Ephemeral bridge between the human screenshot workflow and local Agent clients.
/// It intentionally keeps only one in-memory image and never writes into screenshot history.
@MainActor
final class AgentLastCapture {
  static let shared = AgentLastCapture()

  struct Snapshot {
    let image: CGImage
    let capturedAt: Date
  }

  private var latest: Snapshot?
  private var expirationTask: Task<Void, Never>?
  private(set) var cancellationGeneration = 0

  func update(_ image: CGImage, capturedAt: Date = Date()) {
    expirationTask?.cancel()
    latest = Snapshot(image: image, capturedAt: capturedAt)
    expirationTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(600)) } catch { return }
      self?.latest = nil
    }
  }

  func snapshot(maxAge: TimeInterval? = nil, now: Date = Date()) -> Snapshot? {
    guard let latest else { return nil }
    if let maxAge, now.timeIntervalSince(latest.capturedAt) > maxAge { return nil }
    return latest
  }

  func noteSelectionCancellation() { cancellationGeneration &+= 1 }

  func waitForCapture(after date: Date?, cancellationGeneration expectedGeneration: Int,
    timeout: Duration = .seconds(60)) async throws -> Snapshot
  {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
      try Task.checkCancellation()
      guard cancellationGeneration == expectedGeneration else {
        throw AgentSelectionWaitError.cancelled
      }
      if let latest, date == nil || latest.capturedAt > date! { return latest }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw AgentSelectionWaitError.timedOut
  }

  func clear() {
    expirationTask?.cancel()
    expirationTask = nil
    latest = nil
    noteSelectionCancellation()
  }
}

enum AgentSelectionWaitError: Error {
  case cancelled
  case timedOut
}
