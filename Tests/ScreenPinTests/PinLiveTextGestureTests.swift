import AppKit
import VisionKit
import XCTest

@testable import ScreenPin

@MainActor
final class PinLiveTextGestureTests: XCTestCase {
  private func key(_ characters: String, code: UInt16, in panel: NSWindow,
    modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws -> NSEvent
  {
    try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
      context: nil, characters: characters, charactersIgnoringModifiers: characters,
      isARepeat: repeated, keyCode: code))
  }

  private func overlay(on pin: PinView) -> ImageAnalysisOverlayView? {
    pin.subviews.flatMap(\.subviews).compactMap { $0 as? ImageAnalysisOverlayView }.first
  }

  // Native text tracking consumes subsequent mouse events from the AppKit event queue.
  // Calling mouseDragged directly would skip that behavior. All events target this test panel.
  private func drag(from start: CGFloat, to end: CGFloat, in panel: PinPanel) throws {
    let dragTypes: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
    let now = ProcessInfo.processInfo.systemUptime
    var events: [NSEvent] = []
    for step in 0...14 {
      let type: NSEvent.EventType = step == 0 ? .leftMouseDown : (step == 14 ? .leftMouseUp : .leftMouseDragged)
      let x = start + (end - start) * CGFloat(min(step, 13)) / 13
      let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 50),
        modifierFlags: [], timestamp: now + Double(step) * 0.02, windowNumber: panel.windowNumber,
        context: nil, eventNumber: 31, clickCount: 1, pressure: step == 14 ? 0 : 1))
      events.append(event)
    }
    for event in events.reversed() { NSApp.postEvent(event, atStart: true) }
    while let next = NSApp.nextEvent(matching: dragTypes, until: .distantPast, inMode: .default, dequeue: false),
      next.windowNumber == panel.windowNumber,
      let event = NSApp.nextEvent(matching: dragTypes, until: .distantPast, inMode: .default, dequeue: true) {
      NSApp.sendEvent(event)
    }
  }

  func testRepeatTThenDragAndCopySelectedWordsWithEscapeReturningToSamePin() async throws {
    guard #available(macOS 14, *) else { throw XCTSkip("Private pasteboard requires the selectedText API") }
    try XCTSkipUnless(ImageAnalyzer.isSupported, "Live Text unavailable on this Mac")
    _ = NSApplication.shared
    let frame = CGRect(x: -18000, y: -18000, width: 480, height: 100)
    let font = NSFont.systemFont(ofSize: 30)
    let image = NSImage(size: frame.size, flipped: false) { bounds in
      NSColor.white.setFill()
      bounds.fill()
      ("Snapin 921878 Important" as NSString).draw(at: CGPoint(x: 12, y: 36),
        withAttributes: [.font: font, .foregroundColor: NSColor.black])
      return true
    }
    let board = NSPasteboard(name: .init("Snapin.Gesture.\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let pin = PinView(image: image, textPasteboard: board)
    let panel = PinPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = pin
    defer { panel.close() }
    XCTAssertTrue(panel.makeFirstResponder(pin))

    let enter = try key("t", code: 17, in: panel)
    let repeatT = try key("t", code: 17, in: panel, repeated: true)
    panel.sendEvent(enter)
    let selection = try XCTUnwrap(overlay(on: pin))
    panel.sendEvent(enter)
    panel.sendEvent(repeatT)
    XCTAssertTrue(overlay(on: pin) === selection)
    // WindowServer must know this nonactivating, offscreen window for queued mouse tracking.
    panel.orderBack(nil)

    let timeLimit = ContinuousClock.now + .seconds(16)
    while !selection.hasText(at: CGPoint(x: 143, y: 48)) && ContinuousClock.now < timeLimit {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(selection.hasText(at: CGPoint(x: 143, y: 48)))
    let start = 12 + ("Snapin " as NSString).size(withAttributes: [.font: font]).width
    let end = start + ("921878 Important" as NSString).size(withAttributes: [.font: font]).width
    try drag(from: start + 1, to: end - 1, in: panel)
    XCTAssertEqual(selection.selectedText, "921878 Important")
    panel.sendEvent(enter)
    panel.sendEvent(repeatT)
    XCTAssertEqual(selection.selectedText, "921878 Important")
    XCTAssertTrue(panel.performKeyEquivalent(with: try key("c", code: 8, in: panel, modifiers: .command)))
    XCTAssertEqual(board.string(forType: .string), "921878 Important")
    XCTAssertNil(board.data(forType: .tiff))

    panel.sendEvent(try key("\u{1b}", code: 53, in: panel))
    XCTAssertFalse(pin.isSelectingText)
    XCTAssertTrue(panel.isVisible)
    XCTAssertTrue(panel.contentView === pin)
    XCTAssertTrue(panel.firstResponder === pin)
  }
}
