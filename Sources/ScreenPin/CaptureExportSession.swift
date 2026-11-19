import AppKit
import UniformTypeIdentifiers

enum CaptureExportDocument: Sendable {
  case png(CGImage)
  case project(CGImage, ScreenPinProjectManifest)

  var suffix: String {
    switch self { case .png: return "png"; case .project: return "screenpin" }
  }
}

enum PreparedCaptureExport: Sendable {
  case png(AgentDeliveryFile)
  case project(ProjectDeliveryStage)

  @MainActor func commit(to url: URL, authorize: () throws -> Void) throws {
    switch self {
    case .png(let file): try file.commit(to: url, authorize: authorize)
    case .project(let file): try file.commit(to: url, authorize: authorize)
    }
  }
  func discard() {
    switch self { case .png(let file): file.discard(); case .project(let file): file.discard() }
  }
}

/// The editor remains owned by the capture controller until a save actually succeeds.
/// A cancelled dialog or failed encoder leaves its selection and undo history intact.
@MainActor
final class CaptureExportSession {
  typealias ChooseDestination = @MainActor (CaptureExportDocument) async -> URL?
  typealias Prepare = @Sendable (CaptureExportDocument, URL) async throws -> PreparedCaptureExport
  private let choose: ChooseDestination
  private let prepare: Prepare
  private var generation = UUID()
  private var task: Task<Void, Never>?
  private(set) var isPending = false
  var onActivityChanged: (Bool) -> Void = { _ in }

  init(choose: @escaping ChooseDestination = CaptureExportSession.chooseDestination,
    prepare: @escaping Prepare = CaptureExportSession.prepareDocument) {
    self.choose = choose; self.prepare = prepare
  }

  @discardableResult
  func begin(_ document: CaptureExportDocument, completed: @escaping () -> Void,
    failed: @escaping () -> Void) -> Bool {
    guard !isPending else { return false }
    let token = UUID()
    generation = token; isPending = true
    onActivityChanged(true)
    // Hiding capture surfaces can synchronously close or replace their owner. Do not
    // present its dialog, or overwrite a replacement task, after that cancellation.
    // This synchronous call may be a retry from a cancelled older task. Only
    // validate ownership here; the fresh task below owns its own cancellation.
    guard isPending, generation == token else { return true }
    let choose = choose, prepare = prepare
    task = Task { [weak self] in
      guard self?.isCurrent(token) == true else { return }
      let destination = await choose(document)
      guard let self, isCurrent(token) else { return }
      guard let destination else { settle(token); return }
      do {
        let staged = try await prepare(document, destination)
        defer { staged.discard() }
        try staged.commit(to: destination) {
          guard self.isCurrent(token) else { throw CancellationError() }
        }
        guard isCurrent(token) else { return }
        settle(token)
        completed()
      } catch is CancellationError {
        if isCurrent(token) { settle(token) }
      } catch {
        guard isCurrent(token) else { return }
        settle(token)
        failed()
      }
    }
    return true
  }

  func cancel() {
    guard isPending else { return }
    generation = UUID()
    task?.cancel(); task = nil; isPending = false
    onActivityChanged(false)
  }

  private func isCurrent(_ token: UUID) -> Bool {
    !Task.isCancelled && isPending && generation == token
  }
  private func settle(_ token: UUID) {
    guard generation == token else { return }
    task = nil; isPending = false
    onActivityChanged(false)
  }

  private static func chooseDestination(_ document: CaptureExportDocument) async -> URL? {
    guard !Task.isCancelled else { return nil }
    let panel = NSSavePanel()
    switch document {
    case .png: panel.allowedContentTypes = [.png]
    case .project(_, let manifest):
      panel.allowedContentTypes = [.package]
      if manifest.marks.contains(where: { $0.tool == .redact }) {
        panel.message = "现有标注和遮盖将合并到图片中。重新打开后可以继续添加标注。"
      }
    }
    panel.nameFieldStringValue = "Snapin-\(Int(Date().timeIntervalSince1970)).\(document.suffix)"
    NSApp.activate(ignoringOtherApps: true)
    let response = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        panel.begin { continuation.resume(returning: $0) }
        // A cancellation queued just before presentation must not strand a modal panel.
        if Task.isCancelled { panel.cancel(nil) }
      }
    } onCancel: { Task { @MainActor in panel.cancel(nil) } }
    return response == .OK && !Task.isCancelled ? panel.url : nil
  }

  private nonisolated static func prepareDocument(_ document: CaptureExportDocument,
    for destination: URL) async throws -> PreparedCaptureExport {
    switch document {
    case .png(let image):
      let data = try await ImageDelivery.preparePNG(image)
      return .png(try await ImageDelivery.stage(data, for: destination))
    case .project(let image, let manifest):
      let package = try await ImageDelivery.prepareValue {
        guard manifest.marks.contains(where: { $0.tool == .redact }) else {
          return ScreenPinProjectPackage(manifest: manifest, originalPNG: try ImageEncoding.png(image))
        }
        // Never serialize the source pixels or underlying text annotations into a shared
        // project with privacy covers. Render first, then persist only the visible crop.
        let snapshot = CaptureRenderSnapshot(source: image, project: manifest)
        guard let safe = snapshot.render() else { throw ImageDeliveryError.encodingFailed }
        let size = snapshot.selection.intersection(snapshot.bounds).size
        let flat = ScreenPinProjectManifest(canvasWidth: size.width, canvasHeight: size.height,
          selection: RectSnapshot(CGRect(origin: .zero, size: size)), marks: [])
        return ScreenPinProjectPackage(manifest: flat, originalPNG: try ImageEncoding.png(safe))
      }
      return .project(try await ProjectDeliveryStage.prepare(package, for: destination))
    }
  }
}
