import CoreGraphics
import CoreFoundation
import Foundation
import SnapinAgentProtocol

/// Best-effort availability hint only, never an authentication or permission boundary.
/// The lock key is not a public CGSession constant, so absent/changed values stay unknown
/// and ScreenCaptureKit remains responsible for deciding whether capture can proceed.
enum DesktopSessionAvailability {
  private static let lockKey = "CGSSessionScreenIsLocked"

  static var isScreenLocked: Bool? {
    guard let session = CGSessionCopyCurrentDictionary() else { return nil }
    // Fetch only the lock bit. Never enumerate, persist, log or return session/user fields.
    return lockedValue((session as NSDictionary).object(forKey: lockKey))
  }

  static func lockedValue(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber else { return nil }
    let type = CFGetTypeID(number)
    guard type == CFBooleanGetTypeID() || type == CFNumberGetTypeID() else { return nil }
    switch number.doubleValue {
    case 0: return false
    case 1: return true
    default: return nil
    }
  }

  static func captureError(needsScreen: Bool, isScreenLocked: Bool?) -> AgentError? {
    guard needsScreen, isScreenLocked == true else { return nil }
    return AgentError(code: .unavailable,
      message: "The screen session is locked. Unlock this Mac and retry; no screenshot was captured.",
      details: ["stage": .string("screen_capture"), "reason": .string("screen_session_locked")])
  }

  static func status(agentEnabled: Bool, isScreenLocked: Bool?)
    -> (broker: BrokerAvailability, diagnostics: [String]?) {
    guard agentEnabled else { return (.consentRequired, nil) }
    guard isScreenLocked == true else { return (.ready, nil) }
    // Reuse the existing protocol's unavailable-service state, preserving old clients' enum decoding.
    return (.stopped, ["screen_session_locked"])
  }
}
