import AppKit
import ImageIO
import UniformTypeIdentifiers

enum HistoryKind: String, Codable, CaseIterable, Sendable {
  case screenshot, scroll, ocr

  var title: String {
    switch self {
    case .screenshot: "截图"
    case .scroll: "长截图"
    case .ocr: "文字识别"
    }
  }
}

enum HistoryPersistencePolicy {
  /// Temporary product policy: OCR results stay ephemeral even when screenshot history is enabled.
  /// Keep the OCR archive schema and implementation intact so the feature can be restored later
  /// without migrating existing history data or coupling OCR recognition to persistence again.
  static let storesOCRHistory = false
}

struct HistoryMetadata: Codable, Equatable, Sendable {
  var kind: HistoryKind = .screenshot
  var ocrText: String?
  var createdAt = Date()
}

struct HistoryEntry: Identifiable, Equatable, Sendable {
  let id: String
  let date: Date
  let url: URL
  let kind: HistoryKind
  let ocrText: String?
}

enum HistoryQuery {
  static func filter(_ entries: [HistoryEntry], kind: HistoryKind?, text: String) -> [HistoryEntry] {
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return entries.filter { entry in
      (kind == nil || entry.kind == kind)
        && (query.isEmpty || entry.ocrText?.localizedCaseInsensitiveContains(query) == true)
    }
  }
}

enum HistoryDelivery {
  /// The original persistent PNG URL is used for drag/copy; previews are never exported.
  static func originalFileURL(for entry: HistoryEntry) -> URL { entry.url }
}

actor HistoryArchive {
  let directory: URL
  init(directory: URL) { self.directory = directory }
  private func metadataURL(forPNG url: URL) -> URL {
    url.deletingPathExtension().appendingPathExtension("json")
  }
  func entries() -> [HistoryEntry] {
    ((try? FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey, .isSymbolicLinkKey])) ?? [])
      .filter {
        let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
          && $0.pathExtension == "png"
          && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil
      }
      .map { url in
        let metadata = try? JSONDecoder().decode(
          HistoryMetadata.self, from: Data(contentsOf: metadataURL(forPNG: url)))
        return HistoryEntry(
          id: url.lastPathComponent,
          date: metadata?.createdAt
            ?? (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast,
          url: url, kind: metadata?.kind ?? .screenshot, ocrText: metadata?.ocrText)
      }
      .sorted { $0.date > $1.date }
  }
  @discardableResult
  func save(
    _ image: CGImage, limit: Int, retentionDays: Int = 0,
    kind: HistoryKind = .screenshot, ocrText: String? = nil, id: String = UUID().uuidString
  ) throws -> HistoryEntry {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let data = NSMutableData()
    guard
      let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    let url = directory.appendingPathComponent(id).appendingPathExtension("png")
    try (data as Data).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    let metadata = HistoryMetadata(kind: kind, ocrText: ocrText, createdAt: Date())
    try JSONEncoder().encode(metadata).write(to: metadataURL(forPNG: url), options: .atomic)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: metadataURL(forPNG: url).path)
    try trim(limit: limit, retentionDays: retentionDays)
    return HistoryEntry(id: url.lastPathComponent, date: metadata.createdAt, url: url, kind: kind, ocrText: ocrText)
  }
  func trim(limit: Int, retentionDays: Int = 0, now: Date = Date()) throws {
    let ordered = entries()
    let cutoff = retentionDays > 0
      ? Calendar.current.date(byAdding: .day, value: -retentionDays, to: now) : nil
    for (index, entry) in ordered.enumerated()
    where index >= max(1, limit) || cutoff.map({ entry.date < $0 }) == true {
      try removeEntry(entry)
    }
  }
  func updateOCRText(id: String, text: String) throws {
    guard let entry = entries().first(where: { $0.id == id }) else { return }
    let metadata = HistoryMetadata(kind: .ocr, ocrText: text, createdAt: entry.date)
    try JSONEncoder().encode(metadata).write(to: metadataURL(forPNG: entry.url), options: .atomic)
  }
  func remove(_ id: String) throws {
    guard let entry = entries().first(where: { $0.id == id }) else { return }
    try removeEntry(entry)
  }
  func clear() throws {
    for entry in entries() { try removeEntry(entry) }
  }

  private func removeEntry(_ entry: HistoryEntry) throws {
    try FileManager.default.removeItem(at: entry.url)
    try? FileManager.default.removeItem(at: metadataURL(forPNG: entry.url))
    try? FileManager.default.removeItem(
      at: entry.url.deletingPathExtension().appendingPathExtension("screenpin"))
  }

  func image(id: String, maximumPixelSize: Int? = nil) throws -> CGImage {
    try Task.checkCancellation()
    guard let entry = entries().first(where: { $0.id == id }),
      let source = CGImageSourceCreateWithURL(
        entry.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { throw CocoaError(.fileReadCorruptFile) }
    let image: CGImage?
    if let maximumPixelSize {
      image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixelSize),
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    } else {
      image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
    try Task.checkCancellation()
    guard let image else { throw CocoaError(.fileReadCorruptFile) }
    return image
  }

  /// Copy the original PNG bytes, never the downsampled preview.
  func originalPNG(id: String) throws -> Data {
    try Task.checkCancellation()
    guard let entry = entries().first(where: { $0.id == id }) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let data = try Data(contentsOf: entry.url)
    try Task.checkCancellation()
    return data
  }
}

/// Opt-in only. No screenshots touch disk until enabled by the user.
@MainActor
final class HistoryStore {
  static let shared = HistoryStore()
  private let defaults: UserDefaults
  let archive: HistoryArchive
  private var pending: Task<Void, Never>?
  var onChange: (() -> Void)?
  var enabled: Bool {
    get { defaults.bool(forKey: "history.enabled") }
    set {
      defaults.set(newValue, forKey: "history.enabled")
      onChange?()
    }
  }
  var limit: Int {
    get {
      let value = defaults.integer(forKey: "history.limit")
      return value > 0 ? min(value, 200) : 30
    }
    set {
      defaults.set(max(1, min(newValue, 200)), forKey: "history.limit")
      enqueue { [archive, limit, retentionDays] in
        try await archive.trim(limit: limit, retentionDays: retentionDays)
      }
    }
  }
  /// Zero keeps entries indefinitely (still bounded by `limit`).
  var retentionDays: Int {
    get {
      let value = defaults.object(forKey: "history.retentionDays") as? Int ?? 30
      return [0, 7, 30, 90].contains(value) ? value : 30
    }
    set {
      let value = [0, 7, 30, 90].contains(newValue) ? newValue : 30
      defaults.set(value, forKey: "history.retentionDays")
      enqueue { [archive, limit] in try await archive.trim(limit: limit, retentionDays: value) }
    }
  }
  init(defaults: UserDefaults = .standard, directory: URL? = nil) {
    self.defaults = defaults
    archive = HistoryArchive(
      directory: directory
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenPin/History", isDirectory: true))
  }
  @discardableResult
  func record(image: CGImage, kind: HistoryKind = .screenshot, ocrText: String? = nil) -> String? {
    guard enabled else { return nil }
    // Enforce the OCR-history product policy at the storage boundary so every OCR entry point is
    // covered. Recognition and clipboard delivery continue normally because they do not depend on
    // a history identifier.
    guard kind != .ocr || HistoryPersistencePolicy.storesOCRHistory else { return nil }
    let id = UUID().uuidString
    let entryID = id + ".png"
    enqueue { [archive, limit, retentionDays] in
      try await archive.save(
        image, limit: limit, retentionDays: retentionDays, kind: kind, ocrText: ocrText, id: id)
    }
    return entryID
  }
  func updateOCRText(_ text: String, for id: String?) {
    // Do not attach recognized text to an existing screenshot while OCR history is disabled.
    guard HistoryPersistencePolicy.storesOCRHistory, let id else { return }
    enqueue { [archive] in try await archive.updateOCRText(id: id, text: text) }
  }
  func remove(_ id: String) { enqueue { [archive] in try await archive.remove(id) } }
  func clear() { enqueue { [archive] in try await archive.clear() } }
  func flush() async { await pending?.value }
  private func enqueue(_ operation: @escaping @Sendable () async throws -> Void) {
    let previous = pending
    pending = Task { [weak self] in
      await previous?.value
      do { try await operation() } catch { Feedback.show("本地历史操作失败：\(error.localizedDescription)") }
      self?.onChange?()
    }
  }
}
