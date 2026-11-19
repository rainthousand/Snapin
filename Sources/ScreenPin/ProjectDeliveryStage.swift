import Foundation
import Darwin

/// A project save is prepared beside the selected destination, never in the destination.
/// Encoding/writing happens off the main actor; cancellation is checked again immediately
/// before the final atomic rename, just like flattened PNG delivery.
struct ProjectDeliveryStage: Sendable {
  let directory: URL
  let package: URL

  static func prepare(_ document: ScreenPinProjectPackage, for destination: URL) async throws -> Self {
    try await ImageDelivery.prepareValue({ try Self.stage(document, for: destination) },
      discardOnCancellation: { $0.discard() })
  }

  static func stage(_ document: ScreenPinProjectPackage, for destination: URL) throws -> Self {
    let directory = destination.deletingLastPathComponent()
      .appendingPathComponent(".snapin-project-\(UUID().uuidString)", isDirectory: true)
    guard mkdir(directory.path, 0o700) == 0 else { throw posixError() }
    let staged = Self(directory: directory,
      package: directory.appendingPathComponent("document.screenpin", isDirectory: true))
    do {
      try ScreenPinProjectArchive.write(document, to: staged.package)
      guard chmod(staged.package.path, 0o700) == 0 else { throw posixError() }
      for name in [ScreenPinProjectArchive.manifestName, ScreenPinProjectArchive.imageName] {
        guard chmod(staged.package.appendingPathComponent(name).path, 0o600) == 0 else {
          throw posixError()
        }
      }
      return staged
    } catch { staged.discard(); throw error }
  }

  @MainActor func commit(to destination: URL, authorize: () throws -> Void) throws {
    try authorize()
    var existing = stat()
    if lstat(destination.path, &existing) == 0 {
      // Only replace an actual project package approved in the save dialog. Never replace
      // a symlink or delete an arbitrary folder merely because its suffix is .screenpin.
      guard existing.st_mode & S_IFMT == S_IFDIR, Self.hasOnlyProjectFiles(destination) else {
        throw CocoaError(.fileWriteFileExists)
      }
      guard renameatx_np(AT_FDCWD, package.path, AT_FDCWD, destination.path,
        UInt32(RENAME_SWAP)) == 0 else { throw Self.posixError() }
    } else {
      guard errno == ENOENT else { throw Self.posixError() }
      // Do not overwrite a target that appeared after the existence check.
      guard renameatx_np(AT_FDCWD, package.path, AT_FDCWD, destination.path,
        UInt32(RENAME_EXCL)) == 0 else { throw Self.posixError() }
    }
  }

  func discard() {
    // No recursive deletion: these are the two known files in our private staging package
    // (or the previous valid package after a successful swap). Unknown content is untouched.
    for name in [ScreenPinProjectArchive.manifestName, ScreenPinProjectArchive.imageName] {
      _ = unlink(package.appendingPathComponent(name).path)
    }
    _ = rmdir(package.path)
    _ = rmdir(directory.path)
  }

  private static func hasOnlyProjectFiles(_ url: URL) -> Bool {
    let names = Set([ScreenPinProjectArchive.manifestName, ScreenPinProjectArchive.imageName])
    guard let children = try? FileManager.default.contentsOfDirectory(atPath: url.path),
      Set(children) == names else { return false }
    return names.allSatisfy { name in
      var info = stat()
      return lstat(url.appendingPathComponent(name).path, &info) == 0
        && info.st_mode & S_IFMT == S_IFREG
    }
  }

  private static func posixError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
  }
}
