import Foundation
import ScreenCaptureKit
import SnapinAgentProtocol

/// Keep system capture failures distinct from malformed tool arguments and missing Agent consent.
/// Report only fixed recovery guidance and numeric framework codes, never window titles or pixels.
enum AgentCaptureFailureClassifier {
  static func classify(_ error: Error) -> AgentError? {
    let value = error as NSError
    guard value.domain == SCStreamErrorDomain else { return nil }
    let denied = value.code == -3801 // SCStreamErrorUserDeclined, available since macOS 12.3.
    return AgentError(code: denied ? .permissionRequired : .unavailable,
      message: denied
        ? "macOS denied Screen Recording access to Snapin. Allow it in Privacy & Security, then retry."
        : "macOS could not complete the screenshot. No image was returned; try again after the screen is available.",
      details: ["stage": .string("screen_capture"),
        "reason": .string(denied ? "screen_permission_denied" : "screen_capture_framework_failed"),
        "frameworkCode": .number(Double(value.code))])
  }
}
