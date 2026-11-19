import CoreGraphics
import Foundation
import OSLog

@MainActor
final class OCRCoordinator {
  enum State: Equatable {
    case idle, recognizing
    case succeeded(String)
    case failed(OCRFailure)
    case cancelled
  }
  private(set) var state: State = .idle
  var onChange: ((State) -> Void)?
  var onSuccess: ((String) -> Void)?
  private let service: any OCRRecognizing
  private let timeoutNanoseconds: UInt64
  private var currentID: UUID?
  private var operation: (any OCRCancelling)?
  private var timeoutTask: Task<Void, Never>?
  private var escapeSession: UUID?
  private var displayObservation: DisplayLifecycleObservation?
  private let clock = ContinuousClock()
  private var startedAt: ContinuousClock.Instant?
  private var diagnosticStartedAt: UInt64?
  private let performance: PerformanceLedger
  private static let latencyLog = Logger(subsystem: "local.screenpin.app", category: "OCRLatency")

  init(service: any OCRRecognizing, timeoutNanoseconds: UInt64 = 15_000_000_000,
    performance: PerformanceLedger = .shared) {
    self.service = service
    self.timeoutNanoseconds = timeoutNanoseconds
    self.performance = performance
    displayObservation = DisplayLifecycleObservation { [weak self] in self?.cancel() }
  }

  func start(_ image: CGImage) {
    invalidate()
    let id = UUID()
    currentID = id
    let started = clock.now
    startedAt = started
    diagnosticStartedAt = DispatchTime.now().uptimeNanoseconds
    escapeSession = CaptureCancellation.shared.begin { [weak self] in self?.cancel() }
    // Submit before creating the notice's AppKit views. A synchronous service callback is
    // still delivered through a MainActor task, so it cannot race this state transition.
    operation = service.start(image) { [weak self] result in
      Task { @MainActor in self?.finish(result, id: id) }
    }
    let submitted = clock.now
    update(.recognizing)
    Self.latencyLog.info(
      "submit=\(started.duration(to: submitted).description, privacy: .public) feedback=\(submitted.duration(to: self.clock.now).description, privacy: .public) width=\(image.width) height=\(image.height)"
    )
    // A notice callback is allowed to cancel immediately. Do not retain a timeout for it.
    guard currentID == id else { return }
    timeoutTask = Task { [weak self, timeoutNanoseconds] in
      do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
      self?.finish(.failure(.timeout), id: id)
    }
  }

  func cancel() {
    guard currentID != nil else { return }
    invalidate()
    update(.cancelled)
  }

  private func finish(_ result: Result<String, OCRFailure>, id: UUID) {
    // Late callbacks after timeout/cancellation must never replace the clipboard.
    guard currentID == id else { return }
    let started = startedAt
    let recognized = clock.now
    let diagnosticOutcome: DiagnosticOutcome
    let diagnosticCode: DiagnosticCode?
    switch result {
    case .success(let text):
      diagnosticOutcome = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .failure : .success
      diagnosticCode = diagnosticOutcome == .success ? nil : .ocrEmpty
    case .failure(let error):
      diagnosticOutcome = error == .timeout ? .timeout : error == .cancelled ? .cancelled : .failure
      switch error {
      case .empty: diagnosticCode = .ocrEmpty
      case .cancelled: diagnosticCode = .cancelled
      case .timeout: diagnosticCode = .ocrTimeout
      case .recognition: diagnosticCode = .ocrRecognitionFailed
      }
    }
    invalidate(outcome: diagnosticOutcome, code: diagnosticCode)
    let outcome: String
    switch result {
    case .success(let text) where diagnosticOutcome == .success:
      outcome = "success"
      onSuccess?(text)
      update(.succeeded(text))
    case .success:
      outcome = "empty"
      update(.failed(.empty))
    case .failure(let error):
      outcome = error == .timeout ? "timeout" : "failure"
      update(.failed(error))
    }
    // Metadata only: never write recognized content, screenshots, or error payloads to logs.
    if let started {
      Self.latencyLog.info(
        "recognition=\(started.duration(to: recognized).description, privacy: .public) delivery=\(recognized.duration(to: self.clock.now).description, privacy: .public) outcome=\(outcome, privacy: .public)"
      )
    }
  }

  private func invalidate(outcome: DiagnosticOutcome = .cancelled, code: DiagnosticCode? = .cancelled) {
    if let diagnosticStartedAt {
      // Consume before cancelling the service or invoking any callbacks. Reentrant requests
      // cannot clear the new request's timer, and late/duplicate callbacks cannot record twice.
      self.diagnosticStartedAt = nil
      performance.record(.ocr, startedAt: diagnosticStartedAt, outcome: outcome, code: code)
    }
    CaptureCancellation.shared.end(escapeSession)
    escapeSession = nil
    currentID = nil
    startedAt = nil
    timeoutTask?.cancel()
    timeoutTask = nil
    operation?.cancel()
    operation = nil
  }

  private func update(_ newState: State) {
    state = newState
    onChange?(newState)
  }
}
