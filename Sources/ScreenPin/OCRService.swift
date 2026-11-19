import CoreGraphics
import CoreText
import Foundation
import OSLog
import Vision

enum OCRFailure: Error, Equatable, Sendable {
  case empty
  case cancelled
  case timeout
  case recognition(String)

  var message: String {
    switch self {
    case .empty: return "没有识别到文字，剪贴板未改变。请重新框选清晰的文字区域。"
    case .cancelled: return "已取消识别，剪贴板未改变。"
    case .timeout: return "识别超时，已停止等待。请缩小选区后重试。"
    case .recognition(let detail): return "文字识别失败：\(detail)"
    }
  }
}

protocol OCRCancelling: Sendable { func cancel() }

/// Vision's supported-language discovery is stable for the process, but querying it repeatedly
/// performs avoidable framework work on every OCR invocation. The lock also keeps independently
/// created OCR service instances from racing during first use.
final class OCRLanguageCache: @unchecked Sendable {
  private let lock = NSLock()
  private var cached: [String]?

  func preferredLanguages(
    supportedLanguages: () throws -> [String]
  ) throws -> [String] {
    lock.lock()
    defer { lock.unlock() }
    if let cached {
      return cached
    }
    let preferred = ["zh-Hans", "zh-Hant", "en-US"]
    let supported = try supportedLanguages()
    let resolved = preferred.filter(supported.contains)
    cached = resolved
    return resolved
  }
}

@MainActor
protocol OCRRecognizing {
  func start(
    _ image: CGImage,
    completion: @escaping @Sendable (Result<String, OCRFailure>) -> Void
  ) -> any OCRCancelling
}

/// All mutable state is protected by the lock; only immutable CGImage crosses queues.
final class VisionCancellation: OCRCancelling, @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var requests: [VNRequest] = []
  private var onCancel: (@Sendable () -> Void)?

  func whenCancelled(_ action: @escaping @Sendable () -> Void) {
    lock.lock()
    if cancelled {
      lock.unlock()
      action()
    } else {
      onCancel = action
      lock.unlock()
    }
  }

  var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled
  }

  func install(_ requests: [VNRequest]) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !cancelled else { return false }
    self.requests = requests
    return true
  }

  func cancel() {
    lock.lock()
    guard !cancelled else { lock.unlock(); return }
    cancelled = true
    let current = requests
    let action = onCancel
    onCancel = nil
    requests.removeAll()
    lock.unlock()
    current.forEach { $0.cancel() }
    action?()
  }

  func releaseRequests() {
    lock.lock()
    requests.removeAll()
    lock.unlock()
  }
}

/// At most one scheduled/running request and one latest pending request own images.
/// DispatchQueue.async alone is unbounded: cancelled closures still retain their CGImages until
/// a slow native Vision request returns. Replacing/cancelling pending work releases it now.
final class OCRWorkScheduler: @unchecked Sendable {
  typealias Work = @Sendable () -> Void
  private struct Job: Sendable {
    let id: UUID
    let work: Work
    let discarded: Work
  }
  private let lock = NSLock()
  private let execute: @Sendable (@escaping Work) -> Void
  private var running = false
  private var pending: Job?

  init(execute: @escaping @Sendable (@escaping Work) -> Void) { self.execute = execute }

  func submit(id: UUID, work: @escaping Work, discarded: @escaping Work) {
    let job = Job(id: id, work: work, discarded: discarded)
    lock.lock()
    if running {
      let previous = pending
      pending = job
      lock.unlock()
      previous?.discarded()
    } else {
      running = true
      lock.unlock()
      execute { self.perform(job) }
    }
  }

  func cancelPending(id: UUID) {
    lock.lock()
    let discarded = pending?.id == id ? pending : nil
    if discarded != nil { pending = nil }
    lock.unlock()
    discarded?.discarded()
  }

  private func perform(_ job: Job) {
    job.work()
    lock.lock()
    let next = pending
    pending = nil
    if next == nil { running = false }
    lock.unlock()
    if let next { execute { self.perform(next) } }
  }
}

/// Lightweight scheduling state only; no image or recognition content is retained here.
/// A real request arriving while preparation is still queued takes precedence over that work.
final class OCRPreparationGate: @unchecked Sendable {
  private let lock = NSLock()
  private let cooldownNanoseconds: UInt64
  private var lastSuccessfulUse: UInt64?
  private var preparationScheduled = false
  private var pendingRequests = 0

  init(cooldownNanoseconds: UInt64 = 60_000_000_000) {
    self.cooldownNanoseconds = cooldownNanoseconds
  }

  func schedulePreparation(at now: UInt64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !preparationScheduled, pendingRequests == 0 else { return false }
    if let lastSuccessfulUse, now >= lastSuccessfulUse,
      now - lastSuccessfulUse < cooldownNanoseconds
    { return false }
    preparationScheduled = true
    return true
  }

  func shouldPerformPreparation() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return preparationScheduled && pendingRequests == 0
  }

  func finishPreparation(succeeded: Bool, at now: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    preparationScheduled = false
    if succeeded { lastSuccessfulUse = now }
  }

  func requestStarted() {
    lock.lock()
    pendingRequests += 1
    lock.unlock()
  }

  func requestFinished(modelWasUsed: Bool, at now: UInt64) {
    lock.lock()
    defer { lock.unlock() }
    pendingRequests = max(0, pendingRequests - 1)
    if modelWasUsed { lastSuccessfulUse = now }
  }
}

@MainActor
final class VisionOCRService: OCRRecognizing {
  // Keep preparation and real requests on the same worker. A cold Vision model is relatively
  // expensive; starting duplicate model loads in parallel wastes CPU and increases peak memory.
  nonisolated private static let queue = DispatchQueue(
    label: "local.screenpin.ocr", qos: .userInitiated)
  nonisolated private static let scheduler = OCRWorkScheduler { work in queue.async(execute: work) }
  nonisolated private static let languageCache = OCRLanguageCache()
  nonisolated private static let preparationGate = OCRPreparationGate()
  nonisolated private static let logger = Logger(
    subsystem: "local.screenpin.app", category: "OCRLatency")

  /// Call after the status item has appeared, not on the launch-critical main-thread path.
  /// Only an internal, memory-only sample is used: no screen capture, clipboard, or user data.
  /// The one-minute cooldown also covers recent real recognition; this is not a repeating timer.
  static func prepare() {
    guard preparationGate.schedulePreparation(at: DispatchTime.now().uptimeNanoseconds) else {
      return
    }
    queue.async {
      autoreleasepool {
        var succeeded = false
        defer {
          preparationGate.finishPreparation(
            succeeded: succeeded, at: DispatchTime.now().uptimeNanoseconds)
        }
        guard preparationGate.shouldPerformPreparation() else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        do {
          guard let image = preparationImage() else { return }
          let request = try textRequest()
          let barcode = barcodeRequest()
          try VNImageRequestHandler(cgImage: image, options: [:]).perform([request, barcode])
          succeeded = true
          let milliseconds = elapsedMilliseconds(since: started)
          logger.info("OCR model preparation completed in \(milliseconds, privacy: .public) ms")
        } catch {
          // Preparation is optional. A later real request still performs normal error handling.
          logger.info("OCR model preparation unavailable; the next request will load on demand")
        }
      }
    }
  }

  func start(
    _ image: CGImage,
    completion: @escaping @Sendable (Result<String, OCRFailure>) -> Void
  ) -> any OCRCancelling {
    let cancellation = VisionCancellation()
    let jobID = UUID()
    let submitted = DispatchTime.now().uptimeNanoseconds
    Self.preparationGate.requestStarted()
    Self.scheduler.submit(id: jobID, work: {
      autoreleasepool {
        let queuedMilliseconds = Self.elapsedMilliseconds(since: submitted)
        var outcome = "failed"
        var modelWasUsed = false
        var performMilliseconds = 0
        var postprocessMilliseconds = 0
        defer {
          cancellation.releaseRequests()
          Self.preparationGate.requestFinished(
            modelWasUsed: modelWasUsed, at: DispatchTime.now().uptimeNanoseconds)
          // Never log the recognized text, image pixels, clipboard content, or an error payload.
          Self.logger.info(
            "OCR \(outcome, privacy: .public): queueWait=\(queuedMilliseconds, privacy: .public) ms perform=\(performMilliseconds, privacy: .public) ms postprocess=\(postprocessMilliseconds, privacy: .public) ms pixels=\(image.width, privacy: .public)x\(image.height, privacy: .public)")
        }
        guard !cancellation.isCancelled else {
          outcome = "cancelled"
          completion(.failure(.cancelled))
          return
        }
        do {
          let request = try Self.textRequest()
          let barcodeRequest = Self.barcodeRequest()
          guard cancellation.install([request, barcodeRequest]) else {
            outcome = "cancelled"
            completion(.failure(.cancelled))
            return
          }
          let performStarted = DispatchTime.now().uptimeNanoseconds
          do {
            defer { performMilliseconds = Self.elapsedMilliseconds(since: performStarted) }
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request, barcodeRequest])
          }
          modelWasUsed = true
          guard !cancellation.isCancelled else {
            outcome = "cancelled"
            completion(.failure(.cancelled))
            return
          }
          let postprocessStarted = DispatchTime.now().uptimeNanoseconds
          let fragments = (request.results ?? []).compactMap { observation -> TextFragment? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            return TextFragment(text: text, bounds: observation.boundingBox)
          }
          let text = TextOrdering.join(fragments).trimmingCharacters(in: .whitespacesAndNewlines)
          let codes = (barcodeRequest.results ?? []).compactMap(\.payloadStringValue)
          let content = RecognizedContent.merge(text: text, codes: codes)
          postprocessMilliseconds = Self.elapsedMilliseconds(since: postprocessStarted)
          outcome = content.isEmpty ? "empty" : "completed"
          completion(content.isEmpty ? .failure(.empty) : .success(content))
        } catch {
          if cancellation.isCancelled {
            outcome = "cancelled"
            completion(.failure(.cancelled))
          } else {
            completion(.failure(.recognition(error.localizedDescription)))
          }
        }
      }
    }, discarded: {
      Self.preparationGate.requestFinished(
        modelWasUsed: false, at: DispatchTime.now().uptimeNanoseconds)
      completion(.failure(.cancelled))
    })
    cancellation.whenCancelled { Self.scheduler.cancelPending(id: jobID) }
    return cancellation
  }

  nonisolated private static func textRequest() throws -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    // Keep Chinese first. An English-first or .fast-only shortcut is quicker on some digits but
    // measurably turns mixed Chinese text into Latin gibberish. Warm the accurate model instead.
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.recognitionLanguages = try languageCache.preferredLanguages {
      try request.supportedRecognitionLanguages()
    }
    return request
  }

  nonisolated private static func barcodeRequest() -> VNDetectBarcodesRequest {
    let request = VNDetectBarcodesRequest()
    request.symbologies = [.qr, .aztec, .dataMatrix, .pdf417, .code128, .ean13, .ean8, .upce]
    return request
  }

  nonisolated private static func elapsedMilliseconds(since start: UInt64) -> Int {
    Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
  }

  nonisolated static func preparationImage() -> CGImage? {
    let width = 384
    let height = 80
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let sample = NSAttributedString(
      string: "Snapin 0123456789 中文",
      attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
          "PingFangSC-Regular" as CFString, 28, nil),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
      ])
    context.textPosition = CGPoint(x: 12, y: 24)
    CTLineDraw(CTLineCreateWithAttributedString(sample), context)
    return context.makeImage()
  }
}

enum RecognizedContent {
  static func merge(text: String, codes: [String]) -> String {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var seen = Set<String>()
    let uniqueCodes = codes.compactMap { raw -> String? in
      let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !value.isEmpty, !text.contains(value), seen.insert(value).inserted else { return nil }
      return value
    }
    return ([text].filter { !$0.isEmpty } + uniqueCodes).joined(separator: "\n")
  }
}

struct TextFragment: Sendable {
  var text: String
  var bounds: CGRect
}

enum TextOrdering {
  static func join(_ fragments: [TextFragment]) -> String {
    var rows: [[TextFragment]] = []
    for fragment in fragments.sorted(by: { $0.bounds.midY > $1.bounds.midY }) {
      if let index = rows.firstIndex(where: { row in
        let anchor = row[0].bounds
        return abs(anchor.midY - fragment.bounds.midY) < min(anchor.height, fragment.bounds.height)
          * 0.5
      }) {
        rows[index].append(fragment)
      } else {
        rows.append([fragment])
      }
    }
    return rows.map {
      $0.sorted(by: { $0.bounds.minX < $1.bounds.minX }).map(\.text).joined(separator: " ")
    }
    .joined(separator: "\n")
  }
}
