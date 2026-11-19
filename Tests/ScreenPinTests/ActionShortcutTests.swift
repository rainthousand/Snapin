import AppKit
import Carbon
import XCTest
@testable import ScreenPin

final class ActionShortcutTests: XCTestCase {
  @MainActor
  func testImageWorkbenchShortcutIsOptionalAndAutoSaved() throws {
    let name = "Snapin.WorkbenchShortcuts.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    XCTAssertNil(preferences.shortcutBindings[.imageWorkbench])
    XCTAssertTrue(ShortcutAction.settingsGroups.flatMap(\.1).contains(.imageWorkbench))
    let settings = SettingsPanel(preferences: preferences)
    settings.show(onApplyShortcuts: { _ in nil }, visible: false)
    defer { NSApplication.shared.windows.last { $0.title == "Snapin 设置" }?.close() }
    let shortcut = KeyboardShortcut(keyCode: 18, modifiers: UInt32(cmdKey | optionKey))
    settings.setShortcut(shortcut, for: .imageWorkbench)
    XCTAssertEqual(AppPreferences(defaults: defaults).shortcutBindings[.imageWorkbench], shortcut)
    settings.setShortcut(nil, for: .imageWorkbench)
    XCTAssertNil(AppPreferences(defaults: defaults).shortcutBindings[.imageWorkbench])
    XCTAssertEqual(ShortcutAction.quit.hotKeyID, 15, "New action must not shift existing hotkey IDs")
  }
  @MainActor
  func testMigratesOriginalShortcutsAndKeepsExplicitUnboundAcrossRestart() throws {
    let name = "ScreenPin.ActionShortcuts.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    let original = KeyboardShortcut(keyCode: 18, modifiers: UInt32(cmdKey | optionKey))
    try preferences.updateShortcuts(capture: original, ocr: .ocr)
    XCTAssertEqual(preferences.shortcutBindings, [.capture: original, .ocr: .ocr])
    try preferences.updateShortcuts(bindings: [:])
    XCTAssertTrue(AppPreferences(defaults: defaults).shortcutBindings.isEmpty)
  }

  @MainActor
  func testEveryActionPersistsWithUniqueIDAndCanBeRemoved() throws {
    let name = "ScreenPin.ActionShortcuts.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    let codes = KeyboardShortcut.keyNames.keys.sorted()
    var bindings: ShortcutBindings = [:]
    for (index, action) in ShortcutAction.allCases.enumerated() {
      bindings[action] = KeyboardShortcut(keyCode: codes[index], modifiers: UInt32(cmdKey | optionKey))
      XCTAssertEqual(ShortcutAction.from(hotKeyID: action.hotKeyID), action)
    }
    XCTAssertNil(ShortcutAction.from(hotKeyID: 0))
    XCTAssertNil(ShortcutAction.from(hotKeyID: 999))
    try preferences.updateShortcuts(bindings: bindings)
    XCTAssertEqual(AppPreferences(defaults: defaults).shortcutBindings, bindings)
    bindings[.capture] = nil
    try preferences.updateShortcuts(bindings: bindings)
    XCTAssertNil(AppPreferences(defaults: defaults).shortcutBindings[.capture])
  }

  @MainActor
  func testInvalidOrDuplicateDoesNotReplaceSavedBindings() throws {
    let name = "ScreenPin.ActionShortcuts.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    let valid: ShortcutBindings = [.scrollCapture: .capture]
    try preferences.updateShortcuts(bindings: valid)
    XCTAssertThrowsError(try preferences.updateShortcuts(bindings: [.capture: .capture, .history: .capture]))
    XCTAssertThrowsError(try preferences.updateShortcuts(bindings: [.history: KeyboardShortcut(keyCode: 0, modifiers: 0)]))
    XCTAssertThrowsError(try preferences.updateShortcuts(bindings: [.history: KeyboardShortcut(keyCode: 0, modifiers: UInt32(shiftKey))]))
    XCTAssertEqual(preferences.shortcutBindings, valid)
  }

  @MainActor
  func testRecorderCanClearAndShowsOptionalState() {
    let recorder = ShortcutRecorder(.capture)
    XCTAssertEqual(recorder.title, KeyboardShortcut.capture.displayName)
    recorder.clearShortcut()
    XCTAssertNil(recorder.shortcut)
    XCTAssertEqual(recorder.title, "未设置")
  }

  @MainActor
  func testSettingsShowsFirstActionWithoutRedundantSaveButton() throws {
    let settings = SettingsPanel()
    settings.show(onApplyShortcuts: { _ in nil }, visible: false)
    let panel = try XCTUnwrap(NSApplication.shared.windows.last { $0.title == "Snapin 设置" })
    defer { panel.close() }
    let content = try XCTUnwrap(panel.contentView)
    content.layoutSubtreeIfNeeded()
    func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
    let views = descendants(content)
    let scroll = try XCTUnwrap(views.compactMap { $0 as? NSScrollView }.first)
    let document = try XCTUnwrap(scroll.documentView)
    XCTAssertTrue(document.isFlipped)
    XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
    XCTAssertEqual(views.compactMap { $0 as? ShortcutRecorder }.count, ShortcutAction.allCases.count)
    let first = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "截图" })
    XCTAssertTrue(document.visibleRect.intersects(first.convert(first.bounds, to: document)))
    XCTAssertFalse(views.compactMap { $0 as? NSButton }.contains { $0.title == "保存快捷键" })
    let connect = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "连接 Codex…" })
    XCTAssertTrue(connect.isEnabled)
    XCTAssertTrue(content.bounds.contains(connect.convert(connect.bounds, to: content)),
      "Codex setup must remain visible within the compact settings panel")
    let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
    content.cacheDisplay(in: content.bounds, to: bitmap)
    if let directory = ProcessInfo.processInfo.environment["SCREENPIN_QA_ARTIFACTS"] {
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: URL(fileURLWithPath: directory).appendingPathComponent("action-shortcuts.png"))
    }
  }

  @MainActor
  func testShortcutChangeAutomaticallyPersistsAndFailedChangeRollsBack() throws {
    let name = "ScreenPin.AutoSaveShortcuts.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = AppPreferences(defaults: defaults)
    let settings = SettingsPanel(preferences: preferences)
    var applied: [ShortcutBindings] = []
    settings.show(onApplyShortcuts: { bindings in applied.append(bindings); return nil }, visible: false)
    defer { NSApplication.shared.windows.last { $0.title == "Snapin 设置" }?.close() }
    let shortcut = KeyboardShortcut(keyCode: 18, modifiers: UInt32(cmdKey | optionKey))
    settings.setShortcut(shortcut, for: .scrollCapture)
    XCTAssertEqual(preferences.shortcutBindings[.scrollCapture], shortcut)
    XCTAssertEqual(applied.last?[.scrollCapture], shortcut)

    settings.setShortcut(nil, for: .scrollCapture)
    XCTAssertNil(preferences.shortcutBindings[.scrollCapture], "Clear must save immediately too")
    settings.setShortcut(shortcut, for: .scrollCapture)

    let saved = preferences.shortcutBindings
    settings.setShortcut(.capture, for: .scrollCapture)
    XCTAssertEqual(preferences.shortcutBindings, saved, "A conflicting edit must not replace valid saved shortcuts")
  }
}
