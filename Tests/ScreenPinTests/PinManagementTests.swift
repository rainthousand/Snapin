import AppKit
import XCTest
@testable import ScreenPin

final class PinManagementTests: XCTestCase {
  func testNewPinJoinsSoloWithoutRevealingPreviouslyHiddenPins() throws {
    let visible = UUID()
    let hidden = UUID()
    let added = UUID()
    let result = try XCTUnwrap(PinVisibilityPolicy.addingPin(added, to: Set([visible])))
    XCTAssertEqual(result, Set([visible, added]))
    XCTAssertFalse(result.contains(hidden))
  }

  func testCreatingPinOutsideSoloDoesNotInventGroupOrRestoreOtherPins() {
    let empty: Set<UUID>? = nil
    XCTAssertNil(PinVisibilityPolicy.addingPin(UUID(), to: empty))
  }

  func testMetadataUsesShortContentFreeTitles() {
    let item = PinManagementItem(id: UUID(), number: 3,
      size: CGSize(width: 320, height: 180), isVisible: true, isCurrent: false)
    XCTAssertEqual(item.title, "贴图 3 · 320 × 180")
  }

  func testHiddenStateIsDiscoverableWithoutOpeningAnImage() {
    let item = PinManagementItem(id: UUID(), number: 1,
      size: CGSize(width: 50, height: 60), isVisible: false, isCurrent: false)
    XCTAssertEqual(item.title, "贴图 1 · 50 × 60 · 已隐藏")
  }

  func testMalformedMetadataCannotOverflowDimensions() {
    let item = PinManagementItem(id: UUID(), number: 1,
      size: CGSize(width: .infinity, height: -.infinity), isVisible: true, isCurrent: false)
    XCTAssertEqual(item.title, "贴图 1 · 0 × 0")
  }

  @MainActor
  func testAttachIsIdempotentAndDoesNotReplaceExistingManagementActions() {
    _ = NSApplication.shared
    let menu = NSMenu(title: "管理贴图")
    let existing = NSMenuItem(title: "恢复所有贴图交互", action: nil, keyEquivalent: "")
    menu.addItem(existing)
    PinManagement.attach(to: menu)
    PinManagement.attach(to: menu)
    XCTAssertEqual(menu.items.filter { $0.identifier == PinManagement.menuIdentifier }.count, 1)
    XCTAssertTrue(menu.items.last === existing)
    XCTAssertNotNil(menu.items.first?.submenu?.delegate)
  }

  @MainActor
  func testEmptyMenuDoesNotHaveAnAction() {
    _ = NSApplication.shared
    let menu = NSMenu()
    PinManagement().populate(menu, items: [])
    XCTAssertEqual(menu.items.map(\.title), ["暂无贴图"])
    XCTAssertNil(menu.items.first?.action)
    XCTAssertEqual(menu.items.first?.isEnabled, false)
  }

  @MainActor
  func testRebuildingMenuRemovesClosedPinsAndMarksCurrentPin() {
    _ = NSApplication.shared
    let management = PinManagement()
    let menu = NSMenu()
    let first = PinManagementItem(id: UUID(), number: 1, size: CGSize(width: 40, height: 20),
      isVisible: true, isCurrent: false)
    let current = PinManagementItem(id: UUID(), number: 2, size: CGSize(width: 80, height: 40),
      isVisible: false, isCurrent: true)
    management.populate(menu, items: [first, current])
    XCTAssertEqual(menu.items.count, 2)
    XCTAssertEqual(menu.items.last?.state, .on)
    XCTAssertEqual(menu.items.first?.keyEquivalent, "", "Do not add conflicting shortcuts")
    management.populate(menu, items: [current])
    XCTAssertEqual(menu.items.count, 1)
    XCTAssertEqual(menu.items.first?.representedObject as? UUID, current.id)
  }

  @MainActor
  func testLocatingClosedPinDoesNotCreateAWindow() {
    _ = NSApplication.shared
    let before = Pin.count
    XCTAssertFalse(Pin.locate(UUID()))
    XCTAssertEqual(Pin.count, before)
  }
}
