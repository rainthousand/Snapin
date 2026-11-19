import Darwin
import Foundation

struct AgentArtifact: Equatable, Sendable {
  let id: UUID
  let url: URL
  let createdAt: Date
  let expiresAt: Date
  let encodedByteCount: Int
}

enum AgentArtifactStoreError: Error, Equatable, LocalizedError {
  case invalidConfiguration
  case encodedArtifactTooLarge(actual: Int, limit: Int)
  case artifactNotFound
  case invalidPairingToken
  case symbolicLinkNotAllowed
  case unexpectedFileType
  case itemAlreadyExists
  case storageFailure(operation: String, code: Int32)

  var errorDescription: String? {
    switch self {
    case .invalidConfiguration:
      "Agent artifact storage is misconfigured."
    case let .encodedArtifactTooLarge(actual, limit):
      "Encoded capture is too large (\(actual) bytes; limit \(limit) bytes)."
    case .artifactNotFound:
      "Agent capture is no longer available."
    case .invalidPairingToken:
      "Stored Agent pairing credentials are invalid."
    case .symbolicLinkNotAllowed:
      "Symbolic links are not allowed in Agent storage."
    case .unexpectedFileType:
      "Agent storage contains an unexpected file type."
    case .itemAlreadyExists:
      "An Agent storage item already exists."
    case let .storageFailure(operation, code):
      "Agent storage operation \(operation) failed (error \(code))."
    }
  }
}

/// Private, short-lived storage for images returned to local Agent clients.
///
/// File names are generated here. Request payloads must never be allowed to construct this type's
/// root URL or a file name.
struct AgentArtifactStore {
  static let defaultTTL: TimeInterval = 10 * 60
  static let defaultMaximumEncodedBytes = 12 * 1024 * 1024
  static let pairingTokenFileName = "pairing-token"

  let rootDirectory: URL
  let ttl: TimeInterval
  let maximumEncodedBytes: Int
  private let now: () -> Date

  var pairingTokenURL: URL {
    rootDirectory.appendingPathComponent(Self.pairingTokenFileName, isDirectory: false)
  }

  static func defaultRootDirectory(fileManager: FileManager = .default) throws -> URL {
    guard let applicationSupport = fileManager.urls(
      for: .applicationSupportDirectory, in: .userDomainMask).first
    else { throw AgentArtifactStoreError.invalidConfiguration }
    return applicationSupport
      .appendingPathComponent("Snapin", isDirectory: true)
      .appendingPathComponent("Agent", isDirectory: true)
  }

  /// The injectable root and clock are local construction dependencies, not Agent request fields.
  init(
    rootDirectory: URL? = nil,
    ttl: TimeInterval = AgentArtifactStore.defaultTTL,
    maximumEncodedBytes: Int = AgentArtifactStore.defaultMaximumEncodedBytes,
    now: @escaping () -> Date = Date.init
  ) throws {
    guard ttl > 0, ttl.isFinite, maximumEncodedBytes > 0 else {
      throw AgentArtifactStoreError.invalidConfiguration
    }
    let configuredRoot = try rootDirectory ?? Self.defaultRootDirectory()
    guard configuredRoot.isFileURL, configuredRoot.path.hasPrefix("/") else {
      throw AgentArtifactStoreError.invalidConfiguration
    }
    self.rootDirectory = configuredRoot.standardizedFileURL
    self.ttl = ttl
    self.maximumEncodedBytes = maximumEncodedBytes
    self.now = now
  }

  func prepare() throws {
    let descriptor = try openDirectory()
    close(descriptor)
  }

  /// Creates the credential exactly once. Concurrent creators converge on the same stored token.
  func loadOrCreatePairingToken() throws -> String {
    if let existing = try pairingToken() { return existing }
    let generated = try AgentPairingToken.generate()
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    do {
      try atomicCreate(Data(generated.utf8), named: Self.pairingTokenFileName,
        in: descriptor, maximumBytes: 128)
      return generated
    } catch AgentArtifactStoreError.itemAlreadyExists {
      guard let existing = try readPairingToken(in: descriptor) else {
        throw AgentArtifactStoreError.invalidPairingToken
      }
      return existing
    }
  }

  /// Reads the fixed credential path. Token contents are intentionally excluded from all errors.
  func pairingToken() throws -> String? {
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    return try readPairingToken(in: descriptor)
  }

  @discardableResult
  func storePNG(_ encodedPNG: Data) throws -> AgentArtifact {
    guard encodedPNG.count <= maximumEncodedBytes else {
      throw AgentArtifactStoreError.encodedArtifactTooLarge(
        actual: encodedPNG.count, limit: maximumEncodedBytes)
    }
    _ = try cleanupExpired()
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    for _ in 0..<4 {
      let id = UUID()
      let fileName = artifactFileName(for: id)
      do {
        try atomicCreate(encodedPNG, named: fileName, in: descriptor,
          maximumBytes: maximumEncodedBytes)
        let createdAt = now()
        return AgentArtifact(id: id, url: rootDirectory.appendingPathComponent(fileName),
          createdAt: createdAt, expiresAt: createdAt.addingTimeInterval(ttl),
          encodedByteCount: encodedPNG.count)
      } catch AgentArtifactStoreError.itemAlreadyExists {
        continue
      }
    }
    throw AgentArtifactStoreError.storageFailure(operation: "allocate", code: EEXIST)
  }

  func read(_ id: UUID) throws -> Data {
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    return try readRegularFile(named: artifactFileName(for: id), in: descriptor,
      maximumBytes: maximumEncodedBytes)
  }

  func remove(_ id: UUID) throws {
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    let fileName = artifactFileName(for: id)
    guard unlinkat(descriptor, fileName, 0) == 0 else {
      if errno == ENOENT { throw AgentArtifactStoreError.artifactNotFound }
      throw storageError("remove")
    }
    _ = fsync(descriptor)
  }

  /// Deletes only internally named captures whose modification time has passed the TTL.
  @discardableResult
  func cleanupExpired() throws -> Int {
    let descriptor = try openDirectory()
    defer { close(descriptor) }
    let names = try FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)
    let cutoff = now().timeIntervalSince1970 - ttl
    var removed = 0
    for name in names where artifactID(from: name) != nil {
      var information = stat()
      guard fstatat(descriptor, name, &information, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { continue }
        throw storageError("inspect")
      }
      let kind = information.st_mode & mode_t(S_IFMT)
      if kind == mode_t(S_IFLNK) {
        if unlinkat(descriptor, name, 0) == 0 { removed += 1 }
        continue
      }
      guard kind == mode_t(S_IFREG) else { continue }
      let modifiedAt = TimeInterval(information.st_mtimespec.tv_sec)
        + TimeInterval(information.st_mtimespec.tv_nsec) / 1_000_000_000
      guard modifiedAt <= cutoff else { continue }
      if unlinkat(descriptor, name, 0) == 0 {
        removed += 1
      } else if errno != ENOENT {
        throw storageError("cleanup")
      }
    }
    if removed > 0 { _ = fsync(descriptor) }
    return removed
  }

  func artifactURL(for id: UUID) -> URL {
    rootDirectory.appendingPathComponent(artifactFileName(for: id), isDirectory: false)
  }

  private func artifactFileName(for id: UUID) -> String {
    "capture-\(id.uuidString.lowercased()).png"
  }

  private func artifactID(from fileName: String) -> UUID? {
    let prefix = "capture-"
    let suffix = ".png"
    guard fileName.hasPrefix(prefix), fileName.hasSuffix(suffix) else { return nil }
    return UUID(uuidString: String(fileName.dropFirst(prefix.count).dropLast(suffix.count)))
  }

  private func openDirectory() throws -> Int32 {
    var existingInformation = stat()
    if lstat(rootDirectory.path, &existingInformation) == 0,
      existingInformation.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK)
    {
      throw AgentArtifactStoreError.symbolicLinkNotAllowed
    }
    do {
      try FileManager.default.createDirectory(at: rootDirectory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: NSNumber(value: 0o700)])
    } catch {
      throw AgentArtifactStoreError.storageFailure(operation: "create-directory", code: errno)
    }
    if lstat(rootDirectory.path, &existingInformation) != 0 {
      throw storageError("inspect-directory")
    }
    guard existingInformation.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK) else {
      throw AgentArtifactStoreError.symbolicLinkNotAllowed
    }
    let descriptor = open(rootDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
      if errno == ELOOP { throw AgentArtifactStoreError.symbolicLinkNotAllowed }
      throw storageError("open-directory")
    }
    var openedInformation = stat()
    guard fstat(descriptor, &openedInformation) == 0 else {
      let error = storageError("inspect-directory")
      close(descriptor)
      throw error
    }
    guard openedInformation.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
      close(descriptor)
      throw AgentArtifactStoreError.unexpectedFileType
    }
    guard fchmod(descriptor, mode_t(0o700)) == 0 else {
      let error = storageError("protect-directory")
      close(descriptor)
      throw error
    }
    return descriptor
  }

  private func readPairingToken(in directoryDescriptor: Int32) throws -> String? {
    do {
      let data = try readRegularFile(named: Self.pairingTokenFileName,
        in: directoryDescriptor, maximumBytes: 128)
      guard let token = String(data: data, encoding: .utf8), AgentPairingToken.isValid(token) else {
        throw AgentArtifactStoreError.invalidPairingToken
      }
      return token
    } catch AgentArtifactStoreError.artifactNotFound {
      return nil
    }
  }

  private func readRegularFile(
    named name: String, in directoryDescriptor: Int32, maximumBytes: Int
  ) throws -> Data {
    let descriptor = openat(directoryDescriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
      if errno == ENOENT { throw AgentArtifactStoreError.artifactNotFound }
      if errno == ELOOP { throw AgentArtifactStoreError.symbolicLinkNotAllowed }
      throw storageError("open-file")
    }
    defer { close(descriptor) }
    var information = stat()
    guard fstat(descriptor, &information) == 0 else { throw storageError("inspect-file") }
    guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
      throw AgentArtifactStoreError.unexpectedFileType
    }
    guard fchmod(descriptor, mode_t(0o600)) == 0 else {
      throw storageError("protect-file")
    }
    let size = information.st_size
    guard size >= 0, size <= off_t(maximumBytes) else {
      throw AgentArtifactStoreError.encodedArtifactTooLarge(
        actual: size > off_t(Int.max) ? Int.max : Int(size), limit: maximumBytes)
    }
    var data = Data()
    data.reserveCapacity(Int(size))
    var buffer = [UInt8](repeating: 0, count: min(64 * 1024, maximumBytes + 1))
    while true {
      let count = buffer.withUnsafeMutableBytes { bytes in
        Darwin.read(descriptor, bytes.baseAddress, bytes.count)
      }
      if count == 0 { break }
      if count < 0 {
        if errno == EINTR { continue }
        throw storageError("read-file")
      }
      guard data.count + count <= maximumBytes else {
        throw AgentArtifactStoreError.encodedArtifactTooLarge(
          actual: data.count + count, limit: maximumBytes)
      }
      data.append(buffer, count: count)
    }
    return data
  }

  private func atomicCreate(
    _ data: Data, named destinationName: String, in directoryDescriptor: Int32,
    maximumBytes: Int
  ) throws {
    guard data.count <= maximumBytes else {
      throw AgentArtifactStoreError.encodedArtifactTooLarge(
        actual: data.count, limit: maximumBytes)
    }
    let temporaryName = ".pending-\(UUID().uuidString.lowercased())"
    let descriptor = openat(directoryDescriptor, temporaryName,
      O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard descriptor >= 0 else { throw storageError("create-temporary-file") }
    var shouldRemoveTemporary = true
    defer {
      close(descriptor)
      if shouldRemoveTemporary { _ = unlinkat(directoryDescriptor, temporaryName, 0) }
    }
    guard fchmod(descriptor, mode_t(0o600)) == 0 else {
      throw storageError("protect-temporary-file")
    }
    try data.withUnsafeBytes { bytes in
      var written = 0
      while written < bytes.count {
        let count = Darwin.write(
          descriptor, bytes.baseAddress?.advanced(by: written), bytes.count - written)
        if count < 0 {
          if errno == EINTR { continue }
          throw storageError("write-file")
        }
        guard count > 0 else { throw storageError("write-file", code: EIO) }
        written += count
      }
    }
    guard fsync(descriptor) == 0 else { throw storageError("sync-file") }
    guard linkat(directoryDescriptor, temporaryName, directoryDescriptor, destinationName, 0) == 0
    else {
      if errno == EEXIST { throw AgentArtifactStoreError.itemAlreadyExists }
      if errno == ELOOP { throw AgentArtifactStoreError.symbolicLinkNotAllowed }
      throw storageError("publish-file")
    }
    guard unlinkat(directoryDescriptor, temporaryName, 0) == 0 else {
      throw storageError("remove-temporary-file")
    }
    shouldRemoveTemporary = false
    _ = fsync(directoryDescriptor)
  }

  private func storageError(_ operation: String, code: Int32 = errno) -> AgentArtifactStoreError {
    .storageFailure(operation: operation, code: code)
  }
}
