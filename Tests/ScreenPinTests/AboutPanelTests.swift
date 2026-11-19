import AppKit
import XCTest

@testable import ScreenPin

final class AboutPanelTests: XCTestCase {
  @MainActor
  func testOptionsKeepIdentityVersionAndCreditsConcise() throws {
    let bundle = Bundle.main
    let options = AboutPanel.options(bundle: bundle)

    XCTAssertEqual(options[.applicationName] as? String, "Snapin")
    XCTAssertEqual(
      options[.applicationVersion] as? String,
      bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")
    if let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      !build.isEmpty
    {
      XCTAssertEqual(options[.version] as? String, build)
    }

    let credits = try XCTUnwrap(options[.credits] as? NSAttributedString)
    XCTAssertEqual(AboutPanel.author, "@Alvin")
    XCTAssertTrue(credits.string.contains("@Alvin"))
    XCTAssertLessThanOrEqual(credits.string.count, 40)
    XCTAssertLessThanOrEqual(credits.string.components(separatedBy: .newlines).count, 3)
    XCTAssertFalse(credits.string.contains("快捷键"))
    XCTAssertFalse(credits.string.contains("使用说明"))
    XCTAssertFalse(credits.string.contains("版权所有"))
  }

  @MainActor
  func testAboutPanelIsSingletonAndItsCriticalControlsStayInsideContent() throws {
    let window = try showAboutWindow()
    defer { window.close() }

    AboutPanel.show()
    drainAppKitEvents()
    let secondWindow = try XCTUnwrap(aboutWindow())
    XCTAssertTrue(window === secondWindow, "Repeated About actions should reuse the native panel")

    let content = try XCTUnwrap(window.contentView)
    let criticalControls = descendants(of: content).filter {
      $0 is NSTextField || $0 is NSImageView || $0 is NSButton
    }
    XCTAssertFalse(criticalControls.isEmpty)
    for control in criticalControls where !control.isHidden {
      let frameInContent = control.convert(control.bounds, to: content)
      XCTAssertTrue(
        content.bounds.contains(frameInContent),
        "\(type(of: control)) overflows the About panel content: \(frameInContent)")
    }
  }

  @MainActor
  func testAboutPanelUsesNativeCloseInteraction() throws {
    let window = try showAboutWindow()
    XCTAssertTrue(window.styleMask.contains(.closable))
    let closeButton = try XCTUnwrap(window.standardWindowButton(.closeButton))
    XCTAssertFalse(closeButton.isHidden)
    XCTAssertTrue(closeButton.isEnabled)

    window.performClose(nil)
    drainAppKitEvents()
    XCTAssertFalse(window.isVisible)
  }

  @MainActor
  private func showAboutWindow() throws -> NSWindow {
    _ = NSApplication.shared
    AboutPanel.show()
    drainAppKitEvents()
    let windows = NSApp.windows.map { "title=\($0.title), visible=\($0.isVisible), style=\($0.styleMask.rawValue)" }
    return try XCTUnwrap(
      aboutWindow(), "The native Snapin About panel should be visible. Windows: \(windows)")
  }

  @MainActor
  private func aboutWindow() -> NSWindow? {
    NSApp.windows.first {
      $0.isVisible
        && $0.styleMask.contains(.titled)
        && $0.standardWindowButton(.closeButton) != nil
    }
  }

  @MainActor
  private func drainAppKitEvents() {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
  }

  @MainActor
  private func descendants(of view: NSView) -> [NSView] {
    view.subviews + view.subviews.flatMap(descendants(of:))
  }
}
