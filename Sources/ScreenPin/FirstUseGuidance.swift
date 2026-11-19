import AppKit
import CoreGraphics

/// Hints are shown only inside a menu the user opened. No launch panel, timer, notification,
/// automatic permission request, or extra confirmation interrupts the first capture.
@MainActor
final class FirstUseGuidance: NSObject, NSMenuDelegate {
  enum Topic: String { case screenPermission, captureShortcut }
  struct Hint: Equatable {
    let topic: Topic
    let text: String
  }

  static let shared = FirstUseGuidance()
  private let defaults: UserDefaults
  private var captureShortcut: () -> String? = { nil }
  private var hasPermission: () -> Bool = { true }
  private weak var hintItem: NSMenuItem?
  private static let keyPrefix = "SnapinFirstUseGuidance.v1."

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  func install(in menu: NSMenu,
    captureShortcut: @escaping () -> String? = { AppPreferences.shared.shortcutBindings[.capture]?.displayName },
    hasPermission: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }) {
    self.captureShortcut = captureShortcut
    self.hasPermission = hasPermission
    menu.delegate = self
  }

  func nextHint(screenPermissionGranted: Bool, captureShortcut: String?) -> Hint? {
    if !screenPermissionGranted && !hasSeen(.screenPermission) {
      return Hint(topic: .screenPermission, text: "首次截图需要允许屏幕录制")
    }
    // Do not suggest starting a shortcut before permission is available, or suggest a binding
    // the user deliberately cleared. A newly configured binding can still be discovered later.
    if screenPermissionGranted, !hasSeen(.captureShortcut), let captureShortcut,
      !captureShortcut.isEmpty {
      return Hint(topic: .captureShortcut, text: "按 \(captureShortcut) 随时截图")
    }
    return nil
  }

  func hasSeen(_ topic: Topic) -> Bool {
    defaults.bool(forKey: Self.keyPrefix + topic.rawValue)
  }

  func markSeen(_ topic: Topic) {
    defaults.set(true, forKey: Self.keyPrefix + topic.rawValue)
  }

  func menuWillOpen(_ menu: NSMenu) {
    removeHint(from: menu)
    guard let hint = nextHint(screenPermissionGranted: hasPermission(),
      captureShortcut: captureShortcut()) else { return }
    let item = NSMenuItem(title: hint.text, action: nil, keyEquivalent: "")
    item.isEnabled = false
    menu.insertItem(item, at: 0)
    hintItem = item
    markSeen(hint.topic)
  }

  func menuDidClose(_ menu: NSMenu) { removeHint(from: menu) }

  private func removeHint(from menu: NSMenu) {
    if let hintItem, menu.items.contains(where: { $0 === hintItem }) { menu.removeItem(hintItem) }
    hintItem = nil
  }
}
