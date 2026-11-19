import Foundation

/// Unit tests exercise notice state and timing without putting test windows over the user's work.
/// Do not use DEBUG for this: a normally launched development build still needs all product feedback.
enum DesktopNoticePresentationPolicy {
  /// Opt in only for an intentional, interactive visual QA run:
  /// `SNAPIN_TEST_ALLOW_DESKTOP_NOTICES=1 swift test --filter ...`
  static let visualQAEnvironmentKey = "SNAPIN_TEST_ALLOW_DESKTOP_NOTICES"

  static let allowsDesktopPresentation = shouldPresentOnDesktop(
    environment: ProcessInfo.processInfo.environment,
    arguments: ProcessInfo.processInfo.arguments,
    hasLoadedXCTest: NSClassFromString("XCTestCase") != nil)

  /// Pure decision function so XCTest, Swift Testing, and normal app launches can be checked
  /// without mutating process-wide environment variables or ordering any real windows.
  static func shouldPresentOnDesktop(
    environment: [String: String], arguments: [String], hasLoadedXCTest: Bool
  ) -> Bool {
    let testEnvironmentKeys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCInjectBundleInto"]
    let hasTestEnvironment = testEnvironmentKeys.contains { key in
      environment[key].map { !$0.isEmpty } ?? false
    }
    // SwiftPM's XCTest and Swift Testing runners both live inside a .xctest bundle on macOS.
    // Also covers /usr/bin/xctest receiving the test bundle as a separate argument.
    let hasTestBundle = arguments.contains {
      $0.hasSuffix(".xctest") || $0.contains(".xctest/")
    }
    let isTestProcess = hasLoadedXCTest || hasTestEnvironment || hasTestBundle
    return !isTestProcess || environment[visualQAEnvironmentKey] == "1"
  }
}
