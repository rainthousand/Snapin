import AppKit
import XCTest
@testable import ScreenPin

final class FirstUseGuidanceTests: XCTestCase {
  @MainActor
  private func withGuidance(_ body: (FirstUseGuidance, UserDefaults) throws -> Void) throws {
    let suite = "FirstUseGuidanceTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(FirstUseGuidance(defaults: defaults), defaults)
  }

  @MainActor
  func testPermissionHintAppearsBeforeShortcutAndDoesNotMarkItSeenByReading() throws {
    try withGuidance { guidance, _ in
      let hint = guidance.nextHint(screenPermissionGranted: false, captureShortcut: "⌘⇧2")
      XCTAssertEqual(hint?.topic, .screenPermission)
      XCTAssertFalse(guidance.hasSeen(.screenPermission))
      XCTAssertEqual(hint, guidance.nextHint(screenPermissionGranted: false, captureShortcut: "⌘⇧2"))
    }
  }

  @MainActor
  func testPermissionHintDoesNotRepeatAndShortcutWaitsForPermission() throws {
    try withGuidance { guidance, _ in
      guidance.markSeen(.screenPermission)
      XCTAssertNil(guidance.nextHint(screenPermissionGranted: false, captureShortcut: "⌘⇧2"))
      XCTAssertEqual(guidance.nextHint(screenPermissionGranted: true, captureShortcut: "⌘⇧2")?.text,
        "按 ⌘⇧2 随时截图")
    }
  }

  @MainActor
  func testDisabledShortcutDoesNotOfferNonexistentBinding() throws {
    try withGuidance { guidance, _ in
      XCTAssertNil(guidance.nextHint(screenPermissionGranted: true, captureShortcut: nil))
      XCTAssertNil(guidance.nextHint(screenPermissionGranted: true, captureShortcut: ""))
      XCTAssertEqual(guidance.nextHint(screenPermissionGranted: true, captureShortcut: "⌃⌥S")?.text,
        "按 ⌃⌥S 随时截图")
    }
  }

  @MainActor
  func testSeenStateSurvivesControllerRecreationAndTopicsStayIndependent() throws {
    try withGuidance { guidance, defaults in
      guidance.markSeen(.screenPermission)
      let restored = FirstUseGuidance(defaults: defaults)
      XCTAssertTrue(restored.hasSeen(.screenPermission))
      XCTAssertFalse(restored.hasSeen(.captureShortcut))
      restored.markSeen(.captureShortcut)
      XCTAssertNil(restored.nextHint(screenPermissionGranted: true, captureShortcut: "⌘⇧2"))
    }
  }

  @MainActor
  func testInstallingDoesNotReadPermissionOrStartAnyGuidance() throws {
    _ = NSApplication.shared
    try withGuidance { guidance, _ in
      let menu = NSMenu()
      var permissionReads = 0
      guidance.install(in: menu, captureShortcut: { "⌘⇧2" }, hasPermission: {
        permissionReads += 1
        return true
      })
      XCTAssertEqual(permissionReads, 0)
      XCTAssertTrue(menu.items.isEmpty)
      XCTAssertFalse(guidance.hasSeen(.captureShortcut))
    }
  }

  @MainActor
  func testHintIsInlineOneTimeAndRemovedOnCloseWithoutTouchingActions() throws {
    _ = NSApplication.shared
    try withGuidance { guidance, _ in
      let menu = NSMenu()
      let action = NSMenuItem(title: "截图", action: nil, keyEquivalent: "")
      menu.addItem(action)
      guidance.install(in: menu, captureShortcut: { "⌘⇧2" }, hasPermission: { true })
      guidance.menuWillOpen(menu)
      XCTAssertEqual(menu.items.count, 2)
      XCTAssertEqual(menu.items.first?.title, "按 ⌘⇧2 随时截图")
      XCTAssertEqual(menu.items.first?.isEnabled, false)
      XCTAssertTrue(guidance.hasSeen(.captureShortcut))
      guidance.menuDidClose(menu)
      XCTAssertEqual(menu.items.count, 1)
      XCTAssertTrue(menu.items.first === action)
      guidance.menuWillOpen(menu)
      XCTAssertEqual(menu.items.count, 1)
    }
  }
}
