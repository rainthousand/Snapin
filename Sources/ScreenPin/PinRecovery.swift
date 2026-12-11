import AppKit
import Foundation
import ImageIO

/// Opt-in only: when enabled, pinned pixels are stored unencrypted in Application Support.
/// Encoding and filesystem work always run on a dedicated utility queue.
@MainActor
final class PinRecovery {
  struct Input: @unchecked Sendable {
    let id: UUID
    let image: CGImage
    let logicalSize: CGSize
    let frame: CGRect
    let alpha: CGFloat
    let floating: Bool
    let allSpaces: Bool
    let groupID: UUID?
  }
  struct Restored: Sendable {
    let image: NSImage
    let frame: CGRect
    let alpha: CGFloat
    let floating: Bool
    let allSpaces: Bool
    let groupID: UUID?
  }
  private struct RestoredPayload: Sendable {
    let image: CGImage
    let logicalSize: CGSize
    let frame: CGRect
    let alpha: CGFloat
    let floating: Bool
    let allSpaces: Bool
    let groupID: UUID?
  }
  private struct Record: Codable, Sendable {
    let id: UUID
    let logicalSize: CGSize?
    let frame: [Double]
    let alpha: Double
    let floating: Bool
    let allSpaces: Bool
    let groupID: UUID?
  }

  static let shared = PinRecovery()
  // Detached debounce jobs may overlap once encoding begins. Serialize disk transactions so
  // an old save cannot delete a newer save's files, or recreate recovery after it is disabled.
  nonisolated private static let storageLock = NSLock()
  private let defaults: UserDefaults
  private let root: URL
  private var pending: Task<Void, Never>?

  init(defaults: UserDefaults = .standard, root: URL? = nil) {
    self.defaults = defaults
    self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory,
      in: .userDomainMask)[0].appendingPathComponent("ScreenPin/PinRecovery", isDirectory: true)
  }
  var isEnabled: Bool {
    get { defaults.bool(forKey: "pinImageRecoveryEnabled") }
    set { defaults.set(newValue, forKey: "pinImageRecoveryEnabled") }
  }
  func save(_ inputs: [Input]) {
    let previous = pending
    previous?.cancel()
    let root = root
    pending = Task.detached(priority: .utility) {
      // Await the previous operation even when it was cancelled: cancellation is cooperative.
      // In particular a disable/delete must finish before a subsequent re-enable/save starts.
      await previous?.value
      try? await Task.sleep(for: .milliseconds(450))
      guard !Task.isCancelled else { return }
      Self.write(inputs, to: root)
    }
  }
  func removeAll() {
    let previous = pending
    previous?.cancel()
    let root = root
    pending = Task.detached(priority: .utility) {
      await previous?.value
      // Deletion is never skipped on cancellation: it is an ordered privacy operation.
      Self.removeStorage(at: root)
    }
  }
  func restore(_ completion: @escaping @MainActor ([Restored]) -> Void) {
    let root = root
    let previous = pending
    Task.detached(priority: .utility) {
      await previous?.value
      let payloads = Self.read(from: root)
      await MainActor.run {
        completion(payloads.map { payload in
          // Pixel decoding has already happened on the utility task. Creating the AppKit wrapper
          // here is cheap and keeps NSImage confined to the main actor.
          let image = NSImage(cgImage: payload.image, size: payload.logicalSize)
          return Restored(image: image, frame: payload.frame, alpha: payload.alpha,
            floating: payload.floating, allSpaces: payload.allSpaces, groupID: payload.groupID)
        })
      }
    }
  }

  nonisolated static func write(_ inputs: [Input], to root: URL) {
    storageLock.lock()
    defer { storageLock.unlock() }
    guard !Task.isCancelled else { return }
    do {
      let fileManager = FileManager.default
      try fileManager.createDirectory(at: root, withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: 0o700)])
      // createDirectory does not update an existing directory. Re-apply the private mode on every
      // save so a restored or manually copied recovery folder cannot retain broader permissions.
      try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o700)],
        ofItemAtPath: root.path)
      var records: [Record] = []
      for input in inputs {
        guard !Task.isCancelled else { return }
        guard let data = try? ImageEncoding.png(input.image) else { continue }
        let imageURL = root.appendingPathComponent("\(input.id.uuidString).png")
        try data.write(to: imageURL, options: .atomic)
        // Atomic writes replace the destination inode, so permissions must be applied after every
        // write rather than only when the file is first created.
        try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
          ofItemAtPath: imageURL.path)
        records.append(Record(id: input.id, logicalSize: input.logicalSize,
          frame: [input.frame.minX, input.frame.minY, input.frame.width, input.frame.height],
          alpha: input.alpha, floating: input.floating, allSpaces: input.allSpaces,
          groupID: input.groupID))
      }
      guard !Task.isCancelled else { return }
      let manifestURL = root.appendingPathComponent("pins.json")
      try JSONEncoder().encode(records).write(to: manifestURL, options: .atomic)
      try fileManager.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
        ofItemAtPath: manifestURL.path)
      let active = Set(records.map { "\($0.id.uuidString).png" })
      for url in try fileManager.contentsOfDirectory(at: root,
        includingPropertiesForKeys: nil) where url.pathExtension == "png" && !active.contains(url.lastPathComponent) {
        try? fileManager.removeItem(at: url)
      }
    } catch { /* Recovery is best effort and must never interrupt pin interaction. */ }
  }

  nonisolated private static func read(from root: URL) -> [RestoredPayload] {
    storageLock.lock()
    defer { storageLock.unlock() }
    guard let data = try? Data(contentsOf: root.appendingPathComponent("pins.json")),
      let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
    return records.compactMap { record in
      guard record.frame.count == 4,
        let imageData = try? Data(contentsOf: root.appendingPathComponent("\(record.id.uuidString).png")),
        let source = CGImageSourceCreateWithData(imageData as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, [
          kCGImageSourceShouldCache: true,
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
      else { return nil }
      // Old manifests only recorded pixel dimensions via the PNG. Preserve their original
      // interpretation when no point size was saved, regardless of the current display scale.
      let logicalSize: CGSize
      if let size = record.logicalSize, size.width.isFinite, size.width > 0,
        size.height.isFinite, size.height > 0 {
        logicalSize = size
      } else {
        logicalSize = CGSize(width: image.width, height: image.height)
      }
      return RestoredPayload(image: image, logicalSize: logicalSize,
        frame: CGRect(x: record.frame[0], y: record.frame[1], width: record.frame[2], height: record.frame[3]),
        alpha: record.alpha, floating: record.floating, allSpaces: record.allSpaces,
        groupID: record.groupID)
    }
  }

  nonisolated private static func removeStorage(at root: URL) {
    storageLock.lock()
    defer { storageLock.unlock() }
    try? FileManager.default.removeItem(at: root)
  }
}
