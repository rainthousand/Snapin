import AppKit
import XCTest

@testable import ScreenPin

final class StartupPerformanceTests: XCTestCase {
  @MainActor
  func testAppDefersCaptureControllerUntilFirstCaptureUse() {
    _ = NSApplication.shared
    let app = App()

    XCTAssertFalse(app.isCaptureControllerLoaded)
    _ = app.capture
    XCTAssertTrue(app.isCaptureControllerLoaded)
  }
}
