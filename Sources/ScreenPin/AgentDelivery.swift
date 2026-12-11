import AppKit
import ImageIO
import SnapinAgentProtocol
import UniformTypeIdentifiers
import Darwin

/// Explicit agent-to-human handoff. Merely capturing or editing never invokes this service.
/// Only `edit` receives original pixels; every external output receives a flattened snapshot.
@MainActor
final class AgentDelivery {
  private let onPin: (CGImage) -> Void
  private let authorize: () -> Bool
  private let isEditorOpen: () -> Bool
  private let attachmentDirectory: () -> TaskAttachmentDirectory?
  private var isDelivering = false

  init(onPin: @escaping (CGImage) -> Void = { image in
    let size = CGSize(width: image.width, height: image.height)
    Pin.show(NSImage(cgImage: image, size: size), size: size)
  }, authorize: @escaping () -> Bool = { AppPreferences.shared.agentCaptureEnabled },
     isEditorOpen: @escaping () -> Bool = { HistoryEditor.shared.isOpen },
     attachmentDirectory: @escaping () -> TaskAttachmentDirectory? = { AppPreferences.shared.taskAttachmentDirectory }) {
    self.onPin = onPin; self.authorize = authorize; self.isEditorOpen = isEditorOpen
    self.attachmentDirectory = attachmentDirectory
  }

  func deliver(_ request: DeliverCaptureRequest, snapshot: AgentEditResult) async throws -> DeliveryResult {
    try request.validate()
    try Task.checkCancellation()
    let accessEpoch = AppPreferences.agentAccessEpoch
    func checkAuthorization() throws {
      try Task.checkCancellation()
      guard authorize(), accessEpoch == AppPreferences.agentAccessEpoch,
        AgentEditAccess.epoch == nil || AgentEditAccess.epoch == AppPreferences.agentAccessEpoch else {
        throw AgentError(code: .consentRequired, message: "Agent access changed. Delivery was cancelled.")
      }
    }
    try checkAuthorization()
    guard !isDelivering else {
      throw AgentError(code: .invalidRequest, message: "Another delivery is in progress. Finish its save dialog first.")
    }
    guard request.captureID == snapshot.artifact.captureID,
      request.expectedRevision == nil || request.expectedRevision == snapshot.artifact.revision else {
      throw AgentError(code: .invalidRequest, message: "Capture identity or revision changed.")
    }
    isDelivering = true
    defer { isDelivering = false }
    var result = DeliveryResult(action: request.action, status: .completed, captureID: request.captureID)
    do {
    switch request.action {
    case .edit:
      guard !isEditorOpen() else {
        throw AgentError(code: .busy, message: "An editor is already open. Finish or close it before handing off another capture.")
      }
      let manifest = try Self.manifest(for: snapshot)
      // Human editing deliberately retains original pixels and undoable redactions. The
      // title makes that distinction visible; copy/export remain flattened in Overlay.
      let hasRedactions = snapshot.artifact.annotations?.contains { $0.kind == .redact } ?? false
      HistoryEditor.shared.show(image: snapshot.image, manifest: manifest,
        title: hasRedactions ? "Snapin · 继续编辑（遮盖可撤销）" : "Snapin · 继续编辑")
    case .copy:
      let data = try await ImageDelivery.prepare {
        try ImageWorkbenchProcessor.encodeClipboardImage(snapshot.image)
      }
      try checkAuthorization()
      guard ImageClipboard.commitPreparedTIFF(data) else {
        throw AgentError(code: .internalError, message: "Could not write image to clipboard.")
      }
    case .pin:
      onPin(snapshot.image)
    case .attachment:
      guard let directory = attachmentDirectory() else {
        throw AgentError(code: .consentRequired,
          message: "Choose a task attachments folder in Snapin Settings (任务附件) before saving attachments.",
          details: ["reason": .string("attachment_folder_not_configured")])
      }
      let staged = try await ImageDelivery.prepareValue {
        let data = try ImageEncoding.png(snapshot.image)
        try Task.checkCancellation()
        return try StagedTaskAttachment(data: data, directory: directory)
      }
      try checkAuthorization()
      guard attachmentDirectory() == directory else {
        throw AgentError(code: .consentRequired, message: "Task attachments folder selection changed. Nothing was saved.")
      }
      result.path = try staged.publish(filename: request.filename).path
    case .export:
      let panel = NSSavePanel()
      panel.allowedContentTypes = [.png]
      panel.nameFieldStringValue = "Snapin.png"
      panel.canCreateDirectories = true
      NSApp.activate(ignoringOtherApps: true)
      let response = await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          panel.begin { continuation.resume(returning: $0) }
        }
      } onCancel: {
        Task { @MainActor in panel.cancel(nil) }
      }
      guard response == .OK, let url = panel.url else {
        result.status = .cancelled
        return result
      }
      try checkAuthorization()
      let data = try await ImageDelivery.preparePNG(snapshot.image)
      try checkAuthorization()
      let staged = try await ImageDelivery.stage(data, for: url)
      defer { staged.discard() }
      // Commit is synchronous on MainActor: no opt-out/timeout task can interleave between
      // the last authorization check and the atomic rename into the user-selected target.
      try staged.commit(to: url, authorize: checkAuthorization)
      result.path = url.path
    }
    } catch ImageDeliveryError.busy {
      throw AgentError(code: .busy,
        message: "Image copy or export is still finishing. Retry after it completes.")
    } catch ImageDeliveryError.encodingFailed {
      throw AgentError(code: .internalError, message: "Could not encode delivered image.")
    }
    return result
  }

  /// Pure coordinate/style mapping, testable without opening an editor window.
  static func manifest(for snapshot: AgentEditResult) throws -> ScreenPinProjectManifest {
    let width = snapshot.image.width, height = snapshot.image.height
    let marks = try (snapshot.artifact.annotations ?? []).map { annotation -> MarkSnapshot in
      try annotation.validate(width: width, height: height)
      func point(_ p: PointValue) -> CGPoint { CGPoint(x: p.x, y: Double(height) - p.y) }
      let color = UInt32(annotation.color.dropFirst(), radix: 16) ?? 0xFF3B30
      let style = MarkStyle(color: NSColor(srgbRed: CGFloat((color >> 16) & 255) / 255,
        green: CGFloat((color >> 8) & 255) / 255, blue: CGFloat(color & 255) / 255, alpha: 1),
        lineWidth: annotation.lineWidth, fontSize: annotation.fontSize)
      let tool: Tool
      switch annotation.kind {
      case .rect: tool = .rect
      case .roundedRect: tool = .roundedRect
      case .ellipse: tool = .ellipse
      case .arrow: tool = .arrow
      case .line: tool = .line
      case .text: tool = .text
      case .highlight: tool = .highlightArea
      case .mosaic: tool = .mosaic
      case .blur: tool = .blur
      case .redact: tool = .redact
      case .number: tool = .number
      case .spotlight: tool = .spotlight
      }
      if let start = annotation.start, let end = annotation.end {
        return MarkSnapshot(Mark(tool: tool, a: point(start), b: point(end), style: style))
      }
      guard let rect = annotation.rect else {
        throw AgentError(code: .invalidRequest, message: "Missing annotation bounds.")
      }
      let a = CGPoint(x: rect.x, y: Double(height) - rect.y - rect.height)
      let b = CGPoint(x: rect.x + rect.width, y: Double(height) - rect.y)
      let anchor = tool == .number ? CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) : a
      return MarkSnapshot(Mark(tool: tool, a: anchor, b: b, text: annotation.text ?? "", style: style,
        points: tool == .text || tool == .number ? [a, b] : []))
    }
    return ScreenPinProjectManifest(canvasWidth: Double(width), canvasHeight: Double(height),
      selection: RectSnapshot(CGRect(x: 0, y: 0, width: width, height: height)), marks: marks)
  }

}

/// The final destination is never touched until explicit authorization is rechecked.
/// A private sibling directory gives both same-volume atomic rename and no temporary
/// plaintext permissions window. Existing destination permissions are preserved.
struct AgentDeliveryFile: Sendable {
  let directory: URL
  let file: URL

  static func stage(_ data: Data, for destination: URL) throws -> Self {
    let directory = destination.deletingLastPathComponent()
      .appendingPathComponent(".snapin-export-\(UUID().uuidString)", isDirectory: true)
    guard mkdir(directory.path, 0o700) == 0 else { throw posixError() }
    let staged = Self(directory: directory, file: directory.appendingPathComponent("image"))
    do {
      let descriptor = open(staged.file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard descriptor >= 0 else { throw posixError() }
      defer { close(descriptor) }
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw posixError() }
          offset += count
        }
      }
      return staged
    } catch { staged.discard(); throw error }
  }

  @MainActor func commit(to destination: URL, authorize: () throws -> Void) throws {
    try authorize()
    var info = stat()
    if lstat(destination.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
      // Respect an existing file's user-selected permissions, without modifying that
      // original file on cancellation/failure. The staging directory remains private.
      guard chmod(file.path, info.st_mode & 0o777) == 0 else { throw Self.posixError() }
    }
    guard rename(file.path, destination.path) == 0 else { throw Self.posixError() }
  }

  func discard() {
    // Only our exact generated file/directory; never recursively remove destination content.
    _ = unlink(file.path)
    _ = rmdir(directory.path)
  }

  private static func posixError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
  }
}
