import AppKit
import XCTest
@testable import ScreenPin

final class ScrollAccessibilityTests: XCTestCase {
  @MainActor
  func testOnlyActionableHUDIsAnUnignoredAccessibilityWindow() {
    _ = NSApplication.shared
    let bounds = CGRect(origin: .zero, size: ScrollPreviewView.preferredSize)
    let hud = ScrollPreviewPanel(contentRect: bounds,
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let outline = ScrollRegionPanel(contentRect: CGRect(x: 0, y: 0, width: 620, height: 478),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    hud.isReleasedWhenClosed = false; outline.isReleasedWhenClosed = false
    defer { hud.close(); outline.close() }
    let decoration = ScrollRegionView(frame: outline.contentLayoutRect)
    outline.contentView = decoration

    XCTAssertFalse(outline.isAccessibilityElement())
    XCTAssertTrue(outline.accessibilityChildren()?.isEmpty == true)
    XCTAssertFalse(decoration.isAccessibilityElement())
    XCTAssertFalse(outline.canBecomeKey)
    XCTAssertFalse(outline.canBecomeMain)
    let exposed = NSAccessibility.unignoredChildren(from: [outline, hud])
    XCTAssertEqual(exposed.count, 1, "The pure outline must not compete with the actionable HUD")
    XCTAssertTrue((exposed.first as AnyObject?) === hud)
    XCTAssertEqual(hud.title, "Snapin · 长截图")
    XCTAssertEqual(hud.accessibilityTitle(), "Snapin · 长截图")
    XCTAssertEqual(hud.accessibilityIdentifier(), "snapin.scroll.preview-window")
    XCTAssertEqual(hud.accessibilityRole(), .window)
    XCTAssertEqual(hud.accessibilitySubrole(), .floatingWindow)
    XCTAssertFalse(hud.canBecomeKey)
    XCTAssertFalse(hud.canBecomeMain)
    XCTAssertEqual(hud.contentLayoutRect.size, ScrollPreviewView.preferredSize)
  }

  @MainActor
  func testHUDControlsExposeNamedActionsAndLiveProgressWithoutChangingVisibleText() throws {
    _ = NSApplication.shared
    let view = ScrollPreviewView()
    XCTAssertEqual(view.accessibilityIdentifier(), "snapin.scroll.preview")
    XCTAssertEqual(view.accessibilityRole(), .group)
    XCTAssertEqual(view.finishButton.title, "完成")
    XCTAssertEqual(view.cancelButton.imagePosition, .imageOnly)
    for (control, id, label) in [
      (view.progress as NSView, "snapin.scroll.progress", "长截图进度"),
      (view.status as NSView, "snapin.scroll.status", "采集状态"),
      (view.finishButton as NSView, "snapin.scroll.finish", "完成长截图"),
      (view.cancelButton as NSView, "snapin.scroll.cancel", "取消长截图"),
    ] {
      XCTAssertEqual(control.accessibilityIdentifier(), id)
      XCTAssertEqual(control.accessibilityLabel(), label)
    }
    XCTAssertFalse(view.finishButton.isEnabled)
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 240, height: 600), scale: 1))
    view.update(image: image, viewportHeight: 300, documentHeight: 600)
    XCTAssertEqual(view.progress.accessibilityValue(), "已截 2.0 屏")
    view.status.stringValue = "采集已停止\n可完成已有内容"
    XCTAssertEqual(view.status.accessibilityValue(), view.status.stringValue)
    XCTAssertTrue(view.finishButton.isEnabled)
    XCTAssertTrue(view.finishButton.refusesFirstResponder)
    XCTAssertTrue(view.cancelButton.refusesFirstResponder)
    let children = try XCTUnwrap(view.accessibilityChildren())
    for control in [view.progress, view.status, view.finishButton, view.cancelButton] as [NSView] {
      XCTAssertTrue(children.contains { ($0 as AnyObject) === control })
    }
  }
}
