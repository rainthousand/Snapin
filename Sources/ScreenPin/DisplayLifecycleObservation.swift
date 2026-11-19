import AppKit

/// Owns both notification-center registrations. No screen pixels or geometry are cached here.
final class DisplayLifecycleObservation: @unchecked Sendable {
  private let registrations: [(NotificationCenter, NSObjectProtocol)]

  @MainActor
  init(onChange: @escaping @MainActor @Sendable () -> Void) {
    let workspace = NSWorkspace.shared.notificationCenter
    let events: [(NotificationCenter, Notification.Name)] = [
      (.default, NSApplication.didChangeScreenParametersNotification),
      (workspace, NSWorkspace.willSleepNotification),
      (workspace, NSWorkspace.didWakeNotification),
      (workspace, NSWorkspace.screensDidSleepNotification),
    ]
    registrations = events.map { center, name in
      (center, center.addObserver(forName: name, object: nil, queue: .main) { _ in
        Task { @MainActor in onChange() }
      })
    }
  }

  deinit {
    for (center, token) in registrations { center.removeObserver(token) }
  }
}
