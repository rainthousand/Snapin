import AppKit
import ImageIO
import XCTest
@testable import ScreenPin

/// Real encoders and a private pasteboard exercise the large/long-image delivery path.
/// This never reads or changes the user's general pasteboard or screenshot history.
final class DeliveryStressTests: XCTestCase {
  @MainActor
  func testLargeAndLongImageCopiesRemainLosslessWithOneGenerationPerExplicitCopy() async throws {
    let board = NSPasteboard(name: .init("SnapinDeliveryStress.\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    for (width, height) in [(3_072, 2_048), (1_024, 8_192)] {
      let image = try fixture(width: width, height: height)
      for _ in 0..<3 {
        let before = board.changeCount
        let prepared = await ImageClipboard.prepareTIFF(image)
        let data = try XCTUnwrap(prepared)
        XCTAssertTrue(ImageClipboard.commitPreparedTIFF(data, to: board))
        XCTAssertEqual(board.changeCount, before + 1)
        XCTAssertEqual(board.pasteboardItems?.count, 1)
        let pasted = try XCTUnwrap(board.data(forType: .tiff))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(pasted as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try assertPixels(decoded, equalTo: image)
        XCTAssertEqual(board.changeCount, before + 1,
          "Reading a copied image must not publish a second clipboard generation")
      }
    }
  }

  @MainActor
  func testLongPNGExportRoundTripsAndLeavesMainActorResponsive() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnapinDeliveryStress-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("long.png")
    let image = try fixture(width: 1_024, height: 8_192)
    var heartbeats = 0
    let heartbeat = Task { @MainActor in
      while !Task.isCancelled {
        heartbeats += 1
        try? await Task.sleep(for: .milliseconds(2))
      }
    }
    defer { heartbeat.cancel() }
    let data = try await ImageDelivery.preparePNG(image)
    let staged = try await ImageDelivery.stage(data, for: destination)
    XCTAssertGreaterThan(heartbeats, 0, "Encoding and staging must allow main-actor work")
    defer { staged.discard() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    try staged.commit(to: destination, authorize: {})
    staged.discard()
    let disk = try Data(contentsOf: destination)
    XCTAssertEqual(disk, data)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(disk as CFData, nil))
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    try assertPixels(decoded, equalTo: image)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["long.png"])
  }

  private func fixture(width: Int, height: Int) throws -> CGImage {
    let context = try bitmap(width: width, height: height)
    for y in stride(from: 0, to: height, by: 32) {
      let row = y / 32
      context.setFillColor(CGColor(red: CGFloat(row % 11) / 10,
        green: CGFloat(row % 7) / 6, blue: CGFloat(row % 5) / 4, alpha: 1))
      context.fill(CGRect(x: 0, y: y, width: width, height: min(32, height - y)))
      context.setFillColor(CGColor(gray: row % 2 == 0 ? 0 : 1, alpha: 1))
      context.fill(CGRect(x: row % (width - 12), y: y, width: 12, height: 12))
    }
    return try XCTUnwrap(context.makeImage())
  }

  private func assertPixels(_ decoded: CGImage, equalTo image: CGImage,
    file: StaticString = #filePath, line: UInt = #line) throws {
    XCTAssertEqual(decoded.width, image.width, file: file, line: line)
    XCTAssertEqual(decoded.height, image.height, file: file, line: line)
    let original = try normalizedPixels(image)
    let output = try normalizedPixels(decoded)
    // Compare all pixels, including every row of the long image, rather than just dimensions.
    XCTAssertTrue(output == original, "Encoded image changed or omitted pixels", file: file, line: line)
  }

  private func normalizedPixels(_ image: CGImage) throws -> Data {
    let context = try bitmap(width: image.width, height: image.height)
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
  }

  private func bitmap(width: Int, height: Int) throws -> CGContext {
    try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
  }
}
