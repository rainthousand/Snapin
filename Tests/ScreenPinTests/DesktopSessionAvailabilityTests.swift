import Foundation
import SnapinAgentProtocol
import XCTest

@testable import ScreenPin

final class DesktopSessionAvailabilityTests: XCTestCase {
  func testLockBitAcceptsBooleanAndExactSystemNumericValues() {
    for value: Any in [true, NSNumber(value: 1), NSNumber(value: Int32(1))] {
      XCTAssertEqual(DesktopSessionAvailability.lockedValue(value), true)
    }
    for value: Any in [false, NSNumber(value: 0), NSNumber(value: Int32(0))] {
      XCTAssertEqual(DesktopSessionAvailability.lockedValue(value), false)
    }
  }

  func testMissingAndUnexpectedLockValuesStayUnknown() {
    XCTAssertNil(DesktopSessionAvailability.lockedValue(nil))
    for value: Any in [NSNull(), "1", "true", "private user name", -1, 2, 0.5,
      Double.nan, Double.infinity, [true], ["CGSSessionScreenIsLocked": true]] {
      XCTAssertNil(DesktopSessionAvailability.lockedValue(value))
    }
  }

  func testOnlyScreenRequestsAreBlockedAndErrorContainsFixedRecovery() throws {
    let error = try XCTUnwrap(DesktopSessionAvailability.captureError(needsScreen: true,
      isScreenLocked: true))
    XCTAssertEqual(error.code, .unavailable)
    XCTAssertEqual(error.details, ["stage": .string("screen_capture"), "reason": .string("screen_session_locked")])
    XCTAssertTrue(error.message.contains("Unlock this Mac and retry"))
    XCTAssertFalse(error.message.contains("permission"))
    XCTAssertNil(DesktopSessionAvailability.captureError(needsScreen: false, isScreenLocked: true),
      "Editing an existing artifact does not require access to the live screen")
    XCTAssertNil(DesktopSessionAvailability.captureError(needsScreen: true, isScreenLocked: false))
    XCTAssertNil(DesktopSessionAvailability.captureError(needsScreen: true, isScreenLocked: nil),
      "Unknown session state must remain a ScreenCaptureKit decision")
  }

  func testEnabledLockedStatusIsNotReadyAndHasOnlyFixedDiagnostic() {
    let result = DesktopSessionAvailability.status(agentEnabled: true, isScreenLocked: true)
    XCTAssertEqual(result.broker, .stopped)
    XCTAssertEqual(result.diagnostics, ["screen_session_locked"])
  }

  func testDisabledConsentRemainsAuthoritativeRegardlessOfLockState() {
    for locked: Bool? in [true, false, nil] {
      let result = DesktopSessionAvailability.status(agentEnabled: false, isScreenLocked: locked)
      XCTAssertEqual(result.broker, .consentRequired)
      XCTAssertNil(result.diagnostics)
    }
  }

  func testUnknownOrUnlockedStatusRetainsCurrentBehavior() {
    for locked: Bool? in [false, nil] {
      let result = DesktopSessionAvailability.status(agentEnabled: true, isScreenLocked: locked)
      XCTAssertEqual(result.broker, .ready)
      XCTAssertNil(result.diagnostics)
    }
  }
}
