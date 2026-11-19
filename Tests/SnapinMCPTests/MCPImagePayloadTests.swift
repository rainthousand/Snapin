import CryptoKit
import Foundation
import SnapinAgentProtocol
import XCTest
@testable import SnapinMCP

final class MCPImagePayloadTests: XCTestCase {
  // Actual 1 × 1 opaque-black RGBA PNG with a valid IHDR, compressed IDAT, CRCs and IEND.
  // Keep the fixture in memory: these tests never request a screen capture or touch the clipboard.
  private let pngBase64 =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg=="

  func testValidPNGProducesNativeImageWithoutDuplicatingBase64InStructuredContent() throws {
    let image = try fixture()
    XCTAssertNoThrow(try MCPImagePayload.validate(image))
    let capture = artifact(image)
    let result = try MCPToolResult.success(capture, artifact: capture)
    let root = try XCTUnwrap(result.objectValue)
    XCTAssertEqual(root["isError"], .bool(false))
    guard case .array(let content)? = root["content"] else {
      return XCTFail("A successful screenshot must contain MCP content blocks")
    }
    let nativeImages = content.compactMap(\.objectValue).filter { $0["type"] == .string("image") }
    XCTAssertEqual(nativeImages.count, 1)
    let nativeImage = try XCTUnwrap(nativeImages.first)
    XCTAssertEqual(nativeImage["mimeType"], .string("image/png"))
    XCTAssertEqual(nativeImage["data"], .string(pngBase64))

    let structured = try XCTUnwrap(root["structuredContent"]?.objectValue)
    let metadata = try XCTUnwrap(structured["image"]?.objectValue)
    XCTAssertNil(metadata["base64Data"], "The native image block already carries these bytes")
    XCTAssertEqual(metadata["widthPixels"], .number(1))
    XCTAssertEqual(metadata["heightPixels"], .number(1))
    XCTAssertEqual(metadata["byteLength"], .number(70))
    XCTAssertEqual(metadata["sha256"], .string(image.sha256))
    XCTAssertEqual(structured["captureID"], .string("capture-fixture"))
    XCTAssertEqual(capture.image.base64Data, pngBase64, "Response formatting must not mutate the artifact")

    let structuredJSON = String(decoding: try JSONEncoder().encode(structured), as: UTF8.self)
    XCTAssertFalse(structuredJSON.contains(pngBase64))
    XCTAssertFalse(structuredJSON.contains("base64Data"))
  }

  func testStandardPNGColorTypesAndBitDepthsRemainValid() throws {
    let formats = [(0, [1, 2, 4, 8, 16], 1), (2, [8, 16], 3),
      (3, [1, 2, 4, 8], 1), (4, [8, 16], 2), (6, [8, 16], 4)]
    for (colorType, depths, channels) in formats {
      for depth in depths {
        let raw = Data(repeating: 0, count: 1 + (channels * depth + 7) / 8)
        let bytes = rawPNG(raw, depth: depth, colorType: colorType)
        XCTAssertNoThrow(try MCPImagePayload.validate(fixture(bytes: bytes)),
          "Legal PNG color type \(colorType), depth \(depth) must not be rejected")
      }
    }
  }

  func testAdam7PNGChecksEachPassScanlineSize() throws {
    // The non-empty Adam7 passes for a 3 × 3 RGBA8 image need 5 + 5 + 9 + 10 + 13 bytes.
    let bytes = rawPNG(Data(repeating: 0, count: 42), width: 3, height: 3, interlace: 1)
    XCTAssertNoThrow(try MCPImagePayload.validate(fixture(bytes: bytes, width: 3, height: 3)))
    let short = rawPNG(Data(repeating: 0, count: 41), width: 3, height: 3, interlace: 1)
    assertInvalid(try fixture(bytes: short, width: 3, height: 3))
  }

  func testConsecutiveSplitAndEmptyIDATChunksRemainValid() throws {
    let original = try pngBytes()
    var bytes = Data(original.prefix(33))
    bytes.append(pngChunk("IDAT", Data(original[41..<47])))
    bytes.append(pngChunk("IDAT", Data()))
    bytes.append(pngChunk("IDAT", Data(original[47..<54])))
    bytes.append(contentsOf: original.suffix(12))
    XCTAssertNoThrow(try MCPImagePayload.validate(fixture(bytes: bytes)))
  }

  func testNonCaptureSuccessDoesNotRequireImagePayload() throws {
    let result = try MCPToolResult.success(["ready": true])
    XCTAssertEqual(result.objectValue?["isError"], .bool(false))
    XCTAssertEqual(result.objectValue?["structuredContent"], .object(["ready": .bool(true)]))
  }

  func testMissingImageCannotReportSuccessEvenWhenResourceAndPreviewPathsExist() throws {
    var image = try fixture()
    image.base64Data = nil
    image.resourceURI = "snapin://captures/capture-fixture"
    image.localPreviewPath = "/not-created/screenshot.png"
    assertInvalid(image)
  }

  func testEmptyImageCannotReportSuccess() throws {
    var image = try fixture()
    image.base64Data = ""
    assertInvalid(image)
  }

  func testInvalidBase64CannotReportSuccess() throws {
    var image = try fixture()
    image.base64Data = "%%%not-base64%%%"
    assertInvalid(image)
  }

  func testTruncatedPNGWithMatchingHashAndLengthCannotReportSuccess() throws {
    let bytes = try pngBytes()
    for truncated in [Data(bytes.prefix(32)), Data(bytes.dropLast())] {
      assertInvalid(try fixture(bytes: truncated))
    }
  }

  func testPNGWithValidHeaderAndTrailerButNoIDATCannotReportSuccess() throws {
    let bytes = try pngBytes()
    var missingPixels = Data(bytes.prefix(33)) // Signature and complete, CRC-valid IHDR.
    missingPixels.append(contentsOf: bytes.suffix(12)) // Complete, CRC-valid IEND.
    // Hash, byte length, dimensions, signature and trailer all agree. Only real decoding detects
    // that this otherwise plausible PNG has no compressed pixels to return to the MCP client.
    assertInvalid(try fixture(bytes: missingPixels))
  }

  func testInvalidCompressedPixelsWithCorrectChunkCRCAndHashCannotReportSuccess() throws {
    var bytes = try pngBytes()
    // Keep the original 13-byte IDAT length and chunk type, but replace its zlib stream.
    bytes.replaceSubrange(41..<54, with: Data(repeating: 0, count: 13))
    bytes.replaceSubrange(54..<58, with: bigEndianBytes(crc32(Data(bytes[37..<54]))))
    // Recompute the image SHA too: CRC/hash-only validation must not accept broken pixel data.
    assertInvalid(try fixture(bytes: bytes))
  }

  func testWrongAdlerChecksumCannotReportSuccessEvenWithCorrectChunkCRCAndHash() throws {
    var bytes = try pngBytes()
    bytes[53] ^= 1 // Last byte of the zlib Adler-32 checksum inside the IDAT chunk.
    bytes.replaceSubrange(54..<58, with: bigEndianBytes(crc32(Data(bytes[37..<54]))))
    assertInvalid(try fixture(bytes: bytes))
  }

  func testCompleteZlibStreamsWithWrongScanlineLengthCannotReportSuccess() throws {
    for rawLength in [4, 6, 32_768] { // RGBA8 1 × 1 requires exactly 5 bytes including the filter.
      let bytes = rawPNG(Data(repeating: 0, count: rawLength))
      assertInvalid(try fixture(bytes: bytes))
    }
  }

  func testTrailingCompressedBytesCannotReportSuccess() throws {
    let original = try pngBytes()
    var idat = Data(original[41..<54])
    idat.append(0)
    var bytes = Data(original.prefix(33))
    bytes.append(pngChunk("IDAT", idat))
    bytes.append(contentsOf: original.suffix(12))
    assertInvalid(try fixture(bytes: bytes))
  }

  func testImagesExceedingEitherMaximumAxisCannotReportSuccess() throws {
    for (width, height) in [(16_385, 1), (1, 16_385)] {
      let bytes = try pngWithDimensions(width: width, height: height)
      assertInvalid(try fixture(bytes: bytes, width: width, height: height))
    }
  }

  func testImagesExceedingMaximumPixelCountCannotReportSuccess() throws {
    // Each axis is individually within 16,384, but their product exceeds 16,777,216.
    let width = 4_097
    let height = 4_096
    let bytes = try pngWithDimensions(width: width, height: height)
    assertInvalid(try fixture(bytes: bytes, width: width, height: height))
  }

  func testIncorrectWidthAndHeightCannotReportSuccess() throws {
    for (width, height) in [(0, 1), (-1, 1), (2, 1), (1, 0), (1, -1), (1, 2), (Int.max, 1)] {
      var image = try fixture()
      image.widthPixels = width
      image.heightPixels = height
      assertInvalid(image)
    }
  }

  func testIncorrectHashCannotReportSuccess() throws {
    var image = try fixture()
    image.sha256 = String(repeating: "0", count: 64)
    assertInvalid(image)
  }

  func testIncorrectOrOversizedByteLengthCannotReportSuccess() throws {
    for length in [-1, 0, 69, 71, 12 * 1_024 * 1_024 + 1] {
      var image = try fixture()
      image.byteLength = length
      assertInvalid(image)
    }
  }

  func testNonPNGContentTypeCannotReportSuccess() throws {
    var image = try fixture()
    image.mimeType = "image/jpeg"
    assertInvalid(image)
  }

  func testIncorrectSignatureOrHeaderCannotReportSuccessWithMatchingHash() throws {
    for offset in [0, 11, 12] {
      var bytes = try pngBytes()
      bytes[offset] ^= 1
      assertInvalid(try fixture(bytes: bytes))
    }
  }

  func testIncorrectPNGTrailerCannotReportSuccessWithMatchingHash() throws {
    var bytes = try pngBytes()
    bytes[bytes.count - 1] ^= 1
    assertInvalid(try fixture(bytes: bytes))
  }

  func testFailureRetainsExplicitMachineReadableErrorCodeAndRetryInformation() throws {
    let failure = AgentError(code: .permissionRequired, message: "Screen recording is not authorized.",
      retryAfterMilliseconds: 500, details: ["stage": .string("capture")])
    let result = MCPToolResult.failure(failure)
    let root = try XCTUnwrap(result.objectValue)
    XCTAssertEqual(root["isError"], .bool(true))
    let error = try XCTUnwrap(root["structuredContent"]?.objectValue?["error"]?.objectValue)
    XCTAssertEqual(error["code"], .string("PERMISSION_REQUIRED"))
    XCTAssertEqual(error["message"], .string(failure.message))
    XCTAssertEqual(error["retryAfterMilliseconds"], .number(500))
    XCTAssertEqual(error["details"], .object(["stage": .string("capture")]))
    guard case .array(let content)? = root["content"] else {
      return XCTFail("Failure must include a readable error block")
    }
    XCTAssertEqual(content.first?.objectValue?["type"], .string("text"))
    XCTAssertEqual(content.first?.objectValue?["text"],
      .string("[PERMISSION_REQUIRED] Screen recording is not authorized."))
  }

  private func pngBytes() throws -> Data {
    try XCTUnwrap(Data(base64Encoded: pngBase64))
  }

  private func fixture(bytes: Data? = nil, width: Int = 1, height: Int = 1) throws -> CaptureImage {
    let bytes = try bytes ?? pngBytes()
    return CaptureImage(widthPixels: width, heightPixels: height, scale: 1,
      sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
      byteLength: bytes.count, base64Data: bytes.base64EncodedString())
  }

  private func pngWithDimensions(width: Int, height: Int) throws -> Data {
    var bytes = try pngBytes()
    bytes.replaceSubrange(16..<20, with: bigEndianBytes(UInt32(width)))
    bytes.replaceSubrange(20..<24, with: bigEndianBytes(UInt32(height)))
    bytes.replaceSubrange(29..<33, with: bigEndianBytes(crc32(Data(bytes[12..<29]))))
    return bytes
  }

  /// Small, standards-conforming fixtures using a stored (uncompressed) DEFLATE block.
  /// No image framework or large decoded pixel buffer is needed to test each PNG sample format.
  private func rawPNG(_ raw: Data, width: Int = 1, height: Int = 1,
    depth: Int = 8, colorType: Int = 6, interlace: UInt8 = 0) -> Data
  {
    precondition(raw.count <= Int(UInt16.max))
    var header = bigEndianBytes(UInt32(width))
    header.append(bigEndianBytes(UInt32(height)))
    header.append(contentsOf: [UInt8(depth), UInt8(colorType), 0, 0, interlace])
    let length = UInt16(raw.count)
    let complement = ~length
    var compressed = Data([0x78, 0x01, 0x01,
      UInt8(truncatingIfNeeded: length), UInt8(truncatingIfNeeded: length >> 8),
      UInt8(truncatingIfNeeded: complement), UInt8(truncatingIfNeeded: complement >> 8)])
    compressed.append(raw)
    var a: UInt32 = 1
    var b: UInt32 = 0
    for byte in raw {
      a = (a + UInt32(byte)) % 65_521
      b = (b + a) % 65_521
    }
    compressed.append(bigEndianBytes((b << 16) | a))
    var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
    png.append(pngChunk("IHDR", header))
    if colorType == 3 { png.append(pngChunk("PLTE", Data([0, 0, 0, 255, 255, 255]))) }
    png.append(pngChunk("IDAT", compressed))
    png.append(pngChunk("IEND", Data()))
    return png
  }

  private func pngChunk(_ type: String, _ data: Data) -> Data {
    var body = Data(type.utf8)
    body.append(data)
    var chunk = bigEndianBytes(UInt32(data.count))
    chunk.append(body)
    chunk.append(bigEndianBytes(crc32(body)))
    return chunk
  }

  private func bigEndianBytes(_ value: UInt32) -> Data {
    Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) })
  }

  private func crc32(_ bytes: Data) -> UInt32 {
    var crc = UInt32.max
    for byte in bytes {
      crc ^= UInt32(byte)
      for _ in 0..<8 {
        crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB8_8320 : 0)
      }
    }
    return crc ^ UInt32.max
  }

  private func artifact(_ image: CaptureImage) -> CaptureArtifact {
    let capturedAt = Date(timeIntervalSince1970: 1_700_000_000)
    return CaptureArtifact(captureID: "capture-fixture", capturedAt: capturedAt,
      expiresAt: capturedAt.addingTimeInterval(600),
      screenFramePoints: RectValue(x: 0, y: 0, width: 1, height: 1),
      image: image, grantID: "grant-fixture")
  }

  private func assertInvalid(_ image: CaptureImage, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertThrowsError(try MCPImagePayload.validate(image), file: file, line: line) { error in
      guard let failure = error as? AgentError else {
        return XCTFail("Expected a structured AgentError, got \(error)", file: file, line: line)
      }
      XCTAssertEqual(failure.code, .internalError, file: file, line: line)
      XCTAssertEqual(failure.details?["reason"], .string("invalid_image_payload"), file: file, line: line)
      XCTAssertEqual(failure.details?["stage"], .string("image_delivery"), file: file, line: line)
      XCTAssertFalse(failure.message.isEmpty, file: file, line: line)
      let result = MCPToolResult.failure(failure)
      XCTAssertEqual(result.objectValue?["isError"], .bool(true), file: file, line: line)
      XCTAssertEqual(result.objectValue?["structuredContent"]?.objectValue?["error"]?.objectValue?["code"],
        .string("INTERNAL_ERROR"), file: file, line: line)
    }
    let capture = artifact(image)
    XCTAssertThrowsError(try MCPToolResult.success(capture, artifact: capture), file: file, line: line) { error in
      XCTAssertEqual((error as? AgentError)?.code, .internalError, file: file, line: line)
    }
  }
}
