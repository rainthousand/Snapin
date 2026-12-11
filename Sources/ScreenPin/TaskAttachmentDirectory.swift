import Darwin
import Foundation
import SnapinAgentProtocol

/// Keep the identity as well as the path. If a chosen folder is moved or replaced, ask the
/// user to select it again rather than writing into a different folder at the same location.
struct TaskAttachmentDirectory: Sendable, Equatable {
  let url: URL
  private let device: dev_t
  private let inode: ino_t

  init(selecting url: URL) throws {
    guard url.isFileURL, url.path.hasPrefix("/") else { throw Self.unavailable }
    self.url = url.resolvingSymlinksInPath().standardizedFileURL
    let fd = try SecureDirectoryDescriptor.openDirectory(self.url)
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw Self.unavailable }
    self.device = info.st_dev
    self.inode = info.st_ino
  }

  init?(stored: [String: String]) {
    guard let path = stored["path"], path.hasPrefix("/"), !path.utf8.contains(0),
      let device = stored["device"].flatMap(dev_t.init),
      let inode = stored["inode"].flatMap(ino_t.init) else { return nil }
    self.url = URL(fileURLWithPath: path, isDirectory: true)
    self.device = device
    self.inode = inode
  }

  var stored: [String: String] {
    ["path": url.path, "device": String(device), "inode": String(inode)]
  }

  fileprivate func openVerified() throws -> Int32 {
    guard let fd = try? SecureDirectoryDescriptor.openDirectory(url) else { throw Self.unavailable }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
      close(fd)
      throw Self.unavailable
    }
    return fd
  }

  fileprivate static var unavailable: AgentError {
    AgentError(code: .unavailable, message: "The task attachments folder is unavailable or has changed. Choose a folder in Snapin Settings.")
  }
}

/// Writes into a private sibling staging directory. Both staging and destination stay anchored
/// to open directory descriptors. Publishing is one exclusive rename, never a partial PNG.
final class StagedTaskAttachment: Sendable {
  private let selected: TaskAttachmentDirectory
  private let directory: Int32
  private let staging: Int32
  private let stagingName: String

  init(data: Data, directory selected: TaskAttachmentDirectory) throws {
    let fd = try selected.openVerified()
    let temporary = ".snapin-attachment-" + UUID().uuidString
    guard mkdirat(fd, temporary, 0o700) == 0 else {
      close(fd)
      throw Self.writeFailure
    }
    let staging = openat(fd, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard staging >= 0 else {
      unlinkat(fd, temporary, AT_REMOVEDIR)
      close(fd)
      throw Self.writeFailure
    }
    self.selected = selected
    self.directory = fd
    self.staging = staging
    self.stagingName = temporary
    let file = openat(staging, "image", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard file >= 0 else { throw Self.writeFailure }
    defer { close(file) }
    try data.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress, !buffer.isEmpty else { throw Self.writeFailure }
      var offset = 0
      while offset < buffer.count {
        try Task.checkCancellation()
        let count = Darwin.write(file, base.advanced(by: offset), buffer.count - offset)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw Self.writeFailure }
        offset += count
      }
    }
    guard fsync(file) == 0 else { throw Self.writeFailure }
  }

  deinit {
    unlinkat(staging, "image", 0)
    unlinkat(directory, stagingName, AT_REMOVEDIR)
    close(staging)
    close(directory)
  }

  func publish(filename: String?) throws -> URL {
    let name = filename ?? "Snapin-" + UUID().uuidString
    guard DeliverCaptureRequest.validAttachmentFilename(name) else {
      throw AgentError(code: .invalidRequest, message: "Invalid PNG attachment name.")
    }
    let current = try selected.openVerified()
    defer { close(current) }
    let stem = name.lowercased().hasSuffix(".png") ? String(name.dropLast(4)) : name
    let preferred = stem + ".png"
    if renameatx_np(staging, "image", current, preferred, UInt32(RENAME_EXCL)) == 0 {
      return selected.url.appendingPathComponent(preferred)
    }
    guard errno == EEXIST else { throw Self.writeFailure }
    let alternate = stem + "-" + UUID().uuidString + ".png"
    guard renameatx_np(staging, "image", current, alternate, UInt32(RENAME_EXCL)) == 0 else {
      throw Self.writeFailure
    }
    return selected.url.appendingPathComponent(alternate)
  }

  private static var writeFailure: AgentError {
    AgentError(code: .unavailable, message: "Could not write the PNG attachment. Check free space and folder permissions.")
  }
}
