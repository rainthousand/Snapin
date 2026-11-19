import AppKit
import XCTest
@testable import ScreenPin

final class LightweightOCRTests: XCTestCase {
  @MainActor
  func testFastOCRNeverDisplaysNoticeWindow() async throws {
    let notice = OCRNotice()
    var statuses: [OCRNoticeContent] = []
    notice.onStatusChange = { statuses.append($0) }
    notice.show(.recognizing, action: {})
    XCTAssertFalse(notice.panel.isVisible)
    notice.show(.copied)
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertFalse(notice.panel.isVisible)
    XCTAssertEqual(statuses, [.recognizing, .copied])
    notice.show(.hidden)
    XCTAssertEqual(statuses.last, .hidden)
  }

  @MainActor
  func testRefinedChromeIsNeutralAndNoticeControlsFit() throws {
    let size = CGSize(width: 300, height: 200)
    let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 200,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor(white: 0.2, alpha: 1).setFill()
    CGRect(origin: .zero, size: size).fill()
    SelectionChrome.outline(CGRect(x: 30, y: 30, width: 240, height: 140))
    NSGraphicsContext.restoreGraphicsState()
    let color = try XCTUnwrap(rep.colorAt(x: 30, y: 100)?.usingColorSpace(.deviceRGB))
    XCTAssertEqual(color.redComponent, color.blueComponent, accuracy: 0.01)
    XCTAssertEqual(color.redComponent, color.greenComponent, accuracy: 0.01)
    let notice = OCRNotice()
    notice.configure(.recognizing, hasAction: true)
    let root = try XCTUnwrap(notice.panel.contentView)
    for view in root.subviews { XCTAssertTrue(root.bounds.contains(view.frame)) }
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        root.appearance = NSAppearance(named: appearance)
        notice.configure(.failed(.empty), hasAction: true)
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: URL(fileURLWithPath: directory).appendingPathComponent("ocr-capsule-\(name).png"))
      }
    }
  }

  @MainActor
  func testSuccessCopiesExactTextOnceAndOnlySendsSmallNotice() async throws {
    let service = FakeOCR()
    var copied: [String] = []
    var notices: [OCRNoticeContent] = []
    let flow = OCRFlow(coordinator: OCRCoordinator(service: service),
      copyText: { copied.append($0); return true }, notify: { state, _ in notices.append(state) })
    flow.start(try fixtureImage())
    XCTAssertEqual(notices, [.recognizing])
    service.callbacks[0](.success("第一行\nsecond line"))
    for _ in 0..<100 where copied.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    XCTAssertEqual(copied, ["第一行\nsecond line"])
    XCTAssertEqual(notices, [.recognizing, .copied])
    service.callbacks[0](.success("late duplicate"))
    try await Task.sleep(for: .milliseconds(10))
    XCTAssertEqual(copied.count, 1)
  }

  @MainActor
  func testCancelAndFailureNeverWriteClipboardAndFailureCanReselect() async throws {
    let service = FakeOCR()
    var copied: [String] = []
    var notices: [OCRNoticeContent] = []
    var action: (() -> Void)?
    var reselected = false
    let flow = OCRFlow(coordinator: OCRCoordinator(service: service),
      copyText: { copied.append($0); return true },
      notify: { state, handler in notices.append(state); action = handler })
    flow.onReselect = { reselected = true }
    flow.start(try fixtureImage())
    action?()
    XCTAssertEqual(notices.last, .hidden)
    XCTAssertTrue(service.tokens[0].wasCancelled)
    service.callbacks[0](.success("cancelled result"))
    flow.start(try fixtureImage())
    service.callbacks[1](.failure(.empty))
    for _ in 0..<100 where notices.last != .failed(.empty) { try await Task.sleep(for: .milliseconds(1)) }
    XCTAssertEqual(notices.last, .failed(.empty))
    XCTAssertTrue(copied.isEmpty)
    action?()
    XCTAssertTrue(reselected)
    XCTAssertEqual(notices.last, .hidden)
  }

  @MainActor
  func testClipboardWriteFailureIsNotReportedAsSuccess() async throws {
    let service = FakeOCR()
    var notices: [OCRNoticeContent] = []
    let flow = OCRFlow(coordinator: OCRCoordinator(service: service), copyText: { _ in false },
      notify: { state, _ in notices.append(state) })
    flow.start(try fixtureImage())
    service.callbacks[0](.success("text"))
    for _ in 0..<100 where notices.last != .copyFailed { try await Task.sleep(for: .milliseconds(1)) }
    XCTAssertEqual(notices.last, .copyFailed)
  }

  @MainActor
  func testNoticeCannotTakeKeyboardFocusAndOCRSelectionCanRender() throws {
    let notice = OCRNotice()
    XCTAssertFalse(notice.panel.canBecomeKey)
    XCTAssertFalse(notice.panel.canBecomeMain)
    XCTAssertTrue(notice.panel.styleMask.contains(.nonactivatingPanel))
    let cg = try fixtureImage(text: true)
    let size = CGSize(width: 900, height: 240)
    let view = Overlay(image: NSImage(cgImage: cg, size: size), cg: cg, mode: .ocr, done: {})
    view.sel = CGRect(x: 20, y: 30, width: 700, height: 170)
    let window = CaptureWindow(screenFrame: view.bounds, overlay: view)
    view.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("ocr-selection.png"))
    }
    window.close()
  }
}
