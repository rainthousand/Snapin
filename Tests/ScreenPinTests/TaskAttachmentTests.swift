import AppKit
import ImageIO
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

final class TaskAttachmentTests: XCTestCase {
  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("SnapinAttachment-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    return url
  }

  func testOnlyPNGNamesAndExplicitAttachmentAreAccepted() throws {
    for name in ["", ".hidden.png", "../outside.png", "/etc/name", "x/y", "x\\y", "name.jpg", "note\n.png", "sub:dir", "x\u{202e}gnp.png", "x\0png"] {
      let request = DeliverCaptureRequest(captureID: "valid", action: .attachment, filename: name)
      XCTAssertThrowsError(try request.validate(), name)
    }
    for name in ["覆盖率.png", "report for QA", "release-1.2.png"] {
      let request = DeliverCaptureRequest(captureID: "valid", action: .attachment, filename: name)
      XCTAssertNoThrow(try request.validate())
      XCTAssertEqual(try JSONDecoder().decode(DeliverCaptureRequest.self, from: JSONEncoder().encode(request)), request)
    }
    XCTAssertThrowsError(try DeliverCaptureRequest(captureID: "valid", action: .export, filename: "report.png").validate())
    let injection = #"{"capture_id":"valid","action":"attachment","path":"/tmp/outside.png"}"#
    XCTAssertThrowsError(try JSONDecoder().decode(DeliverCaptureRequest.self, from: Data(injection.utf8)))
  }

  func testSameNameAndExistingSymlinkNeverOverwrite() throws {
    let fm = FileManager.default
    let root = try folder(), outside = try folder()
    let destination = try TaskAttachmentDirectory(selecting: root)
    let existing = root.appendingPathComponent("report.png")
    let asset = outside.appendingPathComponent("original")
    let old = Data("existing".utf8), new = Data("new".utf8)
    try old.write(to: asset)
    try fm.createSymbolicLink(at: existing, withDestinationURL: asset)
    let first = try StagedTaskAttachment(data: new, directory: destination).publish(filename: "report.png")
    let second = try StagedTaskAttachment(data: old, directory: destination).publish(filename: first.lastPathComponent)
    XCTAssertNotEqual(first, existing)
    XCTAssertNotEqual(first, second)
    XCTAssertEqual(try Data(contentsOf: first), new)
    XCTAssertEqual(try Data(contentsOf: asset), old)
    XCTAssertEqual(try Data(contentsOf: second), old)
    XCTAssertEqual(try fm.attributesOfItem(atPath: first.path)[.posixPermissions] as? Int, 0o600)
    XCTAssertFalse(try fm.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".snapin-") })
  }

  func testReplacedDirectoryCannotReceiveStagedImage() throws {
    let fm = FileManager.default, root = try folder()
    let original = root.appendingPathComponent("approved", isDirectory: true)
    let moved = root.appendingPathComponent("moved", isDirectory: true)
    let outside = try folder()
    try fm.createDirectory(at: original, withIntermediateDirectories: false)
    let selection = try TaskAttachmentDirectory(selecting: original)
    var staged: StagedTaskAttachment? = try StagedTaskAttachment(data: Data([1]), directory: selection)
    try fm.moveItem(at: original, to: moved)
    try fm.createSymbolicLink(at: original, withDestinationURL: outside)
    XCTAssertThrowsError(try staged?.publish(filename: "proof"))
    XCTAssertTrue(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    try fm.removeItem(at: original)
    try fm.createDirectory(at: original, withIntermediateDirectories: false)
    XCTAssertThrowsError(try StagedTaskAttachment(data: Data([1]), directory: selection))
    staged = nil
    XCTAssertTrue(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
  }

  @MainActor func testSettingsDisplaysConfiguredFolderAndClearsOnlyTheGrant() throws {
    let root = try folder(), oldFile = root.appendingPathComponent("existing.png")
    try Data([5]).write(to: oldFile)
    let suite = "task-attachment-ui-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = AppPreferences(defaults: defaults)
    preferences.taskAttachmentDirectory = try TaskAttachmentDirectory(selecting: root)
    let settings = SettingsPanel(preferences: preferences)
    settings.show(onApplyShortcuts: { _ in nil }, visible: false)
    let panel = try XCTUnwrap(NSApp.windows.last { $0.title == "Snapin 设置" })
    defer { panel.close() }
    let content = try XCTUnwrap(panel.contentView)
    func descendants(_ view: NSView) -> [NSView] {
      [view] + view.subviews.flatMap(descendants)
    }
    let label = try XCTUnwrap(descendants(content).compactMap { $0 as? NSTextField }
      .first { $0.identifier?.rawValue == "snapin.agent.attachment-directory" })
    let button = try XCTUnwrap(descendants(content).compactMap { $0 as? NSButton }
      .first { $0.action == NSSelectorFromString("clearAttachmentDirectory") })
    XCTAssertEqual(label.toolTip, preferences.taskAttachmentDirectory?.url.path)
    XCTAssertFalse(button.isHidden)
    button.performClick(nil)
    XCTAssertNil(preferences.taskAttachmentDirectory)
    XCTAssertEqual(label.stringValue, "未设置")
    XCTAssertTrue(button.isHidden)
    XCTAssertEqual(try Data(contentsOf: oldFile), Data([5]))
  }

  @MainActor func testConfiguredDeliveryRetainsOnlyFlattenedPixelsAndRevocationPreventsPublication() async throws {
    let root = try folder(), directory = try TaskAttachmentDirectory(selecting: root)
    let suite = "task-attachment-test-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = AppPreferences(defaults: defaults)
    preferences.taskAttachmentDirectory = directory
    XCTAssertEqual(preferences.taskAttachmentDirectory?.stored, directory.stored)
    let ctx = try XCTUnwrap(CGContext(data: nil, width: 50, height: 50, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 50, height: 50))
    let artifact = CaptureArtifact(captureID: "attachment", capturedAt: Date(), expiresAt: Date().addingTimeInterval(600),
      screenFramePoints: .init(x: 0, y: 0, width: 50, height: 50),
      image: .init(widthPixels: 50, heightPixels: 50, scale: 1, sha256: "mock", byteLength: 100), grantID: "synthetic")
    let store = AgentEditStore()
    _ = try await store.register(image: XCTUnwrap(ctx.makeImage()), artifact: artifact)
    _ = try await store.edit(.init(captureID: "attachment", operations: [
      .init(action: .add, annotation: .init(id: "secret", kind: .redact, rect: .init(x: 0, y: 0, width: 50, height: 50), color: "#000000"))
    ]))
    let snapshot = try await store.snapshot(captureID: "attachment", expectedRevision: 1)
    let request = DeliverCaptureRequest(captureID: "attachment", action: .attachment, expectedRevision: 1, filename: "报告")
    let service = AgentDelivery(authorize: { true }, attachmentDirectory: { preferences.taskAttachmentDirectory })
    let result = try await service.deliver(request, snapshot: snapshot)
    let output = URL(fileURLWithPath: try XCTUnwrap(result.path))
    XCTAssertEqual(result.status, .completed)
    XCTAssertEqual(output.lastPathComponent, "报告.png")
    let src = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
    let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 50, height: 50))
    XCTAssertEqual(Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: 4)), [0, 0, 0, 255])
    var reads = 0
    let interrupted = AgentDelivery(authorize: { true }, attachmentDirectory: {
      reads += 1
      return reads == 1 ? directory : nil
    })
    do { _ = try await interrupted.deliver(request, snapshot: snapshot); XCTFail("revoked folder") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .consentRequired) }
    preferences.taskAttachmentDirectory = nil
    do { _ = try await service.deliver(request, snapshot: snapshot); XCTFail("missing folder") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .consentRequired) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [output.lastPathComponent])
  }
}
