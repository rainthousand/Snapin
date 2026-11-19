import AppKit
import XCTest

@testable import ScreenPin

final class FakeCancellation: OCRCancelling, @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var wasCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
  func cancel() {
    lock.lock()
    value = true
    lock.unlock()
  }
}

@MainActor
final class FakeOCR: OCRRecognizing {
  var callbacks: [@Sendable (Result<String, OCRFailure>) -> Void] = []
  var tokens: [FakeCancellation] = []
  func start(
    _ image: CGImage,
    completion: @escaping @Sendable (Result<String, OCRFailure>) -> Void
  ) -> any OCRCancelling {
    callbacks.append(completion)
    let token = FakeCancellation()
    tokens.append(token)
    return token
  }
}

@MainActor
func fixtureImage(text: Bool = false) throws -> CGImage {
  let context = try XCTUnwrap(
    CGContext(
      data: nil, width: 900, height: 240, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  context.setFillColor(NSColor.white.cgColor)
  context.fill(CGRect(x: 0, y: 0, width: 900, height: 240))
  if text {
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black,
    ]
    ("ScreenPin OCR 12345" as NSString).draw(at: CGPoint(x: 30, y: 150), withAttributes: attributes)
    ("中文识别测试" as NSString).draw(at: CGPoint(x: 30, y: 60), withAttributes: attributes)
    NSGraphicsContext.restoreGraphicsState()
  }
  return try XCTUnwrap(context.makeImage())
}

final class OCRRegressionTests: XCTestCase {
  func testPreferredOCRLanguagesAreDiscoveredOnlyOnce() throws {
    let cache = OCRLanguageCache()
    var queries = 0
    let discover: () throws -> [String] = {
      queries += 1
      return ["fr-FR", "en-US", "zh-Hans"]
    }
    XCTAssertEqual(try cache.preferredLanguages(supportedLanguages: discover), ["zh-Hans", "en-US"])
    XCTAssertEqual(try cache.preferredLanguages(supportedLanguages: discover), ["zh-Hans", "en-US"])
    XCTAssertEqual(queries, 1)
  }

  @MainActor
  func testClosesSelectionBeforeInvokingOCRAndRejectsDoubleSubmit() throws {
    _ = NSApplication.shared
    let image = try fixtureImage()
    var events: [String] = []
    let overlay = Overlay(
      image: NSImage(cgImage: image, size: CGSize(width: 450, height: 120)),
      cg: image, mode: .ocr, done: { events.append("selectionClosed") },
      recognize: { output in
        events.append("OCRStarted")
        XCTAssertEqual(output.width, 200)
        XCTAssertEqual(output.height, 80)
      })
    overlay.sel = CGRect(x: 10, y: 10, width: 100, height: 40)
    overlay.performOCR()
    overlay.performOCR()
    XCTAssertTrue(overlay.closed)
    XCTAssertEqual(events, ["selectionClosed", "OCRStarted"])
  }

  @MainActor
  func testCancelDropsLateSuccessAndNeverCopies() async throws {
    let fake = FakeOCR()
    let coordinator = OCRCoordinator(service: fake)
    var copied: [String] = []
    coordinator.onSuccess = { copied.append($0) }
    coordinator.start(try fixtureImage())
    coordinator.cancel()
    fake.callbacks[0](.success("must not copy"))
    try await Task.sleep(nanoseconds: 40_000_000)
    XCTAssertEqual(coordinator.state, .cancelled)
    XCTAssertTrue(fake.tokens[0].wasCancelled)
    XCTAssertTrue(copied.isEmpty)
  }

  @MainActor
  func testTimeoutDropsLateSuccessAndReleasesBusyState() async throws {
    let fake = FakeOCR()
    let coordinator = OCRCoordinator(service: fake, timeoutNanoseconds: 40_000_000)
    let timedOut = expectation(description: "timeout visible without a modal loop")
    var copied: [String] = []
    coordinator.onSuccess = { copied.append($0) }
    coordinator.onChange = { if $0 == .failed(.timeout) { timedOut.fulfill() } }
    coordinator.start(try fixtureImage())
    await fulfillment(of: [timedOut], timeout: 2)
    fake.callbacks[0](.success("too late"))
    try await Task.sleep(nanoseconds: 40_000_000)
    XCTAssertEqual(coordinator.state, .failed(.timeout))
    XCTAssertTrue(copied.isEmpty)
    XCTAssertTrue(fake.tokens[0].wasCancelled)
  }

  @MainActor
  func testNewRequestSupersedesOldRequest() async throws {
    let fake = FakeOCR()
    let completed = expectation(description: "latest result")
    let coordinator = OCRCoordinator(service: fake)
    var copied: [String] = []
    coordinator.onSuccess = {
      copied.append($0)
      completed.fulfill()
    }
    let image = try fixtureImage()
    coordinator.start(image)
    coordinator.start(image)
    fake.callbacks[0](.success("old"))
    fake.callbacks[1](.success("new"))
    await fulfillment(of: [completed], timeout: 2)
    XCTAssertEqual(coordinator.state, .succeeded("new"))
    XCTAssertEqual(copied, ["new"])
    XCTAssertTrue(fake.tokens[0].wasCancelled)
  }

  @MainActor
  func testErrorAndEmptyResultDoNotCopy() async throws {
    for result: Result<String, OCRFailure> in [
      .failure(.recognition("test failure")), .success(" \n"),
    ] {
      let fake = FakeOCR()
      let completed = expectation(description: "failure delivered")
      let coordinator = OCRCoordinator(service: fake)
      coordinator.onSuccess = { _ in XCTFail("Failure must not write clipboard") }
      coordinator.onChange = { if case .failed = $0 { completed.fulfill() } }
      coordinator.start(try fixtureImage())
      fake.callbacks[0](result)
      await fulfillment(of: [completed], timeout: 2)
      if case .failed = coordinator.state {} else { XCTFail("Expected non-busy error state") }
    }
  }

  @MainActor
  func testRealVisionReadsEnglishChineseAndMainQueueRemainsResponsive() async throws {
    let engine = VisionOCRService()
    let completed = expectation(description: "real on-device recognition")
    let heartbeat = expectation(description: "main queue remains responsive")
    let operation = engine.start(try fixtureImage(text: true)) { result in
      switch result {
      case .success(let text):
        XCTAssertTrue(text.contains("ScreenPin"), text)
        XCTAssertTrue(text.contains("12345"), text)
        XCTAssertTrue(text.contains("中文"), text)
      case .failure(let error): XCTFail(error.message)
      }
      completed.fulfill()
    }
    DispatchQueue.main.async { heartbeat.fulfill() }
    await fulfillment(of: [heartbeat], timeout: 1)
    await fulfillment(of: [completed], timeout: 25)
    operation.cancel()
  }

  @MainActor
  func testRealVisionBlankImageReturnsEmpty() async throws {
    let engine = VisionOCRService()
    let completed = expectation(description: "blank recognition")
    let operation = engine.start(try fixtureImage()) { result in
      XCTAssertEqual(result, .failure(.empty))
      completed.fulfill()
    }
    await fulfillment(of: [completed], timeout: 25)
    operation.cancel()
  }

  func testTextOrderingGroupsRowsThenSortsColumns() {
    let fragments = [
      TextFragment(text: "right", bounds: CGRect(x: 0.5, y: 0.81, width: 0.3, height: 0.1)),
      TextFragment(text: "bottom", bounds: CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1)),
      TextFragment(text: "left", bounds: CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1)),
    ]
    XCTAssertEqual(TextOrdering.join(fragments), "left right\nbottom")
  }
}
