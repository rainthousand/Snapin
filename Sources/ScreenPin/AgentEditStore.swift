import CoreGraphics
import Foundation
import SnapinAgentProtocol

struct AgentEditResult: Sendable {
  let image: CGImage
  let artifact: CaptureArtifact
}

/// Agent edits are intentionally ephemeral: no history, clipboard or disk side effects.
/// Actor isolation keeps rendering off MainActor and makes validation/render/commit atomic.
actor AgentEditStore {
  private struct Entry {
    let original: CGImage
    let source: CGImage?
    var artifact: CaptureArtifact
    var undo: [[CaptureAnnotation]] = []
    var redo: [[CaptureAnnotation]] = []
    // Flattened redactions no longer have editable geometry. Keep provenance separately
    // from undoable annotations so no descendant difference mask can expose silhouettes.
    var containsFlattenedRedaction = false
    let sequence: UInt64
    var bytes: Int {
      original.bytesPerRow * original.height
        + (source.map { $0.bytesPerRow * $0.height } ?? 0)
        + ((try? JSONEncoder().encode([artifact.annotations ?? []] + undo + redo).count) ?? 0)
    }
  }
  private var entries: [String: Entry] = [:]
  private var sequence: UInt64 = 0
  private let now: @Sendable () -> Date
  private let maximumBytes: Int
  private let ttl: TimeInterval
  init(maximumBytes: Int = 96 * 1024 * 1024, ttl: TimeInterval = 600,
       now: @escaping @Sendable () -> Date = { Date() }) {
    self.maximumBytes = maximumBytes; self.ttl = ttl; self.now = now
  }

  func clear() { entries.removeAll() }
  func cleanupExpired() { prune() }

  /// A timed-out request may finish cleanup after a newer request has already registered or
  /// edited a capture. Never clear unrelated entries, or erase a newer revision of the same ID.
  /// Full-cache removal belongs to explicit access revocation and application shutdown only.
  @discardableResult
  func discard(captureID: String, revision: Int?) -> Bool {
    guard let entry = entries[captureID], entry.artifact.revision == revision else { return false }
    entries.removeValue(forKey: captureID)
    return true
  }

  func register(image: CGImage, artifact: CaptureArtifact, sourceImage: CGImage? = nil) throws -> CaptureArtifact {
    try Task.checkCancellation()
    prune()
    // Reserve room for one render output and intermediate effect buffers as well as originals.
    let cost = image.bytesPerRow * image.height
    guard cost <= maximumBytes / 4, Double(image.width) * Double(image.height) <= 6_000_000,
      max(image.width, image.height) <= 16_384 else {
      throw AgentError(code: .limitExceeded, message: "Image is too large for editable capture memory. Request a smaller maximum_dimension.")
    }
    var metadata = artifact
    metadata.expiresAt = now().addingTimeInterval(ttl)
    metadata.image.base64Data = nil; metadata.image.localPreviewPath = nil
    metadata.image.resourceURI = nil; metadata.ocr = nil
    metadata.annotations = []; metadata.revision = 0
    // Retain true source pixels only if both rendering and retention budgets allow it.
    // Nil explicitly advertises that subsequent crops cannot recover extra detail.
    let source = sourceImage.flatMap { source -> CGImage? in
      let bytes = source.bytesPerRow * source.height
      return source.width >= image.width && source.height >= image.height
        && (source.width != image.width || source.height != image.height)
        && bytes <= maximumBytes / 4 && cost + bytes + 1_024 <= maximumBytes / 2 ? source : nil
    }
    metadata.sourcePixelSize = source.map { SizeValue(width: Double($0.width), height: Double($0.height)) }
    sequence &+= 1
    let entry = Entry(original: image, source: source, artifact: metadata, sequence: sequence)
    entries.removeValue(forKey: metadata.captureID)
    while entries.count >= 3 || totalBytes + entry.bytes > maximumBytes / 2 {
      guard let oldest = entries.min(by: { $0.value.sequence < $1.value.sequence })?.key else { break }
      entries.removeValue(forKey: oldest)
    }
    entries[metadata.captureID] = entry
    return metadata
  }

  func snapshot(captureID: String, expectedRevision: Int? = nil) throws -> AgentEditResult {
    let entry = try lookup(captureID, revision: expectedRevision)
    let rendered = try AgentEditRenderer.render(source: entry.original, annotations: entry.artifact.annotations ?? [])
    try Task.checkCancellation()
    guard entry.artifact.expiresAt > now() else { throw AgentError(code: .expired, message: "Capture expired during rendering.") }
    return AgentEditResult(image: rendered, artifact: entry.artifact)
  }

  /// Private in-process handoff only: includes the editable base and annotation model.
  /// Export and process paths must use snapshot/rendering instead of this method.
  func editableSnapshot(captureID: String, expectedRevision: Int? = nil) throws -> AgentEditResult {
    let entry = try lookup(captureID, revision: expectedRevision)
    return AgentEditResult(image: entry.original, artifact: entry.artifact)
  }

  private func lookup(_ id: String, revision: Int? = nil) throws -> Entry {
    try Task.checkCancellation(); prune()
    guard let entry = entries[id] else {
      throw AgentError(code: .expired, message: "Capture expired or was evicted. Capture again.")
    }
    guard revision == nil || revision == entry.artifact.revision else {
      throw AgentError(code: .invalidRequest, message: "Capture revision changed.")
    }
    return entry
  }

  func process(_ request: ProcessCaptureRequest) throws -> AgentEditResult {
    try request.validate()
    let inputs = try request.captureIDs.map { try lookup($0) }
    if request.action == .compare && inputs.contains(where: \.containsFlattenedRedaction) {
      throw AgentError(code: .unavailable,
        message: "Comparison is unavailable for derived images with flattened redactions. Compare the original editable captures instead.")
    }
    let containsFlattenedRedaction = inputs.contains {
      $0.containsFlattenedRedaction || ($0.artifact.annotations ?? []).contains { $0.kind == .redact }
    }
    let renderBytes = inputs.reduce(0) { $0 + $1.original.bytesPerRow * $1.original.height }
    // Reserve outputs plus normalization buffers before allocating any derived image.
    guard renderBytes <= maximumBytes / 6 else {
      throw AgentError(code: .limitExceeded, message: "Combined input images exceed processing memory budget. Capture smaller images.")
    }
    let output: CGImage
    var comparison: CaptureComparison?
    switch request.action {
    case .crop:
      let first = inputs[0]
      guard let rect = request.rect else { throw AgentError(code: .invalidRequest, message: "Crop rect required.") }
      let source = first.source ?? first.original
      let sx = Double(source.width) / Double(first.original.width)
      let sy = Double(source.height) / Double(first.original.height)
      // Render every existing annotation, particularly opaque redactions, before crop.
      let annotations = (first.artifact.annotations ?? []).map { annotation -> CaptureAnnotation in
        var a = annotation
        a.rect = a.rect.map { .init(x: $0.x * sx, y: $0.y * sy, width: $0.width * sx, height: $0.height * sy) }
        a.start = a.start.map { .init(x: $0.x * sx, y: $0.y * sy) }
        a.end = a.end.map { .init(x: $0.x * sx, y: $0.y * sy) }
        a.lineWidth *= min(sx, sy); a.fontSize *= min(sx, sy)
        return a
      }
      try AgentImageComposition.validate(rect, width: first.original.width, height: first.original.height)
      let rendered = try AgentEditRenderer.render(source: source, annotations: annotations)
      guard let cropped = rendered.cropping(to: CGRect(x: rect.x * sx, y: rect.y * sy,
        width: rect.width * sx, height: rect.height * sy).integral) else {
        throw AgentError(code: .invalidRequest, message: "Could not crop image.")
      }
      // CGImage crops can retain the entire source provider; detach to count real retained bytes.
      output = try AgentImageComposition.detached(cropped, maximumBytes: maximumBytes / 4)
    case .combine, .compare:
      let rendered = try inputs.map { try AgentEditRenderer.render(source: $0.original, annotations: $0.artifact.annotations ?? []) }
      if request.action == .combine {
        output = try AgentImageComposition.combine(rendered, horizontal: request.layout == .horizontal, gap: request.gap,
          maximumBytes: maximumBytes / 4)
      } else {
        // Difference masks must not encode glyph silhouettes behind a redaction in either
        // input. Exclude those regions from comparison and cover their union on output.
        let redactions = inputs.flatMap { $0.artifact.annotations ?? [] }.filter { $0.kind == .redact }
        let result = try AgentImageComposition.compare(rendered[0], rendered[1], threshold: request.threshold,
          ignoreRegions: request.ignoreRegions + redactions.compactMap(\.rect), maximumBytes: maximumBytes / 4)
        output = try AgentEditRenderer.render(source: result.0, annotations: redactions); comparison = result.1
      }
    }
    try Task.checkCancellation()
    var artifact = inputs[0].artifact
    artifact.captureID = UUID().uuidString; artifact.target = nil
    artifact.image.widthPixels = output.width; artifact.image.heightPixels = output.height
    artifact.image.scale = 1; artifact.image.sha256 = ""; artifact.image.byteLength = 0
    artifact.screenFramePoints = .init(x: 0, y: 0, width: Double(output.width), height: Double(output.height))
    artifact.comparison = comparison
    // A derivative never extends the lifetime of private source pixels.
    let expiry = inputs.map(\.artifact.expiresAt).min()!
    guard expiry > now() else { throw AgentError(code: .expired, message: "Source capture expired during processing.") }
    artifact = try register(image: output, artifact: artifact)
    artifact.expiresAt = expiry
    entries[artifact.captureID]?.artifact = artifact
    entries[artifact.captureID]?.containsFlattenedRedaction = containsFlattenedRedaction
    return AgentEditResult(image: output, artifact: artifact)
  }

  func edit(_ request: EditCaptureRequest) async throws -> AgentEditResult {
    try Task.checkCancellation()
    try request.validate()
    var expected = request.expectedRevision
    var operations = request.operations
    if let target = request.textTarget {
      let snap = try snapshot(captureID: request.captureID, expectedRevision: expected)
      let revision = snap.artifact.revision ?? 0
      let matches = try await AgentTextAnnotation.matches(in: snap.image, target: target)
      // The caller can opt out, the capture can expire, or another edit can arrive during OCR.
      // Revalidate before returning even candidate text, and before applying coordinates.
      _ = try lookup(request.captureID, revision: revision)
      let annotation = try AgentTextAnnotation.annotation(target, matches: matches,
        size: CGSize(width: snap.image.width, height: snap.image.height), revision: revision)
      operations = [CaptureEditOperation(action: .add, annotation: annotation)]
      expected = revision
    }
    var entry = try lookup(request.captureID, revision: expected)
    let previous = entry.artifact.annotations ?? []
    var annotations = previous
    switch request.action {
    case .apply, .annotateText:
      for operation in operations {
        switch operation.action {
        case .add, .update:
          guard let annotation = operation.annotation else {
            throw AgentError(code: .invalidRequest, message: "Annotation is required.")
          }
          try annotation.validate(width: entry.original.width, height: entry.original.height)
          let index = annotations.firstIndex { $0.id == annotation.id }
          if operation.action == .add {
            guard index == nil else { throw AgentError(code: .invalidRequest, message: "Annotation ID already exists.") }
            annotations.append(annotation)
          } else {
            guard let index else { throw AgentError(code: .invalidRequest, message: "Annotation ID does not exist.") }
            annotations[index] = annotation
          }
        case .delete:
          guard let id = operation.id, let index = annotations.firstIndex(where: { $0.id == id }) else {
            throw AgentError(code: .invalidRequest, message: "Annotation ID does not exist.")
          }
          annotations.remove(at: index)
        }
        guard annotations.count <= 200 else {
          throw AgentError(code: .limitExceeded, message: "At most 200 annotations are allowed.")
        }
      }
      entry.undo.append(previous); entry.undo = Array(entry.undo.suffix(20)); entry.redo = []
    case .undo:
      guard let last = entry.undo.popLast() else { throw AgentError(code: .invalidRequest, message: "Nothing to undo.") }
      entry.redo.append(previous); annotations = last
    case .redo:
      guard let last = entry.redo.popLast() else { throw AgentError(code: .invalidRequest, message: "Nothing to redo.") }
      entry.undo.append(previous); annotations = last
    }
    entry.artifact.annotations = annotations
    entry.artifact.revision = (entry.artifact.revision ?? 0) + 1
    guard annotations.reduce(0, { $0 + ($1.text?.utf8.count ?? 0) }) <= 32 * 1024 else {
      throw AgentError(code: .limitExceeded, message: "Total annotation text exceeds 32 KiB.")
    }
    let effects = annotations.filter { $0.kind == .blur || $0.kind == .mosaic }
    let effectPixels = effects.reduce(0.0) { sum, annotation in
      guard let rect = annotation.rect else { return sum }
      return sum + ceil(rect.width) * ceil(rect.height)
    }
    guard effects.count <= 16, effectPixels <= Double(entry.original.width * entry.original.height) * 4 else {
      throw AgentError(code: .limitExceeded, message: "Image effects exceed rendering budget (16 regions, 4 image areas).")
    }
    guard totalBytes - (entries[request.captureID]?.bytes ?? 0) + entry.bytes <= maximumBytes / 2 else {
      throw AgentError(code: .limitExceeded, message: "Editable capture memory limit reached.")
    }
    let rendered = try AgentEditRenderer.render(source: entry.original, annotations: annotations)
    try Task.checkCancellation()
    // No await between lookup and commit; clear/opt-out cannot resurrect an in-flight entry.
    entries[request.captureID] = entry
    return AgentEditResult(image: rendered, artifact: entry.artifact)
  }

  private var totalBytes: Int { entries.values.reduce(0) { $0 + $1.bytes } }
  private func prune() {
    let time = now()
    entries = entries.filter { $0.value.artifact.expiresAt > time }
  }
}
