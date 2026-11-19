import AppKit
import XCTest
@testable import ScreenPin

final class ProjectDeliveryStageTests: XCTestCase {
  private func temporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnapinProjectDelivery-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return root
  }

  @MainActor private func document(_ label: String) throws -> ScreenPinProjectPackage {
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 32, height: 24), scale: 1))
    let mark = Mark(tool: .text, a: CGPoint(x: 2, y: 2), b: CGPoint(x: 2, y: 2), text: label)
    return ScreenPinProjectPackage(manifest: ScreenPinProjectManifest(
      canvasWidth: 32, canvasHeight: 24,
      selection: RectSnapshot(CGRect(x: 0, y: 0, width: 32, height: 24)),
      marks: [MarkSnapshot(mark)]), originalPNG: try ImageEncoding.png(image))
  }

  @MainActor func testStageIsPrivateAndDoesNotPublishBeforeCommit() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.screenpin")
    let original = try document("test")
    let staged = try await ProjectDeliveryStage.prepare(original, for: destination)
    defer { staged.discard() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    for directory in [staged.directory, staged.package] {
      let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
      XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }
    for name in [ScreenPinProjectArchive.manifestName, ScreenPinProjectArchive.imageName] {
      let attributes = try FileManager.default.attributesOfItem(
        atPath: staged.package.appendingPathComponent(name).path)
      XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
    try staged.commit(to: destination, authorize: {})
    XCTAssertEqual(try ScreenPinProjectArchive.read(from: destination), original)
    staged.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
  }

  @MainActor func testCancellationBeforeCommitPreservesExistingProject() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.screenpin")
    let original = try document("old")
    try ScreenPinProjectArchive.write(original, to: destination)
    let staged = try ProjectDeliveryStage.stage(document("new"), for: destination)
    defer { staged.discard() }
    XCTAssertThrowsError(try staged.commit(to: destination, authorize: { throw CancellationError() }))
    XCTAssertEqual(try ScreenPinProjectArchive.read(from: destination), original)
  }

  @MainActor func testReplacingApprovedProjectSwapsAtomicallyAndCleansOnlyStaging() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.screenpin")
    let old = try document("old"), new = try document("new")
    try ScreenPinProjectArchive.write(old, to: destination)
    let staged = try ProjectDeliveryStage.stage(new, for: destination)
    try staged.commit(to: destination, authorize: {})
    XCTAssertEqual(try ScreenPinProjectArchive.read(from: destination), new)
    XCTAssertEqual(try ScreenPinProjectArchive.read(from: staged.package), old)
    staged.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
    XCTAssertEqual(try ScreenPinProjectArchive.read(from: destination), new)
  }

  @MainActor func testUnrelatedDirectoryAndSymlinkAreNotReplaced() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("not-a-project.screenpin", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let important = folder.appendingPathComponent("important.txt")
    try Data("keep".utf8).write(to: important)
    let staged = try ProjectDeliveryStage.stage(document("new"), for: folder)
    defer { staged.discard() }
    XCTAssertThrowsError(try staged.commit(to: folder, authorize: {}))
    XCTAssertEqual(try Data(contentsOf: important), Data("keep".utf8))
    let link = root.appendingPathComponent("link.screenpin")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    XCTAssertThrowsError(try staged.commit(to: link, authorize: {}))
    XCTAssertEqual(try Data(contentsOf: important), Data("keep".utf8))
  }

  @MainActor func testFailedStagingDoesNotTouchMissingDestination() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("missing/unknown.screenpin")
    XCTAssertThrowsError(try ProjectDeliveryStage.stage(document("new"), for: destination))
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
  }
}
