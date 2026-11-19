import CoreGraphics
import Foundation
import ImageIO
import XCTest
import SnapinAgentProtocol
@testable import ScreenPin

final class AgentEditStoreTests: XCTestCase, @unchecked Sendable {
  private func image() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80,
      bitsPerComponent: 8, bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
    return try XCTUnwrap(context.makeImage())
  }
  private func artifact(_ id: String = "capture") -> CaptureArtifact {
    CaptureArtifact(captureID: id, capturedAt: Date(), expiresAt: Date(),
      screenFramePoints: RectValue(x: -100, y: -200, width: 50, height: 40),
      image: CaptureImage(widthPixels: 100, heightPixels: 80, scale: 2, sha256: "original", byteLength: 1,
        base64Data: "private", localPreviewPath: "/private/preview.png"),
      ocr: OCRDocument(text: "private secret", blocks: []), grantID: "grant")
  }
  private func annotation(_ id: String = "box", kind: CaptureAnnotationKind = .redact) -> CaptureAnnotation {
    CaptureAnnotation(id: id, kind: kind, rect: RectValue(x: 10, y: 5, width: 20, height: 15), color: "#000000")
  }
  private func request(_ annotation: CaptureAnnotation, capture: String = "capture") -> EditCaptureRequest {
    EditCaptureRequest(captureID: capture, operations: [.init(action: .add, annotation: annotation)])
  }
  private func rgba(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
    let data = try XCTUnwrap(image.dataProvider?.data)
    let pointer = try XCTUnwrap(CFDataGetBytePtr(data))
    let index = y * image.bytesPerRow + x * 4
    return (0..<4).map { pointer[index + $0] }
  }

  func testTopLeftPixelsAndNoStalePrivateMetadata() async throws {
    let store = AgentEditStore()
    let registered = try await store.register(image: image(), artifact: artifact())
    XCTAssertNil(registered.ocr); XCTAssertNil(registered.image.base64Data)
    XCTAssertNil(registered.image.localPreviewPath); XCTAssertEqual(registered.revision, 0)
    let result = try await store.edit(request(annotation()))
    XCTAssertEqual(result.image.width, 100); XCTAssertEqual(result.image.height, 80)
    XCTAssertEqual(try rgba(result.image, x: 15, y: 10), [0, 0, 0, 255])
    XCTAssertEqual(try rgba(result.image, x: 15, y: 65), [255, 255, 255, 255])
    XCTAssertNil(result.artifact.ocr); XCTAssertEqual(result.artifact.revision, 1)
  }

  func testRedactionCannotBeRevealedBySubsequentEffects() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    let result = try await store.edit(.init(captureID: "capture", operations: [
      .init(action: .add, annotation: annotation()),
      .init(action: .add, annotation: annotation("blur", kind: .blur)),
      .init(action: .add, annotation: annotation("mosaic", kind: .mosaic)),
      .init(action: .add, annotation: CaptureAnnotation(id: "highlight", kind: .highlight,
        rect: RectValue(x: 0, y: 0, width: 100, height: 80), color: "#FFFFFF")),
    ]))
    XCTAssertEqual(try rgba(result.image, x: 15, y: 10), [0, 0, 0, 255])
  }

  func testFailedBatchDoesNotPartiallyApplyAndRevisionGuards() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    do {
      _ = try await store.edit(.init(captureID: "capture", operations: [
        .init(action: .add, annotation: annotation()), .init(action: .delete, id: "missing")]))
      XCTFail("Should reject missing annotation")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .invalidRequest) }
    let result = try await store.edit(request(annotation()))
    XCTAssertEqual(result.artifact.revision, 1)
    do {
      _ = try await store.edit(.init(captureID: "capture", action: .undo, expectedRevision: 0))
      XCTFail("Should reject stale revision")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .invalidRequest) }
  }

  func testUpdateDeleteUndoRedo() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    _ = try await store.edit(request(annotation()))
    var updated = annotation(); updated.rect = RectValue(x: 50, y: 50, width: 10, height: 10)
    let changed = try await store.edit(.init(captureID: "capture", operations: [.init(action: .update, annotation: updated)]))
    XCTAssertEqual(changed.artifact.annotations, [updated])
    let undone = try await store.edit(.init(captureID: "capture", action: .undo))
    XCTAssertEqual(undone.artifact.annotations, [annotation()])
    let redone = try await store.edit(.init(captureID: "capture", action: .redo))
    XCTAssertEqual(redone.artifact.annotations, [updated])
    let deleted = try await store.edit(.init(captureID: "capture", operations: [.init(action: .delete, id: "box")]))
    XCTAssertEqual(deleted.artifact.annotations, [])
  }

  func testExpirationEvictionAndClear() async throws {
    let store = AgentEditStore(ttl: -1)
    _ = try await store.register(image: image(), artifact: artifact())
    do { _ = try await store.edit(request(annotation())); XCTFail("Expired") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
    let active = AgentEditStore()
    for id in ["a", "b", "c", "d"] { _ = try await active.register(image: image(), artifact: artifact(id)) }
    do { _ = try await active.edit(request(annotation(), capture: "a")); XCTFail("Evicted") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
    _ = try await active.edit(request(annotation(), capture: "d"))
    await active.clear()
    do { _ = try await active.edit(request(annotation(), capture: "d")); XCTFail("Cleared") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
  }

  func testMemoryAndGeometryLimits() async throws {
    let small = AgentEditStore(maximumBytes: 100)
    do { _ = try await small.register(image: image(), artifact: artifact()); XCTFail("Too large") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .limitExceeded) }
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    var outside = annotation(); outside.rect = RectValue(x: 99, y: 0, width: 2, height: 2)
    do { _ = try await store.edit(request(outside)); XCTFail("Out of bounds") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .invalidRequest) }
  }

  func testAllVectorKindsRenderWithoutChangingDimensions() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    var annotations = [CaptureAnnotationKind.rect, .roundedRect, .ellipse, .highlight].map {
      annotation($0.rawValue, kind: $0)
    }
    annotations += [.init(id: "arrow", kind: .arrow, start: .init(x: 10, y: 10), end: .init(x: 70, y: 60)),
      .init(id: "line", kind: .line, start: .init(x: 5, y: 5), end: .init(x: 90, y: 70)),
      .init(id: "text", kind: .text, rect: .init(x: 0, y: 25, width: 100, height: 40), text: "你好", fontSize: 12)]
    let result = try await store.edit(.init(captureID: "capture", operations: annotations.map { .init(action: .add, annotation: $0) }))
    XCTAssertEqual(result.image.width, 100); XCTAssertEqual(result.image.height, 80)
    XCTAssertEqual(result.artifact.annotations?.count, 7)
  }

  func testImageEffectsSampleTheTopLeftRegionAndRespectBudget() async throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80,
      bitsPerComponent: 8, bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 40, width: 100, height: 40))
    let source = try XCTUnwrap(context.makeImage())
    for kind in [CaptureAnnotationKind.mosaic, .blur] {
      let rendered = try AgentEditRenderer.render(source: source, annotations: [
        .init(id: "effect", kind: kind, rect: .init(x: 10, y: 5, width: 30, height: 20))])
      let top = try rgba(rendered, x: 20, y: 15)
      let bottom = try rgba(rendered, x: 20, y: 65)
      XCTAssertGreaterThan(top[0], 240); XCTAssertLessThan(top[2], 20)
      XCTAssertGreaterThan(bottom[2], 240); XCTAssertLessThan(bottom[0], 20)
    }
    let store = AgentEditStore()
    _ = try await store.register(image: source, artifact: artifact())
    let fullEffects = (0..<5).map { index in CaptureEditOperation(action: .add,
      annotation: .init(id: "effect\(index)", kind: .blur, rect: .init(x: 0, y: 0, width: 100, height: 80))) }
    do { _ = try await store.edit(.init(captureID: "capture", operations: fullEffects)); XCTFail("Budget") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .limitExceeded) }
    let valid = try await store.edit(request(annotation()))
    XCTAssertEqual(valid.artifact.revision, 1, "Over-budget edit must not commit")
  }

  func testCancelledEditCannotCommit() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact())
    let editRequest = request(annotation())
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await store.edit(editRequest)
    }
    do { _ = try await task.value; XCTFail("Cancelled") } catch is CancellationError {} catch { XCTFail("\(error)") }
    let valid = try await store.edit(editRequest)
    XCTAssertEqual(valid.artifact.revision, 1)
  }

  func testSyntheticVisualFixture() throws {
    let context = try XCTUnwrap(CGContext(data: nil, width: 640, height: 400,
      bitsPerComponent: 8, bytesPerRow: 2560, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 0.96, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
    let source = try XCTUnwrap(context.makeImage())
    let marks: [CaptureAnnotation] = [
      .init(id: "title", kind: .text, rect: .init(x: 24, y: 20, width: 580, height: 45), text: "Snapin · AI 标注验证", color: "#222222", fontSize: 28),
      .init(id: "rect", kind: .rect, rect: .init(x: 24, y: 90, width: 150, height: 80)),
      .init(id: "round", kind: .roundedRect, rect: .init(x: 210, y: 90, width: 150, height: 80)),
      .init(id: "ellipse", kind: .ellipse, rect: .init(x: 400, y: 90, width: 150, height: 80)),
      .init(id: "arrow", kind: .arrow, start: .init(x: 70, y: 210), end: .init(x: 250, y: 240)),
      .init(id: "highlight", kind: .highlight, rect: .init(x: 320, y: 210, width: 200, height: 40), color: "#FFD60A"),
      .init(id: "label", kind: .text, rect: .init(x: 325, y: 213, width: 195, height: 35), text: "重点 / Highlight", color: "#222222", fontSize: 18),
      .init(id: "secret", kind: .text, rect: .init(x: 24, y: 300, width: 500, height: 45), text: "SECRET: do not expose", color: "#222222"),
      .init(id: "redact", kind: .redact, rect: .init(x: 24, y: 295, width: 500, height: 50), color: "#000000"),
    ]
    let rendered = try AgentEditRenderer.render(source: source, annotations: marks)
    if let path = ProcessInfo.processInfo.environment["SNAPIN_EDIT_FIXTURE"] {
      let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
        "public.png" as CFString, 1, nil))
      CGImageDestinationAddImage(destination, rendered, nil)
      XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
  }
}
