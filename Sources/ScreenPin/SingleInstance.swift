import AppKit

struct ScreenPinInstance: Equatable {
  let processIdentifier: pid_t
  let bundlePath: String?
}

enum SingleInstancePolicy {
  static let installedBundlePath = "/Applications/Snapin.app"
  static let legacyInstalledBundlePath = "/Applications/ScreenPin.app"

  private static func installationRank(_ path: String?) -> Int {
    switch path {
    case installedBundlePath: 0
    case legacyInstalledBundlePath: 1
    default: 2
    }
  }

  static func winner(in instances: [ScreenPinInstance]) -> pid_t? {
    instances.min { lhs, rhs in
      let lhsRank = installationRank(lhs.bundlePath)
      let rhsRank = installationRank(rhs.bundlePath)
      // During the one-time brand migration, the installed Snapin bundle must retire both the
      // legacy ScreenPin installation and copies launched directly from a DMG.
      if lhsRank != rhsRank { return lhsRank < rhsRank }
      return lhs.processIdentifier < rhs.processIdentifier
    }?.processIdentifier
  }
}

@MainActor
enum SingleInstanceCoordinator {
  /// Keeps one status-bar process even if Launch Services opens a DMG or rollback copy.
  static func claim() -> Bool {
    guard let identifier = Bundle.main.bundleIdentifier else { return true }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    let instances = running.map {
      ScreenPinInstance(
        processIdentifier: $0.processIdentifier,
        bundlePath: $0.bundleURL?.path)
    }
    guard let winner = SingleInstancePolicy.winner(in: instances) else { return true }
    let current = ProcessInfo.processInfo.processIdentifier

    if winner != current {
      running.first { $0.processIdentifier == winner }?.activate()
      NSApp.terminate(nil)
      return false
    }

    // If the installed copy starts while an older copy is alive, it wins and retires the rest.
    for application in running where application.processIdentifier != current {
      application.terminate()
    }
    return true
  }
}
