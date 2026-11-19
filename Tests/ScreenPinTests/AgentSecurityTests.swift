import Darwin
import Foundation
import XCTest
@testable import ScreenPin

final class AgentSecurityTests: XCTestCase {
  func testPeerValidatorAcceptsCurrentUserAndRejectsAnotherUser() throws {
    try AgentPeerValidator(credentials: StubCredentials(current: 501, peer: 501))
      .validate(socketDescriptor: 7)
    XCTAssertThrowsError(
      try AgentPeerValidator(credentials: StubCredentials(current: 501, peer: 502))
        .validate(socketDescriptor: 7)
    ) { error in
      XCTAssertEqual(error as? AgentPeerValidationError,
        .userMismatch(expected: 501, actual: 502))
    }
  }

  func testSystemPeerCredentialsValidateUnixSocketPair() throws {
    var descriptors: [Int32] = [-1, -1]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    defer { descriptors.forEach { if $0 >= 0 { close($0) } } }
    try AgentPeerValidator().validate(socketDescriptor: descriptors[0])
  }

  func testPairingTokensAreRandomURLSafeAndConstantTimeComparatorHasCorrectResult() throws {
    let first = try AgentPairingToken.generate()
    let second = try AgentPairingToken.generate()
    XCTAssertNotEqual(first, second)
    XCTAssertTrue(AgentPairingToken.isValid(first))
    XCTAssertFalse(first.contains("="))
    XCTAssertTrue(AgentPairingToken.securelyMatches(first, first))
    XCTAssertFalse(AgentPairingToken.securelyMatches(first, second))
    XCTAssertFalse(AgentPairingToken.securelyMatches(first, first + "x"))
  }

  func testPrivateDirectoryTokenAndCapturePermissionsAndFixedPaths() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try AgentArtifactStore(rootDirectory: root, maximumEncodedBytes: 32)

    let token = try store.loadOrCreatePairingToken()
    let artifact = try store.storePNG(Data([1, 2, 3, 4]))

    XCTAssertEqual(try permissions(of: root), 0o700)
    XCTAssertEqual(store.pairingTokenURL.lastPathComponent, "pairing-token")
    XCTAssertEqual(try permissions(of: store.pairingTokenURL), 0o600)
    XCTAssertEqual(try String(contentsOf: store.pairingTokenURL, encoding: .utf8), token)
    XCTAssertEqual(artifact.url.deletingLastPathComponent(), root.standardizedFileURL)
    XCTAssertEqual(try permissions(of: artifact.url), 0o600)
    XCTAssertEqual(try store.read(artifact.id), Data([1, 2, 3, 4]))
    XCTAssertFalse(artifact.url.lastPathComponent.contains(".."))
  }

  func testExistingLoosePermissionsAreRepaired() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
      attributes: [.posixPermissions: NSNumber(value: 0o777)])
    let store = try AgentArtifactStore(rootDirectory: root)
    try store.prepare()
    XCTAssertEqual(try permissions(of: root), 0o700)
  }

  func testPairingTokenIsStableAndAtomicWriteLeavesNoTemporaryFiles() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try AgentArtifactStore(rootDirectory: root)

    let first = try store.loadOrCreatePairingToken()
    let second = try store.loadOrCreatePairingToken()

    XCTAssertEqual(first, second)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(),
      ["pairing-token"])
  }

  func testEncodedCaptureLimitIsEnforcedBeforeWriting() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try AgentArtifactStore(rootDirectory: root, maximumEncodedBytes: 3)

    XCTAssertThrowsError(try store.storePNG(Data([1, 2, 3, 4]))) { error in
      XCTAssertEqual(error as? AgentArtifactStoreError,
        .encodedArtifactTooLarge(actual: 4, limit: 3))
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path),
      "Rejected bytes must not create the private store")
  }

  func testCleanupExpiresOnlyInternallyNamedCaptureFiles() throws {
    let root = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = MutableClock(Date(timeIntervalSince1970: 20_000))
    let store = try AgentArtifactStore(rootDirectory: root, ttl: 60,
      maximumEncodedBytes: 32, now: { clock.date })
    let expired = try store.storePNG(Data([1]))
    let current = try store.storePNG(Data([2]))
    let unrelated = root.appendingPathComponent("keep.txt")
    try Data([3]).write(to: unrelated)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 10_000)],
      ofItemAtPath: expired.url.path)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 20_000)],
      ofItemAtPath: current.url.path)

    let count = try store.cleanupExpired()

    XCTAssertEqual(count, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: expired.url.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: current.url.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
  }

  func testRootAndCredentialSymlinksAreNeverFollowed() throws {
    let container = temporaryRoot()
    defer { try? FileManager.default.removeItem(at: container) }
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    let realRoot = container.appendingPathComponent("real", isDirectory: true)
    let linkedRoot = container.appendingPathComponent("linked", isDirectory: true)
    try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: realRoot)
    let linkedStore = try AgentArtifactStore(rootDirectory: linkedRoot)
    XCTAssertThrowsError(try linkedStore.prepare()) { error in
      XCTAssertEqual(error as? AgentArtifactStoreError, .symbolicLinkNotAllowed)
    }

    let store = try AgentArtifactStore(rootDirectory: realRoot)
    try store.prepare()
    let outside = container.appendingPathComponent("outside")
    try Data("do-not-read".utf8).write(to: outside)
    let forgedArtifactID = UUID()
    let forgedArtifactURL = store.artifactURL(for: forgedArtifactID)
    try FileManager.default.createSymbolicLink(
      at: forgedArtifactURL, withDestinationURL: outside)
    XCTAssertThrowsError(try store.read(forgedArtifactID)) { error in
      XCTAssertEqual(error as? AgentArtifactStoreError, .symbolicLinkNotAllowed)
    }
    XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "do-not-read")
    try FileManager.default.removeItem(at: forgedArtifactURL)

    try FileManager.default.createSymbolicLink(
      at: store.pairingTokenURL, withDestinationURL: outside)
    XCTAssertThrowsError(try store.loadOrCreatePairingToken()) { error in
      XCTAssertEqual(error as? AgentArtifactStoreError, .symbolicLinkNotAllowed)
    }
    XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "do-not-read")
  }

  private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("AgentSecurityTests-\(UUID().uuidString)", isDirectory: true)
  }

  private func permissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
  }
}

private struct StubCredentials: AgentPeerCredentialProviding {
  let current: uid_t
  let peer: uid_t

  func currentUserID() -> uid_t { current }
  func peerUserID(forSocketDescriptor descriptor: Int32) throws -> uid_t { peer }
}

private final class MutableClock: @unchecked Sendable {
  var date: Date
  init(_ date: Date) { self.date = date }
}
