import AppKit
import CoreText
import XCTest
import SnapinAgentProtocol
@testable import ScreenPin

final class AgentTextAnnotationTests: XCTestCase, @unchecked Sendable {
  private func fixture(_ lines: [String]) async throws -> AgentEditStore {
    let width = 640, height = 180
    let c = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let attributes: [NSAttributedString.Key: Any] = [
      .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 30, nil),
      .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)]
    for (i, s) in lines.enumerated() {
      c.textPosition = CGPoint(x: 20, y: height - (i + 1) * 52)
      CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attributes)), c)
    }
    let store = AgentEditStore()
    let a = CaptureArtifact(captureID: "fixture", capturedAt: Date(), expiresAt: Date().addingTimeInterval(600),
      screenFramePoints: .init(x: 0, y: 0, width: Double(width), height: Double(height)),
      image: .init(widthPixels: width, heightPixels: height, scale: 1, sha256: "", byteLength: 0), grantID: "test")
    _ = try await store.register(image: XCTUnwrap(c.makeImage()), artifact: a)
    return store
  }

  private func request(_ query: String, kind: CaptureAnnotationKind = .rect,
    occurrence: Int? = nil, revision: Int? = 0) -> EditCaptureRequest {
    .init(captureID: "fixture", action: .annotateText, expectedRevision: revision,
      textTarget: .init(id: "match", kind: kind, query: query, occurrence: occurrence))
  }

  func testAnnotatesOnlyRequestedDigitsAndUsesFastGeometryForPartialWord() async throws {
    let store = try await fixture(["Snapin verification 921878"])
    let full = try await store.edit(request("921878"))
    let rect = try XCTUnwrap(full.artifact.annotations?.first?.rect)
    XCTAssertGreaterThan(rect.x, 210); XCTAssertLessThan(rect.width, 135)
    XCTAssertEqual(full.artifact.revision, 1)
    _ = try await store.edit(.init(captureID: "fixture", action: .undo, expectedRevision: 1))
    let partial = try await store.edit(request("218", kind: .highlight, revision: 2))
    let small = try XCTUnwrap(partial.artifact.annotations?.first?.rect)
    XCTAssertGreaterThan(small.x, rect.x + 4)
    XCTAssertLessThan(small.width, rect.width * 0.7)
    XCTAssertEqual(partial.artifact.annotations?.first?.kind, .highlight)
  }

  func testAmbiguousAndMissingQueriesLeaveRevisionAloneAndSelectionUsesVisibleRevision() async throws {
    let store = try await fixture(["Before 921878", "After 921878"])
    do {
      _ = try await store.edit(request("921878"))
      XCTFail("Ambiguous edit unexpectedly succeeded")
    } catch let error as AgentError {
      XCTAssertEqual(error.details?["reason"], .string("text_ambiguous"))
      XCTAssertEqual(error.details?["revision"], .number(0))
      guard case let .array(choices) = error.details?["candidates"] else { return XCTFail("No candidates") }
      XCTAssertEqual(choices.count, 2)
    }
    do {
      _ = try await store.edit(request("unseen"))
      XCTFail("Missing edit unexpectedly succeeded")
    } catch let error as AgentError { XCTAssertEqual(error.details?["reason"], .string("text_not_found")) }
    let second = try await store.edit(request("921878", kind: .redact, occurrence: 2))
    let rect = try XCTUnwrap(second.artifact.annotations?.first?.rect)
    XCTAssertGreaterThan(rect.y, 65)
    XCTAssertEqual(second.artifact.revision, 1)
    let document = try AgentImageProcessor.recognizeText(in: second.image)
    XCTAssertEqual(document.blocks.filter { $0.text.contains("921878") }.count, 1)
    do {
      _ = try await store.edit(request("921878", occurrence: 2, revision: 1))
      XCTFail("Found text behind the opaque cover")
    } catch let error as AgentError { XCTAssertEqual(error.details?["reason"], .string("text_occurrence_missing")) }
  }

  func testUnavailableGeometryNeverWidensToRecognizedLine() throws {
    let match = AgentTextAnnotation.Match(line: "Status 921878", lineBox: CGRect(x: 0, y: 0, width: 1, height: 0.5),
      ordinalInLine: 1, preciseBox: nil)
    XCTAssertThrowsError(try AgentTextAnnotation.annotation(.init(id: "r", kind: .ellipse, query: "218"),
      matches: [match], size: CGSize(width: 200, height: 100), revision: 7)) {
      XCTAssertEqual(($0 as? AgentError)?.details?["reason"], .string("text_bounds_unavailable"))
    }
  }
}
