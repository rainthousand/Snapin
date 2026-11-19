import AppKit

/// A repeatable explanation, independent of macOS's one-time TCC request dialog.
/// Never opens Settings or requests permission until the user chooses that action.
@MainActor
final class ScreenRecordingPermissionPrompt {
  static let shared = ScreenRecordingPermissionPrompt()
  private var pending = false
  private var lastAutomatedPrompt: Date?
  private var requested = false
  private let explain: () -> Bool
  private let request: () -> Void
  private let openSettings: () -> Void

  init(explain: @escaping () -> Bool = {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "需要屏幕录制权限"
    alert.informativeText = "截图、截图识字和长截图需要读取屏幕。请在“隐私与安全性”的屏幕录制设置中允许 Snapin；如果已经开启，请按系统提示退出并重新打开 Snapin。"
    alert.addButton(withTitle: "打开系统设置")
    alert.addButton(withTitle: "稍后")
    return alert.runModal() == .alertFirstButtonReturn
  }, request: @escaping () -> Void = { _ = CGRequestScreenCaptureAccess() },
    openSettings: @escaping () -> Void = {
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
      }
    }) {
    self.explain = explain
    self.request = request
    self.openSettings = openSettings
  }

  func show(automated: Bool = false) {
    guard !pending else { return }
    // MCP retries must not repeatedly steal focus; explicit human actions always get feedback.
    if automated, let lastAutomatedPrompt, Date().timeIntervalSince(lastAutomatedPrompt) < 30 { return }
    if automated { lastAutomatedPrompt = Date() }
    pending = true
    // Let menu tracking finish before presenting, including when invoked from the OCR menu.
    DispatchQueue.main.async { [self] in
      defer { pending = false }
      guard explain() else { return }
      if !requested {
        requested = true
        request()
      }
      openSettings()
    }
  }
}
