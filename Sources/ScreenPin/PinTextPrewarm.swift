import CoreGraphics
import Foundation
import OSLog
import VisionKit

@MainActor
final class PinTextPrewarm {
  static let shared = PinTextPrewarm()
  nonisolated private static let logger = Logger(subsystem: "local.screenpin.app", category: "PinTextPrewarm")
  private let prepare: @Sendable () async -> Void
  private var preparation: Task<Void, Never>?
  private var scheduledOrUsed = false

  init(prepare: @escaping @Sendable () async -> Void = PinTextPrewarm.prepareModel) {
    self.prepare = prepare
  }

  /// Run once, after launch, using only a generated image. The ordinary OCR feature
  /// uses Vision; warming that model alone does not start Live Text's analysis service.
  @discardableResult
  func schedule(after delay: Duration = .milliseconds(750)) -> Task<Void, Never>? {
    guard !scheduledOrUsed else { return nil }
    scheduledOrUsed = true
    let prepare = prepare
    let task = Task.detached(priority: .utility) {
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled else { return }
      await prepare()
    }
    preparation = task
    return task
  }

  func prioritizeUserRequest() {
    scheduledOrUsed = true
    preparation?.cancel()
    preparation = nil
  }

  static func recognize(_ image: CGImage) async throws -> ImageAnalysis {
    shared.prioritizeUserRequest()
    // A user request has its own analyzer and never awaits the optional preparation task.
    return try await analyze(image)
  }

  nonisolated private static func analyze(_ image: CGImage) async throws -> sending ImageAnalysis {
    try Task.checkCancellation()
    return try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
  }

  nonisolated private static func prepareModel() async {
    guard ImageAnalyzer.isSupported, !Task.isCancelled,
      let sample = VisionOCRService.preparationImage() else { return }
    let start = DispatchTime.now().uptimeNanoseconds
    do {
      let result = try await analyze(sample)
      guard !Task.isCancelled, result.hasResults(for: .text) else { return }
      let milliseconds = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
      logger.info("Live Text preparation completed in \(milliseconds, privacy: .public) ms")
    } catch {
      if !Task.isCancelled { logger.info("Live Text preparation unavailable") }
    }
  }
}
