import AppKit
import VisionKit
import XCTest
@testable import ScreenPin

@MainActor
final class PinTextSelectionTests: XCTestCase {
  private func fixture() throws -> (NSPanel, NSImageView, CGImage) {
    _ = NSApplication.shared
    let size = CGSize(width: 480, height: 100)
    let image = NSImage(size: size, flipped: false) { rect in
      NSColor.white.setFill()
      rect.fill()
      ("Snapin 921878 Important" as NSString).draw(at: CGPoint(x: 12, y: 36), withAttributes: [
        .foregroundColor: NSColor.black, .font: NSFont.systemFont(ofSize: 30)])
      return true
    }
    let view = NSImageView(frame: CGRect(origin: .zero, size: size))
    view.image = image
    view.imageScaling = .scaleAxesIndependently
    let panel = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.contentView = view
    return (panel, view, try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
  }

  func testLiveTextHitsAcrossZoomAndCopiesOnlyTheSelectedNumber() async throws {
    guard #available(macOS 14, *) else { throw XCTSkip("Copying native selection to a test pasteboard requires macOS 14") }
    try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text is unavailable on this Mac")
    let (window, view, image) = try fixture()
    let selection = PinTextSelection()
    defer { selection.stop() }
    let error: String? = await withCheckedContinuation { continuation in
      selection.start(in: view, image: image, onReady: { continuation.resume(returning: nil) },
        onUnavailable: { continuation.resume(returning: $0) })
    }
    XCTAssertNil(error)
    let overlay = try XCTUnwrap(selection.overlay)
    let board = NSPasteboard(name: .init("Snapin.PinText.\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    board.setString("untouched", forType: .string)
    XCTAssertFalse(selection.copySelectedText(to: board))
    XCTAssertEqual(board.string(forType: .string), "untouched")
    for scale: CGFloat in [1, 5, 0.5] {
      window.setContentSize(CGSize(width: 480 * scale, height: 100 * scale))
      view.layoutSubtreeIfNeeded()
      XCTAssertEqual(overlay.frame, view.bounds)
      let point = CGPoint(x: 143 * scale, y: 48 * scale)
      XCTAssertTrue(overlay.hasText(at: point))
      XCTAssertTrue(overlay.hasInteractiveItem(at: point))
      XCTAssertFalse(overlay.hasText(at: CGPoint(x: 460 * scale, y: 8 * scale)))
    }
    // At the current 50% zoom, double-click inside the number through AppKit's
    // hit target. Setting selectedRanges directly would bypass selection dispatch.
    let point = CGPoint(x: 80, y: 25)
    let hit = try XCTUnwrap(view.hitTest(point))
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try XCTUnwrap(NSEvent.mouseEvent(with: type,
        location: view.convert(point, to: nil), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 2, pressure: type == .leftMouseUp ? 0 : 1))
      if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
    }
    XCTAssertEqual(overlay.selectedText, "921878")
    let responder = try XCTUnwrap(window.firstResponder as? NSView)
    XCTAssertTrue(responder.isDescendant(of: overlay))
    XCTAssertTrue(responder.responds(to: #selector(NSText.copy(_:))))
    XCTAssertTrue(selection.copySelectedText(to: board))
    XCTAssertEqual(board.string(forType: .string), "921878")
    XCTAssertNil(board.data(forType: .tiff))
  }

  func testDismissalWhileLoadingDiscardsLateCallbackAndRestoresHitTesting() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    let (window, view, image) = try fixture()
    defer { withExtendedLifetime(window) {} }
    let started = expectation(description: "analysis started")
    let resumed = expectation(description: "stale analysis resumed")
    var release: CheckedContinuation<Void, Never>?
    let selection = PinTextSelection { _ in
      await withCheckedContinuation { continuation in
        release = continuation
        started.fulfill()
      }
      resumed.fulfill()
      throw CancellationError()
    }
    var callback = false
    let point = CGPoint(x: 30, y: 30)
    let normalHit = view.hitTest(point)
    selection.start(in: view, image: image, onReady: { callback = true },
      onUnavailable: { _ in callback = true })
    let hit = try XCTUnwrap(view.hitTest(point))
    XCTAssertFalse(hit === normalHit)
    await fulfillment(of: [started], timeout: 3)
    selection.stop()
    XCTAssertFalse(selection.isActive)
    XCTAssertTrue(view.hitTest(point) === normalHit)
    release?.resume()
    await fulfillment(of: [resumed], timeout: 3)
    await Task.yield()
    XCTAssertFalse(callback)
  }

  func testReentryJoinsPendingAnalysisAndCachedResultSkipsReadingPixelsUntilImageChanges() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    let (window, view, image) = try fixture()
    defer { withExtendedLifetime(window) {} }
    let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
    let started = expectation(description: "first analysis started")
    var release: CheckedContinuation<Void, Never>?
    var calls = 0
    var pixelReads = 0
    func pixels() -> CGImage? { pixelReads += 1; return image }
    let selection = PinTextSelection { _ in
      calls += 1
      if calls == 1 {
        await withCheckedContinuation { release = $0; started.fulfill() }
      }
      return analysis
    }
    defer { selection.invalidateImage() }
    var staleReady = false
    selection.start(in: view, image: pixels(), onReady: { staleReady = true },
      onUnavailable: { XCTFail($0) })
    await fulfillment(of: [started], timeout: 3)
    selection.stop()
    let joined = expectation(description: "new overlay got pending result")
    selection.start(in: view, image: pixels(), onReady: { joined.fulfill() },
      onUnavailable: { XCTFail($0) })
    release?.resume()
    await fulfillment(of: [joined], timeout: 3)
    XCTAssertFalse(staleReady)
    XCTAssertEqual(calls, 1)
    XCTAssertEqual(pixelReads, 1)
    selection.stop()
    var restored = false
    selection.start(in: view, image: pixels(), onReady: { restored = true },
      onUnavailable: { XCTFail($0) })
    XCTAssertTrue(restored)
    XCTAssertTrue(selection.overlay?.hasText(at: CGPoint(x: 143, y: 48)) == true)
    XCTAssertEqual(pixelReads, 1)
    selection.invalidateImage()
    let changed = expectation(description: "changed image was recognized")
    selection.start(in: view, image: pixels(), onReady: { changed.fulfill() },
      onUnavailable: { XCTFail($0) })
    await fulfillment(of: [changed], timeout: 3)
    XCTAssertEqual(calls, 2)
    XCTAssertEqual(pixelReads, 2)
  }

  func testChangedImageIgnoresOldSuccessfulCompletion() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    let (window, view, image) = try fixture()
    defer { withExtendedLifetime(window) {} }
    let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
    let started = expectation(description: "old analysis started")
    let finished = expectation(description: "old analysis returned")
    var release: CheckedContinuation<Void, Never>?
    var calls = 0
    let selection = PinTextSelection { _ in
      calls += 1
      if calls == 1 {
        await withCheckedContinuation { release = $0; started.fulfill() }
        finished.fulfill()
      }
      return analysis
    }
    defer { selection.invalidateImage() }
    selection.start(in: view, image: image, onReady: { XCTFail("Stale result made old overlay ready") },
      onUnavailable: { XCTFail($0) })
    await fulfillment(of: [started], timeout: 3)
    selection.invalidateImage()
    release?.resume()
    await fulfillment(of: [finished], timeout: 3)
    await Task.yield()
    XCTAssertFalse(selection.isActive)
    let replaced = expectation(description: "replacement image recognized")
    selection.start(in: view, image: image, onReady: { replaced.fulfill() }, onUnavailable: { XCTFail($0) })
    await fulfillment(of: [replaced], timeout: 3)
    XCTAssertEqual(calls, 2)
  }

  func testTimeoutAllowsRetryAndNeverReopensSelectionAfterLateFailure() async throws {
    try XCTSkipUnless(ImageAnalyzer.isSupported)
    let (window, view, image) = try fixture()
    defer { withExtendedLifetime(window) {} }
    let late = expectation(description: "timed out analysis returned")
    var release: CheckedContinuation<Void, Never>?
    var calls = 0
    let selection = PinTextSelection(timeout: .milliseconds(80)) { _ in
      calls += 1
      if calls == 1 {
        await withCheckedContinuation { release = $0 }
        late.fulfill()
      }
      throw CancellationError()
    }
    defer { selection.invalidateImage() }
    let timeout = expectation(description: "timeout reached")
    selection.start(in: view, image: image, onReady: { XCTFail("Unexpected recognition") },
      onUnavailable: { message in
        XCTAssertTrue(message.contains("超时"))
        timeout.fulfill()
      })
    await fulfillment(of: [timeout], timeout: 3)
    XCTAssertFalse(selection.isActive)
    let retry = expectation(description: "retry entered recognition")
    selection.start(in: view, image: image, onUnavailable: { message in
      XCTAssertTrue(message.contains("失败"))
      retry.fulfill()
    })
    release?.resume()
    await fulfillment(of: [retry, late], timeout: 3)
    XCTAssertEqual(calls, 2)
    XCTAssertFalse(selection.isActive)
  }
}
