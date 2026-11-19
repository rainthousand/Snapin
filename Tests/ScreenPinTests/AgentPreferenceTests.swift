import XCTest
@testable import ScreenPin

final class AgentPreferenceTests: XCTestCase {
  @MainActor
  func testAgentCaptureIsOptInAndPersists() throws {
    let suite = "AgentPreferenceTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = AppPreferences(defaults: defaults)

    XCTAssertFalse(preferences.agentCaptureEnabled)
    preferences.agentCaptureEnabled = true
    XCTAssertTrue(AppPreferences(defaults: defaults).agentCaptureEnabled)
    preferences.agentCaptureEnabled = false
    XCTAssertFalse(AppPreferences(defaults: defaults).agentCaptureEnabled)
  }

  @MainActor
  func testLastCaptureIsMemoryOnlyAndReplaceable() throws {
    let first = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 80, height: 40), scale: 1))
    let second = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 120, height: 60), scale: 1))
    AgentLastCapture.shared.clear()
    XCTAssertNil(AgentLastCapture.shared.snapshot())
    AgentLastCapture.shared.update(first, capturedAt: Date(timeIntervalSince1970: 1))
    XCTAssertEqual(AgentLastCapture.shared.snapshot()?.image.width, 80)
    AgentLastCapture.shared.update(second, capturedAt: Date(timeIntervalSince1970: 2))
    XCTAssertEqual(AgentLastCapture.shared.snapshot()?.image.width, 120)
    XCTAssertEqual(AgentLastCapture.shared.snapshot()?.capturedAt, Date(timeIntervalSince1970: 2))
    AgentLastCapture.shared.clear()
  }
}
