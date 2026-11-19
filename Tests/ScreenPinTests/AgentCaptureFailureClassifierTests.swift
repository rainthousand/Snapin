import Foundation
import ScreenCaptureKit
import XCTest
@testable import ScreenPin

final class AgentCaptureFailureClassifierTests: XCTestCase {
  func testUserDeniedIsPermissionFailureNotMissingAgentConsent() {
    let error = NSError(domain: SCStreamErrorDomain, code: -3801,
      userInfo: [NSLocalizedDescriptionKey: "private window title must not be returned"])
    let result = AgentCaptureFailureClassifier.classify(error)
    XCTAssertEqual(result?.code, .permissionRequired)
    XCTAssertEqual(result?.details?["stage"], .string("screen_capture"))
    XCTAssertFalse(result?.message.contains("private window") ?? true)
  }

  func testFrameworkFailureIsUnavailableWithoutLeakingErrorPayload() {
    let error = NSError(domain: SCStreamErrorDomain, code: -3802,
      userInfo: [NSLocalizedDescriptionKey: "private pixels"])
    let result = AgentCaptureFailureClassifier.classify(error)
    XCTAssertEqual(result?.code, .unavailable)
    XCTAssertEqual(result?.details?["frameworkCode"], .number(-3802))
    XCTAssertFalse(result?.message.contains("private pixels") ?? true)
  }

  func testUnrelatedErrorsAreNotMisreportedAsScreenPermissionFailures() {
    XCTAssertNil(AgentCaptureFailureClassifier.classify(NSError(domain: "fixture", code: -3801)))
  }
}
