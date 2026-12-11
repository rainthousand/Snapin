import Darwin
import Foundation
import XCTest
import SnapinAgentProtocol
@testable import SnapinMCP

final class MCPSmartCaptureTests: XCTestCase {
  func testTextOnlyRequiresExplicitOmissionAndRetainedPixels() throws {
    var artifact = CaptureArtifact(captureID: "id", capturedAt: Date(),
      expiresAt: Date().addingTimeInterval(600), screenFramePoints: RectValue(x: 0, y: 0, width: 80, height: 40),
      image: CaptureImage(widthPixels: 160, heightPixels: 80, scale: 2,
        sha256: String(repeating: "a", count: 64), byteLength: 100),
      ocr: OCRDocument(text: "hello", blocks: []), grantID: "test", editingAvailable: true)
    XCTAssertThrowsError(try MCPToolResult.success(artifact, artifact: artifact))
    artifact.imageOmitted = true
    let result = try MCPToolResult.success(artifact, artifact: artifact)
    guard case .array(let content)? = result.objectValue?["content"] else { return XCTFail() }
    XCTAssertEqual(content.count, 1)
    XCTAssertFalse(String(describing: content).contains("Image attached"))
    artifact.image.localPreviewPath = "/not-allowed"
    XCTAssertThrowsError(try MCPToolResult.success(artifact, artifact: artifact))
    artifact.image.localPreviewPath = nil; artifact.editingAvailable = false
    XCTAssertThrowsError(try MCPToolResult.success(artifact, artifact: artifact))
  }
  func testOnlyAFittingMatchingLineFromTheReturnedFrameSatisfiesTextWait() throws {
    let options = TextCaptureOptions(query: "构建成功", match: .exact)
    var artifact = CaptureArtifact(captureID: "sample", capturedAt: Date(), expiresAt: Date(),
      screenFramePoints: RectValue(x: 0, y: 0, width: 160, height: 80),
      image: CaptureImage(widthPixels: 320, heightPixels: 160, scale: 2, sha256: "", byteLength: 0),
      grantID: "test")
    XCTAssertThrowsError(try MCPToolResult.validateTextMatch(artifact, options: options))
    let good = OCRBlock(text: "构建成功", confidence: 0.95,
      boundingBoxPixels: RectValue(x: 50, y: 20, width: 40, height: 14))
    artifact.matchedTextBlocks = [good]
    XCTAssertNoThrow(try MCPToolResult.validateTextMatch(artifact, options: options))
    var wrong = good; wrong.text = "构建中"
    var outside = good; outside.boundingBoxPixels.x = 319
    for bad in [[], [wrong], [good, outside], Array(repeating: good, count: 21)] {
      artifact.matchedTextBlocks = bad
      XCTAssertThrowsError(try MCPToolResult.validateTextMatch(artifact, options: options))
    }
  }

  func testRegistryIsBoundedAndUnknownOrLateCancellationCannotCancelNextRequest() throws {
    let registry = MCPRequestRegistry()
    let first = try XCTUnwrap(registry.begin(id: .number(1)))
    XCTAssertNil(registry.begin(id: .number(2)))
    registry.cancel(id: .number(2)); XCTAssertFalse(first.isCancelled)
    registry.cancel(id: .number(1)); XCTAssertTrue(first.isCancelled)
    registry.finish(first)
    let second = try XCTUnwrap(registry.begin(id: .number(2)))
    registry.cancel(id: .number(1)); registry.finish(first)
    XCTAssertFalse(second.isCancelled); XCTAssertNil(registry.begin(id: .number(3)))
    registry.close(); XCTAssertTrue(second.isCancelled)
    registry.finish(second); XCTAssertNil(registry.begin(id: .number(3)))
  }
  func testDetachedDescriptorIsNeverShutdownByLateCancelAndCancelledAttachShutsDown() throws {
    var descriptors: [Int32] = [0, 0]
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    defer { close(descriptors[0]); close(descriptors[1]) }
    let first = MCPRequestCancellation()
    first.attach(descriptor: descriptors[0]); first.detach(descriptor: descriptors[0]); first.cancel()
    var byte: UInt8 = 12
    XCTAssertEqual(send(descriptors[0], &byte, 1, 0), 1)
    let second = MCPRequestCancellation(); second.cancel()
    second.attach(descriptor: descriptors[0])
    var readByte: UInt8 = 0
    _ = read(descriptors[1], &readByte, 1)
    XCTAssertEqual(read(descriptors[1], &readByte, 1), 0)
    second.detach(descriptor: descriptors[0])
  }
  func testNewCatalogKeepsExistingToolsAndDoesNotExpandWriteRetries() {
    XCTAssertEqual(MCPToolCatalog.helperVersion, "1.2.0")
    XCTAssertEqual(MCPToolCatalog.toolsetVersion, "5")
    XCTAssertEqual(MCPToolCatalog.names.count, 8)
    XCTAssertTrue(MCPToolCatalog.names.contains("find_text"))
    XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: .capture(
      CaptureRequest(target: .userSelection, purpose: "test")), after: BrokerClientFailure.transportFailed("test")))
    XCTAssertFalse(BrokerTransportPolicy.mayRetry(payload: .findText(
      FindTextRequest(captureID: "id", query: "test")), after: BrokerClientFailure.transportFailed("test")))
  }
}
