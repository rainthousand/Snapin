import CoreGraphics
import Foundation
import XCTest
import SnapinAgentProtocol
@testable import ScreenPin

final class AgentImageCompositionTests: XCTestCase, @unchecked Sendable {
  private func image(_ width: Int = 100, _ height: Int = 80, black: Bool = false) throws -> CGImage {
    let c = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    c.setFillColor(CGColor(gray: black ? 0 : 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try XCTUnwrap(c.makeImage())
  }
  private func artifact(_ id: String) -> CaptureArtifact {
    .init(captureID: id, capturedAt: Date(), expiresAt: Date(),
      screenFramePoints: .init(x: 0, y: 0, width: 100, height: 80),
      image: .init(widthPixels: 100, heightPixels: 80, scale: 1, sha256: "", byteLength: 0), grantID: "test")
  }
  func testHighResolutionCropPreservesRedaction() async throws {
    let store = AgentEditStore()
    let registered = try await store.register(image: image(), artifact: artifact("a"), sourceImage: image(200, 160))
    XCTAssertEqual(registered.sourcePixelSize, .init(width: 200, height: 160))
    _ = try await store.edit(.init(captureID: "a", operations: [.init(action: .add, annotation:
      .init(id: "secret", kind: .redact, rect: .init(x: 10, y: 10, width: 20, height: 20), color: "#000000"))]))
    let crop = try await store.process(.init(action: .crop, captureIDs: ["a"], rect: .init(x: 10, y: 10, width: 20, height: 20)))
    XCTAssertEqual(crop.image.width, 40); XCTAssertEqual(crop.image.height, 40)
    let bytes = try XCTUnwrap(crop.image.dataProvider?.data)
    let ptr = try XCTUnwrap(CFDataGetBytePtr(bytes))
    XCTAssertEqual(ptr[20 * crop.image.bytesPerRow + 20 * 4], 0)
    XCTAssertEqual(crop.artifact.annotations, []); XCTAssertNil(crop.artifact.ocr)
    XCTAssertLessThanOrEqual(crop.artifact.expiresAt, registered.expiresAt)
  }
  func testSourceBudgetFallsBackWithoutUpscaling() async throws {
    let store = AgentEditStore(maximumBytes: 256_000)
    let registered = try await store.register(image: image(), artifact: artifact("a"), sourceImage: image(300, 240))
    XCTAssertNil(registered.sourcePixelSize)
    let crop = try await store.process(.init(action: .crop, captureIDs: ["a"], rect: .init(x: 10, y: 10, width: 20, height: 20)))
    XCTAssertEqual(crop.image.width, 20)
  }
  func testComparisonCannotEncodeRedactedPixelDifferences() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact("a"))
    _ = try await store.register(image: image(), artifact: artifact("b"))
    _ = try await store.edit(.init(captureID: "a", operations: [.init(action: .add, annotation:
      .init(id: "private", kind: .redact, rect: .init(x: 10, y: 10, width: 20, height: 20), color: "#000000"))]))
    let compared = try await store.process(.init(action: .compare, captureIDs: ["a", "b"]))
    XCTAssertEqual(compared.artifact.comparison?.changedFraction, 0)
    let bytes = try XCTUnwrap(compared.image.dataProvider?.data), ptr = try XCTUnwrap(CFDataGetBytePtr(bytes))
    XCTAssertEqual(ptr[15 * compared.image.bytesPerRow + 15 * 4], 0)
  }
  func testEditableRegistrationMatchesEncodingPixelLimit() async throws {
    let store = AgentEditStore()
    do {
      _ = try await store.register(image: image(2500, 2450), artifact: artifact("oversize"))
      XCTFail("6.125M pixels fit 24MiB but cannot use preserveDimensions encoder")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .limitExceeded) }
  }
  func testFlattenedRedactionProvenanceSurvivesDerivationAndUndo() async throws {
    for action in [CaptureProcessAction.crop, .combine, .compare] {
      let store = AgentEditStore()
      _ = try await store.register(image: image(), artifact: artifact("a"))
      _ = try await store.register(image: image(), artifact: artifact("b"))
      _ = try await store.edit(.init(captureID: "a", operations: [.init(action: .add, annotation:
        .init(id: "private", kind: .redact, rect: .init(x: 10, y: 10, width: 20, height: 20), color: "#000000"))]))
      let derived = try await store.process(.init(action: action,
        captureIDs: action == .crop ? ["a"] : ["a", "b"],
        rect: action == .crop ? .init(x: 0, y: 0, width: 100, height: 80) : nil))
      let descendant = try await store.process(.init(action: .crop, captureIDs: [derived.artifact.captureID],
        rect: .init(x: 0, y: 0, width: 100, height: 80)))
      _ = try await store.edit(.init(captureID: descendant.artifact.captureID, operations: [.init(action: .add,
        annotation: .init(id: "box", kind: .rect, rect: .init(x: 0, y: 0, width: 5, height: 5)))]))
      _ = try await store.edit(.init(captureID: descendant.artifact.captureID, action: .undo))
      _ = try await store.register(image: image(), artifact: artifact("fresh"))
      do {
        _ = try await store.process(.init(action: .compare, captureIDs: [descendant.artifact.captureID, "fresh"]))
        XCTFail("Flattened redact descendants cannot safely generate difference masks")
      } catch { XCTAssertEqual((error as? AgentError)?.code, .unavailable) }
    }
  }
  func testCompareIgnoreAndTopLeftBounds() throws {
    let before = try image(), after = try AgentEditRenderer.render(source: before, annotations: [
      .init(id: "change", kind: .redact, rect: .init(x: 10, y: 5, width: 20, height: 10), color: "#000000")])
    let result = try AgentImageComposition.compare(before, after, threshold: 24, ignoreRegions: [], maximumBytes: 1_000_000)
    XCTAssertEqual(result.1.changedFraction, 200.0 / 8000, accuracy: 0.0001)
    XCTAssertEqual(result.1.changedBounds, .init(x: 10, y: 5, width: 20, height: 10))
    let ignored = try AgentImageComposition.compare(before, after, threshold: 24,
      ignoreRegions: [.init(x: 10, y: 5, width: 20, height: 10)], maximumBytes: 1_000_000)
    XCTAssertEqual(ignored.1.changedFraction, 0); XCTAssertNil(ignored.1.changedBounds)
    XCTAssertThrowsError(try AgentImageComposition.compare(before, image(30, 30), threshold: 24, ignoreRegions: [], maximumBytes: 1_000_000))
  }
  func testCombineDimensionsAndBudget() throws {
    let images = try [image(), image(50, 40)]
    let h = try AgentImageComposition.combine(images, horizontal: true, gap: 16, maximumBytes: 1_000_000)
    XCTAssertEqual(h.width, 166); XCTAssertEqual(h.height, 80)
    let v = try AgentImageComposition.combine(images, horizontal: false, gap: 8, maximumBytes: 1_000_000)
    XCTAssertEqual(v.width, 100); XCTAssertEqual(v.height, 128)
    XCTAssertThrowsError(try AgentImageComposition.combine(images, horizontal: true, gap: 16, maximumBytes: 100))
  }
  func testSnapshotDoesNotAdvanceRevisionAndRejectsStaleRevision() async throws {
    let store = AgentEditStore()
    _ = try await store.register(image: image(), artifact: artifact("a"))
    let snapshot = try await store.snapshot(captureID: "a", expectedRevision: 0)
    XCTAssertEqual(snapshot.artifact.revision, 0)
    do { _ = try await store.snapshot(captureID: "a", expectedRevision: 1); XCTFail("stale") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .invalidRequest) }
  }
  func testExpiredAndCancelledProcessing() async throws {
    let store = AgentEditStore(ttl: -1)
    _ = try await store.register(image: image(), artifact: artifact("a"))
    do { _ = try await store.process(.init(action: .crop, captureIDs: ["a"], rect: .init(x: 0, y: 0, width: 1, height: 1))); XCTFail("expired") }
    catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await store.snapshot(captureID: "a")
    }
    do { _ = try await task.value; XCTFail("cancelled") } catch is CancellationError {} catch { XCTFail("\(error)") }
  }
  func testPreserveDimensionsForSmallCropAndWideComposite() throws {
    let tiny = try AgentImageProcessor.process(image(12, 8), maximumDimension: 12, includeOCR: false, preserveDimensions: true)
    XCTAssertEqual(tiny.image.width, 12)
    let wide = try AgentImageProcessor.process(image(5000, 20), maximumDimension: 5000, includeOCR: false, preserveDimensions: true)
    XCTAssertEqual(wide.image.width, 5000)
  }
  func testRepeatedComparisonPerformance() throws {
    let first = try image(800, 600), second = try image(800, 600, black: true)
    let start = Date()
    for _ in 0..<10 {
      let result = try AgentImageComposition.compare(first, second, threshold: 24, ignoreRegions: [], maximumBytes: 4_000_000)
      XCTAssertEqual(result.1.changedFraction, 1)
    }
    print("Agent comparison benchmark: 10 x 800x600 = \(Date().timeIntervalSince(start)) seconds (debug test build)")
  }
}
