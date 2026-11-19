import AppKit
import UniformTypeIdentifiers

/// Finder receives a native file promise. Chat apps can instead request PNG bytes or a
/// regular file URL from the same dragging item. All three representations share one encode.
final class PinDragPayload: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
  static let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("local.screenpin.pin-drag.noindex", isDirectory: true)
  private static let queue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "Snapin.PinDrag"
    queue.maxConcurrentOperationCount = 2
    queue.qualityOfService = .userInitiated
    return queue
  }()
  private let image: CGImage
  private let promisedName = "Snapin-\(UUID().uuidString.prefix(8)).png"
  private let directory: URL
  private let lock = NSLock()
  private var encoded: Data?
  private var artifact: AgentArtifact?

  init(image: CGImage, directory: URL = PinDragPayload.directory) {
    self.image = image
    self.directory = directory
  }

  func prepare() {
    Self.queue.addOperation { [weak self] in _ = try? self?.png() }
  }

  func png() throws -> Data {
    lock.lock(); defer { lock.unlock() }
    if let encoded { return encoded }
    let data = try ImageEncoding.png(image)
    encoded = data
    return data
  }

  func fileURL() throws -> URL {
    let bytes = try png()
    lock.lock(); defer { lock.unlock() }
    if let artifact { return artifact.url }
    let file = try Self.store(directory).storePNG(bytes)
    artifact = file
    return file.url
  }

  // Pasteboard owners can outlive the view/session. Leave a grace period after the
  // owner is released for receivers that open a handed-off URL asynchronously.
  deinit {
    guard let artifact else { return }
    let directory = directory
    Task.detached(priority: .utility) {
      try? await Task.sleep(for: .seconds(AgentArtifactStore.defaultTTL))
      guard FileManager.default.fileExists(atPath: artifact.url.path) else { return }
      try? Self.store(directory).remove(artifact.id)
    }
  }

  @MainActor func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
    promisedName
  }

  func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
    completionHandler: @escaping ((any Error)?) -> Void) {
    do {
      try png().write(to: url, options: [.withoutOverwriting])
      completionHandler(nil)
    } catch { completionHandler(error) }
  }

  @MainActor func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

  static func cleanAfterRelaunch() {
    Task.detached(priority: .background) {
      guard FileManager.default.fileExists(atPath: directory.path) else { return }
      _ = try? store(directory).cleanupExpired()
      try? await Task.sleep(for: .seconds(AgentArtifactStore.defaultTTL + 1))
      _ = try? store(directory).cleanupExpired()
    }
  }

  private static func store(_ directory: URL) throws -> AgentArtifactStore {
    try AgentArtifactStore(rootDirectory: directory, maximumEncodedBytes: Int(ImportedContentLimits.maximumFileBytes))
  }
}

final class PinDragProvider: NSFilePromiseProvider {
  init(payload: PinDragPayload) {
    super.init()
    fileType = UTType.png.identifier
    delegate = payload
    userInfo = payload // AppKit holds the delegate weakly.
  }

  override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
    super.writableTypes(for: pasteboard) + [.png, .fileURL]
  }

  override func writingOptions(forType type: NSPasteboard.PasteboardType,
    pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
    if type == .png || type == .fileURL { return .promised }
    return super.writingOptions(forType: type, pasteboard: pasteboard)
  }

  override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
    guard let payload = userInfo as? PinDragPayload else { return nil }
    switch type {
    case .png: return try? payload.png()
    case .fileURL: return try? payload.fileURL().absoluteString
    default: return super.pasteboardPropertyList(forType: type)
    }
  }
}
