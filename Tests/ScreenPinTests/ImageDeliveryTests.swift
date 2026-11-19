import AppKit
import ImageIO
import XCTest
@testable import ScreenPin

private final class DeliveryPreparationGate: @unchecked Sendable {
  private let lock = NSLock()
  private let release = DispatchSemaphore(value: 0)
  private var started = 0
  var count: Int { lock.lock(); defer { lock.unlock() }; return started }
  func prepare() -> Data {
    lock.lock(); started += 1; lock.unlock()
    release.wait()
    return Data([1])
  }
  func resume() { release.signal() }
}

private actor PinDeliveryProbe {
  private var waiting: [CheckedContinuation<Data?, Never>] = []
  private(set) var calls = 0
  func prepare(_ image: CGImage) async -> Data? {
    calls += 1
    return await withCheckedContinuation { waiting.append($0) }
  }
  func resolve() { waiting.removeFirst().resume(returning: Data([1])) }
}

final class ImageDeliveryTests: XCTestCase {
  @MainActor
  func testPreparationIsOffMainActorAndCancelledNativeWorkKeepsItsBudgetSlot() async throws {
    let gate = DeliveryPreparationGate()
    let first = Task {
      try await ImageDelivery.prepareValue { _ = gate.prepare(); return 7 }
    }
    let second = Task { try await ImageDelivery.prepare { gate.prepare() } }
    defer { gate.resume(); gate.resume() }
    try await waitFor { gate.count == 2 }
    first.cancel()
    do {
      _ = try await ImageDelivery.prepare { Data([2]) }
      XCTFail("Cancelled native work must still occupy its bounded slot until it exits")
    } catch ImageDeliveryError.busy { }
    gate.resume(); gate.resume()
    do { _ = try await first.value; XCTFail("A cancelled preparation cannot return usable bytes") }
    catch is CancellationError { }
    _ = try await second.value
    let offMain = try await ImageDelivery.prepare {
      Data([Thread.isMainThread ? 0 : 1])
    }
    XCTAssertEqual(offMain, Data([1]))
  }

  func testBackgroundPNGPreparationPreservesPixelsAndSupportsPresentation() async throws {
    let image = try fixture()
    let original = try await ImageDelivery.preparePNG(image)
    let decorated = try await ImageDelivery.preparePNG(image,
      presentation: .init(padding: 4, cornerRadius: 2, shadowRadius: 3, background: .light))
    let source = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
    let styled = try XCTUnwrap(CGImageSourceCreateWithData(decorated as CFData, nil))
    XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.png")
    XCTAssertEqual(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width, image.width)
    XCTAssertEqual(CGImageSourceCreateImageAtIndex(styled, 0, nil)?.width, image.width + 14)
  }

  @MainActor
  func testPrivateStagingDoesNotTouchDestinationBeforeLiveAuthorization() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("image.png")
    let original = Data("existing content".utf8)
    try original.write(to: destination)
    let staged = try await ImageDelivery.stage(Data("new content".utf8), for: destination)
    defer { staged.discard() }
    let attributes = try FileManager.default.attributesOfItem(atPath: staged.file.path)
    let directoryAttributes = try FileManager.default.attributesOfItem(atPath: staged.directory.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    XCTAssertEqual(try Data(contentsOf: destination), original)
    XCTAssertThrowsError(try staged.commit(to: destination) { throw CancellationError() })
    XCTAssertEqual(try Data(contentsOf: destination), original)
  }

  @MainActor
  func testOperationIgnoresReentryAndRejectsLateCompletionAfterInvalidation() {
    let operation = ImageDeliveryOperation()
    let first = operation.begin()!
    XCTAssertNil(operation.begin())
    var cancellations = 0
    operation.onCancel = { cancellations += 1 }
    operation.invalidate()
    XCTAssertFalse(operation.isCurrent(first))
    XCTAssertEqual(cancellations, 1)
    let second = operation.begin()!
    operation.finish(first)
    XCTAssertTrue(operation.isCurrent(second), "An older completion cannot unlock a newer action")
    operation.finish(second)
    XCTAssertNotNil(operation.begin())
  }

  @MainActor
  func testAlreadyCancelledStagingDoesNotCreateAnyExportArtifacts() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("never-export.png")
    let task = Task { try await ImageDelivery.stage(Data([1]), for: destination) }
    task.cancel()
    do { _ = try await task.value; XCTFail("Cancelled staging must not export anything") }
    catch is CancellationError { }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
  }

  @MainActor
  func testGenericPreparationDiscardsProducedStagingWhenCancelledDuringNativeWork() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("never-export.png")
    let gate = DeliveryPreparationGate()
    defer { gate.resume() }
    let task = Task {
      try await ImageDelivery.prepareValue({
        let staged = try AgentDeliveryFile.stage(Data([1]), for: destination)
        _ = gate.prepare() // Simulate non-interruptible native work after producing a resource.
        return staged
      }, discardOnCancellation: { $0.discard() })
    }
    try await waitFor { gate.count == 1 }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    task.cancel()
    gate.resume()
    do {
      let unexpected = try await task.value
      unexpected.discard()
      XCTFail("Cancelled generic preparation cannot hand out a staged resource")
    } catch is CancellationError { }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
  }

  @MainActor
  func testPinnedImageRepeatedCopyCommitsOnlyOnceAndLeavesWindowOpen() async throws {
    _ = NSApplication.shared
    let (view, panel) = try pin()
    defer { panel.close() }
    let probe = PinDeliveryProbe()
    var commits = 0
    view.prepareCopyImage = { await probe.prepare($0) }
    view.commitCopyImage = { _ in commits += 1; return true }
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    for _ in 0..<10 { view.copyImage() }
    await probe.resolve()
    try await waitFor { commits == 1 }
    XCTAssertNotNil(view.window)
    let calls = await probe.calls
    XCTAssertEqual(calls, 1)
  }

  @MainActor
  func testPinCloseOrImageChangeDiscardsAnAlreadyRunningCopy() async throws {
    for closeWindow in [false, true] {
      let (view, panel) = try pin()
      defer { panel.close() }
      let probe = PinDeliveryProbe()
      var commits = 0
      view.prepareCopyImage = { await probe.prepare($0) }
      view.commitCopyImage = { _ in commits += 1; return true }
      view.copyImage()
      try await waitFor { await probe.calls == 1 }
      if closeWindow { panel.close() } else { view.rotateRight() }
      await probe.resolve()
      for _ in 0..<10 { try await Task.sleep(for: .milliseconds(1)) }
      XCTAssertEqual(commits, 0)
    }
  }

  @MainActor
  func testPreparedPNGIsASingleConcreteClipboardItem() throws {
    let board = NSPasteboard(name: .init("ImageDelivery.\(UUID())"))
    defer { board.releaseGlobally() }
    let image = try fixture()
    let bytes = try ImageEncoding.png(image)
    board.clearContents()
    board.setString("previous content", forType: .string)
    let before = board.changeCount
    XCTAssertTrue(ImageClipboard.commitPreparedPNG(bytes, to: board))
    XCTAssertEqual(board.changeCount, before + 1)
    XCTAssertEqual(board.pasteboardItems?.count, 1)
    // macOS may expose TIFF/legacy PNG conversions for the concrete PNG item. They are
    // system-derived representations, not extra app writes or additional clipboard items.
    XCTAssertTrue(board.types?.contains(.png) == true)
    XCTAssertEqual(board.data(forType: .png), bytes)
    XCTAssertNil(board.string(forType: .fileURL))
    XCTAssertNil(board.string(forType: .string))
    let pasted = try XCTUnwrap(NSImage(pasteboard: board))
    let pastedPixels = try XCTUnwrap(pasted.cgImage(forProposedRect: nil, context: nil, hints: nil))
    XCTAssertEqual(pastedPixels.width, image.width)
    XCTAssertEqual(pastedPixels.height, image.height)
    XCTAssertEqual(board.changeCount, before + 1,
      "Reading macOS-derived formats must not result in another app clipboard generation")
    let beforeEmptyCommit = board.changeCount
    XCTAssertFalse(ImageClipboard.commitPreparedPNG(Data(), to: board))
    XCTAssertEqual(board.changeCount, beforeEmptyCommit, "An invalid result must not erase the clipboard")
  }

  @MainActor
  private func pin() throws -> (PinView, PinPanel) {
    let image = try fixture()
    let view = PinView(image: NSImage(cgImage: image, size: NSSize(width: 40, height: 30)))
    let panel = PinPanel(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    return (view, panel)
  }

  private func fixture() throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 30,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try XCTUnwrap(context.makeImage())
  }

  @MainActor
  private func waitFor(_ condition: @escaping @MainActor () async -> Bool) async throws {
    for _ in 0..<500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("Image delivery did not settle")
  }
}
