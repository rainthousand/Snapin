import Foundation

/// An allowlisted, bounded in-memory ledger. Never accept messages, paths, OCR or image data.
enum DiagnosticOperation: String, Codable, CaseIterable, Sendable {
  case startup, capture, copy, ocr, pin, mcp
  var budgetMilliseconds: Double {
    switch self {
    case .startup: 500
    case .capture: 1_000
    case .copy, .pin: 250
    case .ocr, .mcp: 1_500
    }
  }
}

enum DiagnosticOutcome: String, Codable, Sendable {
  case success, failure, cancelled, timeout, permissionRequired, busy
}

/// Fixed codes only. Never accept a free-form exception message, title, path or OCR text.
enum DiagnosticCode: String, Codable, Sendable {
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
  case operationTimeout = "OPERATION_TIMEOUT"
  case ocrEmpty = "OCR_EMPTY"
  case ocrRecognitionFailed = "OCR_RECOGNITION_FAILED"
  case ocrTimeout = "OCR_TIMEOUT"
  case captureFailed = "CAPTURE_FAILED"
  case copyFailed = "COPY_FAILED"
  case screenSessionLocked = "SCREEN_SESSION_LOCKED"
}

struct PerformanceSample: Codable, Equatable, Sendable {
  let operation: DiagnosticOperation
  let milliseconds: Double
  let outcome: DiagnosticOutcome
  let code: DiagnosticCode?
}

struct PerformanceSummary: Codable, Sendable {
  let operation: DiagnosticOperation
  let count: Int
  let successfulCount: Int
  let p50Milliseconds: Double?
  let p95Milliseconds: Double?
  let slowCount: Int
  let budgetMilliseconds: Double
}

final class PerformanceLedger: @unchecked Sendable {
  static let shared = PerformanceLedger()
  private let lock = NSLock()
  private var samples: [PerformanceSample] = []
  private let capacity: Int

  init(capacity: Int = 200) { self.capacity = min(1_000, max(1, capacity)) }

  func record(_ operation: DiagnosticOperation, startedAt: UInt64,
    outcome: DiagnosticOutcome = .success, code: DiagnosticCode? = nil,
    now: UInt64 = DispatchTime.now().uptimeNanoseconds)
  {
    guard now >= startedAt else { return }
    record(operation, milliseconds: Double(now - startedAt) / 1_000_000, outcome: outcome, code: code)
  }

  func record(_ operation: DiagnosticOperation, milliseconds: Double,
    outcome: DiagnosticOutcome = .success, code: DiagnosticCode? = nil)
  {
    guard milliseconds.isFinite, milliseconds >= 0, milliseconds <= 600_000 else { return }
    lock.lock()
    defer { lock.unlock() }
    if samples.count >= capacity { samples.removeFirst(samples.count - capacity + 1) }
    samples.append(PerformanceSample(operation: operation, milliseconds: milliseconds, outcome: outcome, code: code))
  }

  func snapshot() -> [PerformanceSample] {
    lock.lock(); defer { lock.unlock() }
    return samples
  }

  static func summaries(_ samples: [PerformanceSample]) -> [PerformanceSummary] {
    DiagnosticOperation.allCases.map { operation in
      let matching = samples.filter { $0.operation == operation }
      let successful = matching.filter { $0.outcome == .success }.map(\.milliseconds).sorted()
      func percentile(_ fraction: Double) -> Double? {
        guard !successful.isEmpty else { return nil }
        return successful[max(0, Int(ceil(Double(successful.count) * fraction)) - 1)]
      }
      return PerformanceSummary(operation: operation, count: matching.count,
        successfulCount: successful.count, p50Milliseconds: percentile(0.5),
        p95Milliseconds: percentile(0.95),
        slowCount: successful.filter { $0 > operation.budgetMilliseconds }.count,
        budgetMilliseconds: operation.budgetMilliseconds)
    }
  }
}
