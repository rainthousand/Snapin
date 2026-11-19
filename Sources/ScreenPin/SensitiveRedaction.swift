import Foundation
import Vision

enum SensitiveRedaction {
  // Match an email address or a mainland Chinese mobile number, including its optional
  // country code. Bound the digit run so order IDs don't get partially covered.
  private static let pattern = try! NSRegularExpression(
    pattern: #"(?i)[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)+|(?<![0-9A-Z])(?:\+?86[ -]?)?1[3-9][0-9][ -]?[0-9]{4}[ -]?[0-9]{4}(?![0-9A-Z])"#)

  static func ranges(in text: String) -> [Range<String.Index>] {
    pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
      .compactMap { Range($0.range, in: text) }
  }

  /// Vision and the native canvas both use bottom-left coordinates. Add a small margin
  /// around glyphs and clip to the crop, including on Retina and offset selections.
  static func canvasRect(_ normalized: CGRect, in selection: CGRect) -> CGRect? {
    let box = CGRect(x: selection.minX + normalized.minX * selection.width,
      y: selection.minY + normalized.minY * selection.height,
      width: normalized.width * selection.width, height: normalized.height * selection.height)
    guard !box.isEmpty else { return nil }
    let result = box.insetBy(dx: -2, dy: -2).integral.intersection(selection)
    return result.isEmpty ? nil : result
  }

  static func detect(_ snapshot: CaptureRenderSnapshot) async throws -> [CGRect] {
    let cancellation = VisionCancellation()
    return try await withTaskCancellationHandler {
      try await ImageDelivery.prepareValue {
        guard let image = snapshot.render() else { throw ImageDeliveryError.encodingFailed }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        guard cancellation.install([request]) else { throw CancellationError() }
        defer { cancellation.releaseRequests() }
        try VNImageRequestHandler(cgImage: image).perform([request])
        var boxes: [CGRect] = []
        for observation in request.results ?? [] {
          try Task.checkCancellation()
          guard let candidate = observation.topCandidates(1).first else { continue }
          for range in ranges(in: candidate.string) {
            // Vision may only have word or line geometry. A conservative whole-line cover
            // is preferable to clipping some of the sensitive value.
            let normalized = (try? candidate.boundingBox(for: range))?.boundingBox ?? observation.boundingBox
            if let rect = canvasRect(normalized, in: snapshot.selection), !boxes.contains(rect) {
              guard boxes.count < ImportedContentLimits.maximumMarks else { throw ScanLimit.exceeded }
              boxes.append(rect)
            }
          }
        }
        return boxes
      }
    } onCancel: { cancellation.cancel() }
  }

  enum ScanLimit: Error { case exceeded }
}
