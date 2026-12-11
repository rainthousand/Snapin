import AppKit
import Carbon

struct KeyboardShortcut: Codable, Equatable, Sendable {
  var keyCode: UInt32
  var modifiers: UInt32
  static let capture = KeyboardShortcut(keyCode: 19, modifiers: UInt32(cmdKey | shiftKey))
  static let ocr = KeyboardShortcut(keyCode: 31, modifiers: UInt32(cmdKey | shiftKey))
  static let keyNames: [UInt32: String] = [
    0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B",
    12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4",
    22: "6", 23: "5", 25: "9", 26: "7", 28: "8", 29: "0", 31: "O", 32: "U", 34: "I", 35: "P",
    37: "L", 38: "J", 40: "K", 45: "N", 46: "M", 49: "Space",
  ]
  var displayName: String {
    [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
      .filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }.joined()
      + (Self.keyNames[keyCode] ?? "Key \(keyCode)")
  }
  var isValid: Bool {
    let allowed = UInt32(cmdKey | shiftKey | optionKey | controlKey)
    return Self.keyNames[keyCode] != nil && modifiers & ~allowed == 0
      && modifiers & UInt32(cmdKey | optionKey | controlKey) != 0
  }
  var menuKey: String { keyCode == 49 ? " " : (Self.keyNames[keyCode]?.lowercased() ?? "") }
  var menuModifiers: NSEvent.ModifierFlags {
    var flags: NSEvent.ModifierFlags = []
    for (carbon, flag) in [(cmdKey, NSEvent.ModifierFlags.command),
      (optionKey, .option), (controlKey, .control), (shiftKey, .shift)] {
      if modifiers & UInt32(carbon) != 0 { flags.insert(flag) }
    }
    return flags
  }
  init(keyCode: UInt32, modifiers: UInt32) {
    self.keyCode = keyCode
    self.modifiers = modifiers
  }
  init(event: NSEvent) {
    keyCode = UInt32(event.keyCode)
    modifiers = 0
    for (flag, carbon) in [
      (NSEvent.ModifierFlags.command, cmdKey), (.shift, shiftKey), (.option, optionKey),
      (.control, controlKey),
    ] {
      if event.modifierFlags.contains(flag) { modifiers |= UInt32(carbon) }
    }
  }
}

enum ShortcutError: LocalizedError {
  case invalid, duplicate
  var errorDescription: String? {
    switch self {
    case .invalid: return "快捷键请使用字母、数字或空格，并包含 Command、Option 或 Control。"
    case .duplicate: return "不同操作不能使用相同快捷键，请清除或修改重复的组合。"
    }
  }
}

enum ShortcutAction: String, CaseIterable, Codable, Sendable {
  case capture, ocr, colorPicker, repeatCapture, allScreens, scrollCapture, pastePin, togglePins
  case clickThroughPins, restorePins, closePins, history, settings, about, quit
  // Append actions to preserve existing Carbon IDs; new actions are unbound by default.
  case imageWorkbench, reopenLastCapture, clipboardPin
  var title: String {
    switch self {
    case .capture: return "截图"
    case .ocr: return "截图识字"
    case .colorPicker: return "取色"
    case .repeatCapture: return "使用上次选区"
    case .allScreens: return "全部显示器截图"
    case .scrollCapture: return "滚动长截图"
    case .pastePin: return "贴上一次截图"
    case .clipboardPin: return "从剪贴板贴图"
    case .reopenLastCapture: return "重新编辑上一次截图"
    case .togglePins: return "隐藏 / 恢复全部贴图"
    case .clickThroughPins: return "全部贴图鼠标穿透"
    case .restorePins: return "恢复所有贴图交互"
    case .closePins: return "关闭全部贴图"
    case .history: return "截图历史…"
    case .imageWorkbench: return "图片拼接与对比…"
    case .settings: return "设置…"
    case .about: return "关于 Snapin"
    case .quit: return "退出"
    }
  }
  var hotKeyID: UInt32 { UInt32(Self.allCases.firstIndex(of: self)! + 1) }
  static var settingsGroups: [(String, [ShortcutAction])] {
    [("截图与识字", [.capture, .ocr, .colorPicker, .scrollCapture, .repeatCapture, .reopenLastCapture, .allScreens]),
     ("贴图", [.pastePin, .clipboardPin, .togglePins, .clickThroughPins, .restorePins, .closePins]),
     ("应用", [.history, .imageWorkbench, .settings, .about, .quit])]
  }
  static func from(hotKeyID: UInt32) -> Self? { allCases.first { $0.hotKeyID == hotKeyID } }
}

@MainActor
extension NSMenu {
  var actionItems: [NSMenuItem] {
    items.flatMap { [$0] + ($0.submenu?.actionItems ?? []) }
  }
}

typealias ShortcutBindings = [ShortcutAction: KeyboardShortcut]

@MainActor
final class AppPreferences {
  static let shared = AppPreferences()
  static var agentAccessEpoch = UUID()
  static let agentAccessChanged = Notification.Name("SnapinAgentAccessChanged")
  private let defaults: UserDefaults
  init(defaults: UserDefaults = .standard) { self.defaults = defaults }
  var taskAttachmentDirectory: TaskAttachmentDirectory? {
    get {
      guard let stored = defaults.dictionary(forKey: "AgentAttachmentDirectoryV1") as? [String: String] else { return nil }
      return TaskAttachmentDirectory(stored: stored)
    }
    set {
      if let newValue { defaults.set(newValue.stored, forKey: "AgentAttachmentDirectoryV1") }
      else { defaults.removeObject(forKey: "AgentAttachmentDirectoryV1") }
    }
  }
  /// Agent access is deliberately opt-in. The MCP helper can always report status, but capture
  /// requests are rejected until the user enables this switch inside the signed Snapin app.
  var agentCaptureEnabled: Bool {
    get { defaults.bool(forKey: "agentCaptureEnabled") }
    set {
      guard newValue != agentCaptureEnabled else { return }
      defaults.set(newValue, forKey: "agentCaptureEnabled")
      Self.agentAccessEpoch = UUID()
      NotificationCenter.default.post(name: Self.agentAccessChanged, object: self)
    }
  }
  var rememberPinPosition: Bool {
    get { defaults.bool(forKey: "rememberPinPosition") }
    set {
      defaults.set(newValue, forKey: "rememberPinPosition")
      if !newValue { defaults.removeObject(forKey: "lastPinOrigin") }
    }
  }
  var lastPinOrigin: CGPoint? {
    get {
      guard rememberPinPosition,
        let coordinates = defaults.array(forKey: "lastPinOrigin") as? [Double],
        coordinates.count == 2, coordinates.allSatisfy({ $0.isFinite })
      else { return nil }
      return CGPoint(x: coordinates[0], y: coordinates[1])
    }
    set {
      guard rememberPinPosition, let newValue, newValue.x.isFinite, newValue.y.isFinite else {
        defaults.removeObject(forKey: "lastPinOrigin")
        return
      }
      defaults.set([Double(newValue.x), Double(newValue.y)], forKey: "lastPinOrigin")
    }
  }
  var captureShortcut: KeyboardShortcut { read("captureShortcut", fallback: .capture) }
  var ocrShortcut: KeyboardShortcut { read("ocrShortcut", fallback: .ocr) }
  var shortcutBindings: ShortcutBindings {
    // A present empty dictionary means the user intentionally disabled every shortcut.
    if let data = defaults.data(forKey: "actionShortcuts"),
      let saved = try? JSONDecoder().decode([String: KeyboardShortcut].self, from: data) {
      var result: ShortcutBindings = [:]
      for action in ShortcutAction.allCases {
        if let shortcut = saved[action.rawValue], shortcut.isValid,
          !result.values.contains(shortcut) { result[action] = shortcut }
      }
      return result
    }
    return [.capture: captureShortcut, .ocr: ocrShortcut]
  }
  static func validate(bindings: ShortcutBindings) throws {
    guard bindings.values.allSatisfy(\.isValid) else { throw ShortcutError.invalid }
    let values = Array(bindings.values)
    for index in values.indices where values[..<index].contains(values[index]) {
      throw ShortcutError.duplicate
    }
  }
  func updateShortcuts(bindings: ShortcutBindings) throws {
    try Self.validate(bindings: bindings)
    let saved = Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })
    defaults.set(try JSONEncoder().encode(saved), forKey: "actionShortcuts")
  }
  private func read(_ key: String, fallback: KeyboardShortcut) -> KeyboardShortcut {
    guard let data = defaults.data(forKey: key),
      let value = try? JSONDecoder().decode(KeyboardShortcut.self, from: data), value.isValid
    else { return fallback }
    return value
  }
  static func validate(capture: KeyboardShortcut, ocr: KeyboardShortcut) throws {
    guard capture.isValid && ocr.isValid else { throw ShortcutError.invalid }
    guard capture != ocr else { throw ShortcutError.duplicate }
  }
  func updateShortcuts(capture: KeyboardShortcut, ocr: KeyboardShortcut) throws {
    try Self.validate(capture: capture, ocr: ocr)
    let encoder = JSONEncoder()
    let captureData = try encoder.encode(capture)
    let ocrData = try encoder.encode(ocr)
    defaults.set(captureData, forKey: "captureShortcut")
    defaults.set(ocrData, forKey: "ocrShortcut")
  }
}
