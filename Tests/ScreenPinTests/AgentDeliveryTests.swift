import AppKit
import XCTest
import SnapinAgentProtocol
@testable import ScreenPin

final class AgentDeliveryTests: XCTestCase, @unchecked Sendable {
  private func image() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80,
      bitsPerComponent: 8, bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
    return try XCTUnwrap(context.makeImage())
  }
  private func snapshot(_ annotations: [CaptureAnnotation]) throws -> AgentEditResult {
    var artifact = CaptureArtifact(captureID: "handoff", capturedAt: Date(), expiresAt: Date().addingTimeInterval(60),
      screenFramePoints: RectValue(x: -100, y: -200, width: 50, height: 40),
      image: CaptureImage(widthPixels: 100, heightPixels: 80, scale: 2, sha256: "test", byteLength: 1),
      grantID: "grant")
    artifact.annotations = annotations; artifact.revision = 3
    return AgentEditResult(image: try image(), artifact: artifact)
  }
  private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
    let pointer = try XCTUnwrap(CFDataGetBytePtr(try XCTUnwrap(image.dataProvider?.data)))
    let i = y * image.bytesPerRow + 4 * x
    return (0..<4).map { pointer[i + $0] }
  }

  @MainActor func testEditableMappingKeepsTopLeftPixelGeometry() throws {
    let annotations = [
      CaptureAnnotation(id: "rect", kind: .rect, rect: .init(x: 10, y: 5, width: 20, height: 15)),
      CaptureAnnotation(id: "arrow", kind: .arrow, start: .init(x: 5, y: 10), end: .init(x: 80, y: 70)),
      CaptureAnnotation(id: "text", kind: .text, rect: .init(x: 10, y: 5, width: 40, height: 30), text: "Hello"),
      CaptureAnnotation(id: "number", kind: .number, rect: .init(x: 60, y: 10, width: 30, height: 30), text: "123"),
    ]
    let manifest = try AgentDelivery.manifest(for: snapshot(annotations))
    XCTAssertEqual(manifest.canvasWidth, 100); XCTAssertEqual(manifest.canvasHeight, 80)
    XCTAssertEqual(manifest.marks[0].mark.boundingBox, CGRect(x: 10, y: 60, width: 20, height: 15))
    XCTAssertEqual(manifest.marks[1].mark.a, CGPoint(x: 5, y: 70))
    XCTAssertEqual(manifest.marks[1].mark.b, CGPoint(x: 80, y: 10))
    XCTAssertEqual(manifest.marks[2].mark.boundingBox, CGRect(x: 10, y: 45, width: 40, height: 30))
    XCTAssertEqual(manifest.marks[3].mark.boundingBox, CGRect(x: 60, y: 40, width: 30, height: 30))
    XCTAssertEqual(try JSONDecoder().decode(ScreenPinProjectManifest.self,
      from: JSONEncoder().encode(manifest)), manifest)
  }

  func testSpotlightsUnionAndRedactionAlwaysWins() throws {
    let annotations = [
      CaptureAnnotation(id: "redact", kind: .redact, rect: .init(x: 40, y: 25, width: 10, height: 10), color: "#000000"),
      CaptureAnnotation(id: "spot1", kind: .spotlight, rect: .init(x: 10, y: 10, width: 45, height: 45)),
      CaptureAnnotation(id: "spot2", kind: .spotlight, rect: .init(x: 30, y: 20, width: 50, height: 45)),
      CaptureAnnotation(id: "blur", kind: .blur, rect: .init(x: 35, y: 20, width: 20, height: 20)),
    ]
    let rendered = try AgentEditRenderer.render(source: image(), annotations: annotations)
    XCTAssertEqual(try pixel(rendered, x: 35, y: 40), [255, 255, 255, 255], "Overlapping holes must not darken")
    XCTAssertEqual(try pixel(rendered, x: 45, y: 30), [0, 0, 0, 255], "Spotlight cannot reveal redaction")
    XCTAssertLessThan(try pixel(rendered, x: 90, y: 70)[0], 180)
  }

  @MainActor func testHumanRendererPreservesSpotlightsAndRedaction() throws {
    let annotations = [
      CaptureAnnotation(id: "spot", kind: .spotlight, rect: .init(x: 10, y: 10, width: 65, height: 50)),
      CaptureAnnotation(id: "redact", kind: .redact, rect: .init(x: 30, y: 25, width: 10, height: 10), color: "#000000"),
      CaptureAnnotation(id: "high", kind: .highlight, rect: .init(x: 10, y: 10, width: 65, height: 50)),
    ]
    let snapshot = try snapshot(annotations)
    let manifest = try AgentDelivery.manifest(for: snapshot)
    let rendered = try XCTUnwrap(CaptureRenderer.render(source: snapshot.image,
      selection: manifest.selection.cgRect, bounds: manifest.selection.cgRect, marks: manifest.marks.map(\.mark)))
    XCTAssertEqual(try pixel(rendered, x: 35, y: 30), [0, 0, 0, 255])
    XCTAssertLessThan(try pixel(rendered, x: 90, y: 70)[0], 180)
  }

  @MainActor func testPinUsesInjectedConsumerAndNoClipboard() async throws {
    var delivered: CGImage?
    let service = AgentDelivery(onPin: { delivered = $0 }, authorize: { true })
    let result = try await service.deliver(.init(captureID: "handoff", action: .pin, expectedRevision: 3),
      snapshot: snapshot([]))
    XCTAssertEqual(result.status, .completed); XCTAssertEqual(delivered?.width, 100)
  }

  @MainActor func testDeniedDeliveryHasNoSideEffect() async throws {
    var called = false
    let service = AgentDelivery(onPin: { _ in called = true }, authorize: { false })
    do {
      _ = try await service.deliver(.init(captureID: "handoff", action: .pin), snapshot: snapshot([]))
      XCTFail("Denied delivery")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .consentRequired) }
    XCTAssertFalse(called)
  }

  @MainActor func testStaleRevisionRejected() async throws {
    var called = false
    let service = AgentDelivery(onPin: { _ in called = true }, authorize: { true })
    do {
      _ = try await service.deliver(.init(captureID: "handoff", action: .pin, expectedRevision: 2), snapshot: snapshot([]))
      XCTFail("Stale delivery")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .invalidRequest) }
    XCTAssertFalse(called)
  }

  @MainActor func testExistingHumanEditorIsNeverReplaced() async throws {
    let service = AgentDelivery(authorize: { true }, isEditorOpen: { true })
    do {
      _ = try await service.deliver(.init(captureID: "handoff", action: .edit), snapshot: snapshot([]))
      XCTFail("Must preserve existing unsaved editor")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .busy) }
  }

  @MainActor func testExportStagesPrivatelyAndCommitsAtomically() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapinDeliveryTest-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("export.png")
    let staged = try AgentDeliveryFile.stage(Data("synthetic image".utf8), for: destination)
    defer { staged.discard() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: staged.directory.path)[.posixPermissions] as? Int, 0o700)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: staged.file.path)[.posixPermissions] as? Int, 0o600)
    try staged.commit(to: destination, authorize: {})
    XCTAssertEqual(try Data(contentsOf: destination), Data("synthetic image".utf8))
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o600)
    staged.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
  }

  @MainActor func testCancelledExportPreservesExistingFileAndCleansStaging() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapinDeliveryTest-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("existing.png")
    try Data("original".utf8).write(to: destination)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: destination.path)
    let staged = try AgentDeliveryFile.stage(Data("replacement".utf8), for: destination)
    XCTAssertThrowsError(try staged.commit(to: destination, authorize: { throw CancellationError() }))
    staged.discard()
    XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o640)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["existing.png"])
  }

  @MainActor func testExportReplacementPreservesChosenPermissions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SnapinDeliveryTest-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("existing.png")
    try Data("original".utf8).write(to: destination)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: destination.path)
    let staged = try AgentDeliveryFile.stage(Data("replacement".utf8), for: destination)
    defer { staged.discard() }
    try staged.commit(to: destination, authorize: {})
    XCTAssertEqual(try Data(contentsOf: destination), Data("replacement".utf8))
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int, 0o640)
  }
}
