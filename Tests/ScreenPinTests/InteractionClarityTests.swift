import AppKit
import Carbon
import XCTest
@testable import ScreenPin

final class InteractionClarityTests: XCTestCase {
  func testShortcutGroupsContainEveryOptionalActionExactlyOnce() {
    let actions = ShortcutAction.settingsGroups.flatMap { $0.1 }
    XCTAssertEqual(actions.count, ShortcutAction.allCases.count)
    XCTAssertEqual(Set(actions), Set(ShortcutAction.allCases))
    XCTAssertEqual(Array(actions.prefix(4)), [.capture, .ocr, .colorPicker, .scrollCapture])
  }
  @MainActor
  func testNestedMenuItemsRemainReachableForShortcutUpdates() {
    let menu = NSMenu()
    let parent = NSMenuItem(title: "更多截图", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    let item = NSMenuItem(title: "使用上次选区", action: nil, keyEquivalent: "")
    submenu.addItem(item); parent.submenu = submenu; menu.addItem(parent)
    XCTAssertTrue(menu.actionItems.contains { $0 === item })
    XCTAssertEqual(KeyboardShortcut.capture.menuKey, "2")
    XCTAssertEqual(KeyboardShortcut.capture.menuModifiers, [.command, .shift])
  }
  @MainActor
  func testLongCaptureHasOnlyFinishAndCancelAndStaysTopRight() {
    let view = ScrollPreviewView()
    XCTAssertLessThanOrEqual(view.frame.width, 128)
    let buttons = view.subviews.compactMap { $0 as? NSButton }
    XCTAssertEqual(buttons.count, 2)
    XCTAssertTrue(buttons.allSatisfy { view.bounds.contains($0.frame) })
    XCTAssertFalse(view.finishButton.isEnabled, "No output before first live frame")
    let screen = CGRect(x: -1440, y: 100, width: 1440, height: 900)
    let frame = ScrollPreviewGeometry.frame(selection: screen, screen: screen,
      size: ScrollPreviewView.preferredSize)
    XCTAssertTrue(screen.contains(frame))
    XCTAssertGreaterThan(frame.midX, screen.midX)
    XCTAssertGreaterThan(frame.midY, screen.midY)
  }
}
