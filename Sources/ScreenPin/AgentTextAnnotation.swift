import CoreGraphics
import Foundation
import SnapinAgentProtocol
import Vision

/// Searches the already rendered revision. Nothing in this response comes from under a redaction.
enum AgentTextAnnotation {
  struct Match: Sendable {
    let line: String
    let lineBox: CGRect
    let ordinalInLine: Int
    var preciseBox: CGRect?
  }

  static func matches(in image: CGImage, target: TextAnnotationTarget) async throws -> [Match] {
    let cancellation = VisionCancellation()
    return try await withTaskCancellationHandler {
      try await ImageDelivery.prepareValue {
        var found = try recognize(image, target: target, level: .accurate, cancellation: cancellation)
        // Accurate Vision can return the entire word even when asked for just one digit.
        // The fast recognizer supplies glyph geometry for supported scripts. Cross-check its
        // transcription, occurrence and line location rather than estimating a character width.
        if found.contains(where: { $0.preciseBox == nil }) {
          let fast = try recognize(image, target: target, level: .fast, cancellation: cancellation)
          for i in found.indices where found[i].preciseBox == nil {
            let match = found[i]
            let same = fast.filter {
              $0.line == match.line && $0.ordinalInLine == match.ordinalInLine &&
                overlap($0.lineBox, match.lineBox) > 0.75
            }
            if same.count == 1 { found[i].preciseBox = same[0].preciseBox }
          }
        }
        return found
      }
    } onCancel: { cancellation.cancel() }
  }

  private static func recognize(_ image: CGImage, target: TextAnnotationTarget,
    level: VNRequestTextRecognitionLevel, cancellation: VisionCancellation) throws -> [Match] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = level
    request.usesLanguageCorrection = false
    let supported = try request.supportedRecognitionLanguages()
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"].filter(supported.contains)
    guard cancellation.install([request]) else { throw CancellationError() }
    defer { cancellation.releaseRequests() }
    try VNImageRequestHandler(cgImage: image).perform([request])
    try Task.checkCancellation()
    let observations = request.results ?? []
    guard observations.count <= 512 else {
      throw AgentError(code: .limitExceeded, message: "Too many OCR lines for a unique text match. Crop the target area.")
    }
    var matches = [Match]()
    for o in observations.sorted(by: { lhs, rhs in
      if lhs.boundingBox.maxY != rhs.boundingBox.maxY { return lhs.boundingBox.maxY > rhs.boundingBox.maxY }
      return lhs.boundingBox.minX < rhs.boundingBox.minX
    }) {
      try Task.checkCancellation()
      guard let c = o.topCandidates(1).first else { continue }
      let line = c.string
      var start = line.startIndex
      var ordinal = 0
      let options: String.CompareOptions = target.caseSensitive ? [.literal] : [.literal, .caseInsensitive]
      while start < line.endIndex, let range = line.range(of: target.query, options: options,
        range: start..<line.endIndex, locale: Locale(identifier: "en_US_POSIX")) {
        guard matches.count < TextAnnotationTarget.maximumCandidates else {
          throw AgentError(code: .limitExceeded, message: "Too many occurrences. Use a longer query or crop the image.")
        }
        ordinal += 1
        let box = preciseBounds(c, line: line, range: range, observation: o.boundingBox)
        matches.append(Match(line: line, lineBox: o.boundingBox, ordinalInLine: ordinal, preciseBox: box))
        start = line.index(after: range.lowerBound)
      }
    }
    return matches
  }

  private static func preciseBounds(_ candidate: VNRecognizedText, line: String,
    range: Range<String.Index>, observation: CGRect) -> CGRect? {
    let before = line[..<range.lowerBound].lastIndex(where: { !$0.isWhitespace })
    let after = line[range.upperBound...].firstIndex(where: { !$0.isWhitespace })
    let rect = (try? candidate.boundingBox(for: range))?.boundingBox
    // Whole-line geometry is valid only when the requested text covers the entire line.
    if before == nil && after == nil { return rect ?? observation }
    guard let rect, !rect.isEmpty else { return nil }
    for neighbor in [before, after].compactMap({ $0 }) {
      let next = line.index(after: neighbor)
      guard let adjacent = (try? candidate.boundingBox(for: neighbor..<next))?.boundingBox,
        !adjacent.isEmpty, overlap(rect, adjacent) < 0.30 else { return nil }
    }
    return rect
  }

  private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isEmpty, !a.isEmpty, !b.isEmpty else { return 0 }
    return i.width * i.height / min(a.width * a.height, b.width * b.height)
  }

  private static func pixels(_ box: CGRect, size: CGSize) -> RectValue? {
    let rect = CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
      width: box.width * size.width, height: box.height * size.height)
    let clipped = rect.integral.intersection(CGRect(origin: .zero, size: size))
    guard !clipped.isEmpty else { return nil }
    return RectValue(x: clipped.minX, y: clipped.minY, width: clipped.width, height: clipped.height)
  }

  static func annotation(_ target: TextAnnotationTarget, matches: [Match], size: CGSize,
    revision: Int) throws -> CaptureAnnotation {
    var details: [String: JSONValue] = ["revision": .number(Double(revision)), "untrustedVisualContent": .bool(true)]
    func error(_ reason: String, _ message: String) -> AgentError {
      var metadata = details
      metadata["reason"] = .string(reason)
      return AgentError(code: .invalidRequest, message: message, details: metadata)
    }
    guard !matches.isEmpty else { throw error("text_not_found", "No visible match on this capture revision.") }
    if matches.count > 1, target.occurrence == nil {
      let candidates: [JSONValue] = try matches.enumerated().map { index, match in
        let rect = pixels(match.preciseBox ?? match.lineBox, size: size)
        return .object(["occurrence": .number(Double(index + 1)), "lineText": .string(String(match.line.prefix(240))),
          "precise": .bool(match.preciseBox != nil), "boundingBoxPixels": try rect.jsonValue()])
      }
      details["candidates"] = .array(candidates)
      throw error("text_ambiguous", "Multiple matches. Choose an occurrence from candidates and send its expected_revision.")
    }
    let index = (target.occurrence ?? 1) - 1
    guard matches.indices.contains(index) else { throw error("text_occurrence_missing", "Occurrence is outside the current matches.") }
    guard let box = matches[index].preciseBox, let bounds = pixels(box, size: size) else {
      throw error("text_bounds_unavailable", "Vision could not isolate the requested substring. No annotation was added.")
    }
    // Pad the detected glyphs slightly for ink outside Vision's box and keep edges inside the image.
    let enclosing = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
      .insetBy(dx: -2, dy: -2).intersection(CGRect(origin: .zero, size: size))
    let rect = RectValue(x: enclosing.minX, y: enclosing.minY, width: enclosing.width, height: enclosing.height)
    let color: String
    switch target.kind {
    case .redact: color = "#000000"
    case .highlight: color = "#FFD60A"
    default: color = "#FF3B30"
    }
    return CaptureAnnotation(id: target.id, kind: target.kind, rect: rect, color: color)
  }
}
