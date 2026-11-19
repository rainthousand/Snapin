import CoreGraphics
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import ScreenPin

/// Synthetic pixels and actor operations only: no screen capture, AppKit panels or clipboard.
final class AgentEditCleanupRaceTests: XCTestCase {
  func testLateCancelledRequestCleanupPreservesTheNextCapture() async throws {
    let store = AgentEditStore()
    let image = try image()
    let old = try await store.register(image: image, artifact: artifact("old-capture"))
    // The broker has already timed out the old request and accepted another IPC capture.
    let next = try await store.register(image: image, artifact: artifact("next-capture"))
    let removed = await store.discard(captureID: old.captureID, revision: old.revision)
    XCTAssertTrue(removed)
    let nextSnapshot = try await store.editableSnapshot(captureID: next.captureID)
    XCTAssertEqual(nextSnapshot.artifact.captureID, next.captureID)
    XCTAssertEqual(nextSnapshot.artifact.revision, next.revision)
  }

  func testLateCleanupDoesNotDeleteTheSameCaptureAfterANewerEditCommitted() async throws {
    let store = AgentEditStore()
    let original = try await store.register(image: image(), artifact: artifact("same-capture"))
    let annotation = CaptureAnnotation(id: "new-rectangle", kind: .rect,
      rect: RectValue(x: 2, y: 2, width: 10, height: 10))
    let edited = try await store.edit(EditCaptureRequest(captureID: original.captureID,
      operations: [.init(action: .add, annotation: annotation)], expectedRevision: original.revision))
    let removed = await store.discard(captureID: original.captureID, revision: original.revision)
    XCTAssertFalse(removed, "Old request cleanup must not invalidate a newer revision")
    let current = try await store.editableSnapshot(captureID: original.captureID)
    XCTAssertEqual(current.artifact.revision, edited.artifact.revision)
    XCTAssertEqual(current.artifact.annotations, [annotation])
  }

  func testMatchingRevisionCleanupRemovesOnlyItsOwnEntry() async throws {
    let store = AgentEditStore()
    let image = try image()
    let first = try await store.register(image: image, artifact: artifact("first"))
    let second = try await store.register(image: image, artifact: artifact("second"))
    let removed = await store.discard(captureID: first.captureID, revision: first.revision)
    XCTAssertTrue(removed)
    do {
      _ = try await store.editableSnapshot(captureID: first.captureID)
      XCTFail("The cancelled request's own entry should be discarded")
    } catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
    let survivor = try await store.editableSnapshot(captureID: second.captureID)
    XCTAssertEqual(survivor.artifact.captureID, second.captureID)
  }

  func testDuplicateAndUnknownCleanupAreHarmless() async throws {
    let store = AgentEditStore()
    let metadata = try await store.register(image: image(), artifact: artifact("capture"))
    let first = await store.discard(captureID: metadata.captureID, revision: metadata.revision)
    let duplicate = await store.discard(captureID: metadata.captureID, revision: metadata.revision)
    let unknown = await store.discard(captureID: "unknown", revision: nil)
    XCTAssertTrue(first)
    XCTAssertFalse(duplicate)
    XCTAssertFalse(unknown)
  }

  func testExplicitAccessRevocationStillClearsTheEntireStore() async throws {
    let store = AgentEditStore()
    let image = try image()
    _ = try await store.register(image: image, artifact: artifact("first"))
    _ = try await store.register(image: image, artifact: artifact("second"))
    await store.clear()
    for id in ["first", "second"] {
      do {
        _ = try await store.editableSnapshot(captureID: id)
        XCTFail("Revoked access must not retain an editable capture")
      } catch { XCTAssertEqual((error as? AgentError)?.code, .expired) }
    }
  }

  private func image() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24,
      bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
    return try XCTUnwrap(context.makeImage())
  }

  private func artifact(_ id: String) -> CaptureArtifact {
    CaptureArtifact(captureID: id, capturedAt: Date(), expiresAt: Date(),
      screenFramePoints: RectValue(x: 0, y: 0, width: 32, height: 24),
      image: CaptureImage(widthPixels: 32, heightPixels: 24, scale: 1,
        sha256: "fixture", byteLength: 1), grantID: "test-only")
  }
}
