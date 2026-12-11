import AppKit
import Carbon.HIToolbox
import OSLog

enum Mode { case capture, ocr, scroll }

@MainActor
final class App: NSObject, NSApplicationDelegate {
  // Screen capture owns notification observers and other AppKit state. Most launches only need
  // the menu bar and global shortcuts, so do not construct it until the first capture action.
  private var captureStorage: CaptureController?
  var capture: CaptureController {
    if let captureStorage { return captureStorage }
    let controller = CaptureController()
    captureStorage = controller
    return controller
  }
  var isCaptureControllerLoaded: Bool { captureStorage != nil }
  private var status: NSStatusItem!
  private var refs: [EventHotKeyRef] = []
  private var registeredActionIDs: Set<UInt32> = []
  private var handler: EventHandlerRef?
  private var settingsOpen = false
  private var includeCursor = false
  private var agentBroker: AgentBroker?

  func applicationDidFinishLaunching(_ notification: Notification) {
    let startupStarted = DispatchTime.now().uptimeNanoseconds
    NSApp.setActivationPolicy(.accessory)
    StandardEditMenu.install(in: NSApp)
    guard SingleInstanceCoordinator.claim() else { return }
    PinDragPayload.cleanAfterRelaunch()
    status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    status.button?.image = NSImage(
      systemSymbolName: "viewfinder", accessibilityDescription: "Snapin")
    let menu = NSMenu()
    add(menu, "截图", #selector(shot))
    add(menu, "截图识字", #selector(ocr))
    add(menu, "取色", #selector(colorPick))
    add(menu, "滚动长截图", #selector(longShot))
    add(menu, "图片拼接与对比…", #selector(imageWorkbench))
    let more = NSMenu(title: "更多截图")
    add(more, "窗口截图", #selector(windowShot))
    add(more, "当前显示器", #selector(currentDisplayShot))
    add(more, "使用上次选区", #selector(repeatShot))
    add(more, "重新编辑上一次截图", #selector(reopenLastCapture))
    add(more, "全部显示器截图", #selector(allScreens))
    let delay = NSMenu(title: "延时截图")
    for seconds in [3, 5, 10] {
      let item = NSMenuItem(title: "\(seconds) 秒", action: #selector(delayedShot(_:)), keyEquivalent: "")
      item.target = self; item.tag = seconds; delay.addItem(item)
    }
    let delayItem = NSMenuItem(title: "延时截图", action: nil, keyEquivalent: "")
    delayItem.submenu = delay; more.addItem(delayItem)
    let ratio = NSMenu(title: "固定比例")
    for (title, tag) in [("1 : 1", 1), ("4 : 3", 2), ("16 : 9", 3)] {
      let item = NSMenuItem(title: title, action: #selector(ratioShot(_:)), keyEquivalent: "")
      item.target = self; item.tag = tag; ratio.addItem(item)
    }
    let ratioItem = NSMenuItem(title: "固定比例", action: nil, keyEquivalent: "")
    ratioItem.submenu = ratio; more.addItem(ratioItem)
    let exact = NSMenu(title: "精确尺寸")
    for (title, tag) in [("640 × 480", 1), ("1280 × 720", 2), ("1920 × 1080", 3)] {
      let item = NSMenuItem(title: title, action: #selector(exactShot(_:)), keyEquivalent: "")
      item.target = self; item.tag = tag; exact.addItem(item)
    }
    exact.addItem(.separator())
    let customSize = NSMenuItem(title: "自定义…", action: #selector(customExactShot), keyEquivalent: "")
    customSize.target = self; exact.addItem(customSize)
    let exactItem = NSMenuItem(title: "精确尺寸", action: nil, keyEquivalent: "")
    exactItem.submenu = exact; more.addItem(exactItem)
    let cursorItem = NSMenuItem(title: "包含鼠标指针", action: #selector(toggleCaptureCursor(_:)), keyEquivalent: "")
    cursorItem.target = self; more.addItem(cursorItem)
    let moreItem = NSMenuItem(title: "更多截图", action: nil, keyEquivalent: "")
    moreItem.submenu = more
    menu.addItem(moreItem)
    if CommandLine.arguments.contains("--demo") {
      add(menu, "演示截图（合成内容，无需录屏权限）", #selector(demo))
    }
    menu.addItem(.separator())
    add(menu, "贴上一次截图", #selector(pastePin))
    add(menu, "隐藏 / 恢复全部贴图", #selector(togglePins))
    let pins = NSMenu(title: "管理贴图")
    PinManagement.attach(to: pins)
    add(pins, "从剪贴板贴图", #selector(clipboardPin))
    add(pins, "全部贴图鼠标穿透", #selector(clickThroughPins))
    add(pins, "恢复所有贴图交互", #selector(restorePins))
    pins.addItem(.separator())
    add(pins, "关闭全部贴图", #selector(closePins))
    let pinsItem = NSMenuItem(title: "管理贴图", action: nil, keyEquivalent: "")
    pinsItem.submenu = pins
    menu.addItem(pinsItem)
    menu.addItem(.separator())
    add(menu, "截图历史…", #selector(history))
    menu.addItem(.separator())
    add(menu, "关于 Snapin", #selector(about))
    add(menu, "设置…", #selector(settings))
    add(menu, "退出", #selector(quit))
    FirstUseGuidance.shared.install(in: menu)
    status.menu = menu
    // Decode persisted bindings once on the critical path and reuse the result for both the
    // menu and Carbon registration.
    let launchBindings = AppPreferences.shared.shortcutBindings
    refreshShortcutTitles(launchBindings)
    HotKeyBridge.app = self
    var type = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let installed = InstallEventHandler(
      GetApplicationEventTarget(), HotKeyBridge.handler, 1, &type, nil, &handler)
    if installed == noErr {
      if let error = registerBindings(launchBindings, keepAvailable: true)
      {
        DispatchQueue.main.async { Feedback.show(error) }
      }
    } else {
      DispatchQueue.main.async { Feedback.show("全局快捷键监听注册失败（\(installed)）。请使用菜单栏截图。") }
    }
    // Restoration performs disk I/O and image decoding. Let AppKit publish the status item and
    // begin processing hotkeys first; PinRecovery itself keeps file work on a utility task.
    DispatchQueue.main.async {
      // Only a small synthetic in-memory sample is used; never capture the screen or ask
      // for recording permission. Keep the Vision cold start off the first real OCR action.
      VisionOCRService.prepare()
      PinTextPrewarm.shared.schedule()
      Pin.restoreSavedPins()
      OCRFlow.shared.onReselect = { [weak self] in
        self?.capture.cancel()
        self?.capture.begin(.ocr)
      }
      OCRNotice.shared.onStatusChange = { [weak self] state in
        let copied = state == .copied
        self?.status.button?.image = NSImage(
          systemSymbolName: copied ? "checkmark.circle" : "viewfinder",
          accessibilityDescription: copied ? "文字已复制" : "Snapin")
        self?.status.button?.toolTip = copied ? "文字已复制 · ⌘V 粘贴" : "Snapin"
      }
    }
    if CommandLine.arguments.contains("--demo") {
      DispatchQueue.main.async { self.capture.demo() }
    }
    do {
      let broker = try AgentBroker(
        captureController: { [weak self] in self?.capture ?? CaptureController() },
        isHumanCaptureActive: { [weak self] in
          (self?.captureStorage.map { $0.isCapturePending || $0.hasCaptureTask || $0.window != nil } ?? false)
            || ScrollCaptureFlow.shared.isActive
        },
        onActivity: { [weak self] active in
          self?.status.button?.image = NSImage(
            systemSymbolName: active ? "viewfinder.circle.fill" : "viewfinder",
            accessibilityDescription: active ? "Agent 正在截图" : "Snapin")
          self?.status.button?.toolTip = active ? "本机 AI Agent 正在获取截图" : "Snapin"
        })
      try broker.start()
      agentBroker = broker
    } catch {
      // Agent integration is optional; a broker failure must never break human screenshot startup.
      Logger(subsystem: "local.screenpin.app", category: "AgentBroker").error(
        "Agent broker unavailable: \(error.localizedDescription, privacy: .public)")
    }
    PerformanceLedger.shared.record(.startup, startedAt: startupStarted)
  }
  private func add(_ menu: NSMenu, _ title: String, _ action: Selector) {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    menu.addItem(item)
  }
  private func unregisterKeys() {
    refs.forEach { UnregisterEventHotKey($0) }
    refs.removeAll()
    registeredActionIDs.removeAll()
  }
  private func registerBindings(_ bindings: ShortcutBindings, keepAvailable: Bool = false) -> String? {
    var errors: [String] = []
    for action in ShortcutAction.allCases {
      guard let shortcut = bindings[action] else { continue }
      var ref: EventHotKeyRef?
      let result = RegisterEventHotKey(
        shortcut.keyCode, shortcut.modifiers,
        EventHotKeyID(signature: 0x5350_4E31, id: action.hotKeyID), GetApplicationEventTarget(),
        0, &ref)
      guard result == noErr, let ref else {
        let error = "「\(action.title)」快捷键 \(shortcut.displayName) 无法注册（\(result)），可能已被其他软件占用。请换一组或清除。"
        if keepAvailable { errors.append(error); continue }
        unregisterKeys()
        return error
      }
      refs.append(ref)
      registeredActionIDs.insert(action.hotKeyID)
    }
    return errors.isEmpty ? nil : errors.joined(separator: "\n")
  }
  private func applyKeys(_ bindings: ShortcutBindings) -> String? {
    guard handler != nil else { return "全局快捷键监听不可用，请重新启动应用后设置。" }
    do { try AppPreferences.validate(bindings: bindings) } catch {
      return error.localizedDescription
    }
    let old = AppPreferences.shared.shortcutBindings
    unregisterKeys()
    if let error = registerBindings(bindings) {
      if settingsOpen { return error + "原快捷键设置未修改，关闭设置后恢复。" }
      let rollback = registerBindings(old)
      return error + (rollback == nil ? "原快捷键已恢复。" : "原快捷键恢复也失败，请使用菜单栏。")
    }
    refreshShortcutTitles(bindings)
    if settingsOpen { unregisterKeys() }
    return nil
  }
  func applicationWillTerminate(_ notification: Notification) {
    agentBroker?.stop()
    for ref in refs { UnregisterEventHotKey(ref) }
    if let handler { RemoveEventHandler(handler) }
  }
  private func options(_ scope: CaptureScope = .region, delay: Int = 0,
    aspect: CGFloat? = nil, size: CGSize? = nil) -> CaptureOptions {
    CaptureOptions(scope: scope, delaySeconds: delay, includeCursor: includeCursor,
      aspectRatio: aspect, exactPixelSize: size)
  }
  @objc func shot() { capture.begin(.capture, initiatedFromMenu: true, options: options()) }
  @objc func ocr() { capture.begin(.ocr, initiatedFromMenu: true, options: options()) }
  @objc func colorPick() {
    captureStorage?.cancel()
    SystemColorPicker.shared.begin()
  }
  @objc func windowShot() {
    capture.begin(.capture, initiatedFromMenu: true, options: options(.window))
  }
  @objc func currentDisplayShot() {
    capture.begin(.capture, initiatedFromMenu: true, options: options(.currentDisplay))
  }
  @objc func delayedShot(_ sender: NSMenuItem) {
    capture.begin(.capture, initiatedFromMenu: true, options: options(delay: sender.tag))
  }
  @objc func ratioShot(_ sender: NSMenuItem) {
    let values: [Int: CGFloat] = [1: 1, 2: 4 / 3, 3: 16 / 9]
    capture.begin(.capture, initiatedFromMenu: true, options: options(aspect: values[sender.tag]))
  }
  @objc func exactShot(_ sender: NSMenuItem) {
    let values: [Int: CGSize] = [1: CGSize(width: 640, height: 480),
      2: CGSize(width: 1280, height: 720), 3: CGSize(width: 1920, height: 1080)]
    capture.begin(.capture, initiatedFromMenu: true, options: options(size: values[sender.tag]))
  }
  @objc func customExactShot() {
    let width = NSTextField(string: "1280")
    let height = NSTextField(string: "720")
    let formatter = NumberFormatter()
    formatter.numberStyle = .none
    formatter.allowsFloats = false
    formatter.minimum = 2
    formatter.maximum = 20_000
    width.formatter = formatter
    height.formatter = formatter.copy() as? Formatter
    width.alignment = .right
    height.alignment = .right
    let fields = NSGridView(views: [
      [NSTextField(labelWithString: "宽度"), width, NSTextField(labelWithString: "像素")],
      [NSTextField(labelWithString: "高度"), height, NSTextField(labelWithString: "像素")],
    ])
    fields.rowSpacing = 8
    fields.columnSpacing = 10
    fields.frame = CGRect(x: 0, y: 0, width: 300, height: 56)
    let alert = NSAlert()
    alert.messageText = "精确截图尺寸"
    alert.informativeText = "输入最终截图的像素宽度和高度。"
    alert.accessoryView = fields
    alert.addButton(withTitle: "开始截图"); alert.addButton(withTitle: "取消")
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    guard let w = Double(width.stringValue), let h = Double(height.stringValue),
      w >= 2, h >= 2, w <= 20_000, h <= 20_000
    else {
      Feedback.show("请输入 2–20,000 之间的宽度和高度")
      return
    }
    capture.begin(.capture, options: options(size: CGSize(width: w, height: h)))
  }
  @objc func toggleCaptureCursor(_ sender: NSMenuItem) {
    includeCursor.toggle(); sender.state = includeCursor ? .on : .off
  }
  @objc func repeatShot() { capture.begin(.capture, reuseSelection: true, initiatedFromMenu: true) }
  @objc func allScreens() {
    capture.begin(.capture, initiatedFromMenu: true, options: options(.allDisplays))
  }
  @objc func longShot() { capture.begin(.scroll, initiatedFromMenu: true) }
  func triggerHotKey(_ number: UInt32) {
    // Carbon only invokes IDs that were registered successfully. Keeping those IDs in memory
    // avoids decoding the complete shortcut map from UserDefaults on every key press.
    guard !settingsOpen, registeredActionIDs.contains(number),
      let action = ShortcutAction.from(hotKeyID: number) else { return }
    switch action {
    case .capture: capture.begin(.capture, options: options())
    case .ocr: capture.begin(.ocr, options: options())
    case .colorPicker: colorPick()
    case .repeatCapture: capture.begin(.capture, reuseSelection: true)
    case .allScreens: capture.begin(.capture, options: options(.allDisplays))
    case .scrollCapture: capture.begin(.scroll)
    case .pastePin: pastePin()
    case .clipboardPin: clipboardPin()
    case .reopenLastCapture: reopenLastCapture()
    case .togglePins: togglePins()
    case .clickThroughPins: clickThroughPins()
    case .restorePins: restorePins()
    case .closePins: closePins()
    case .history: history()
    case .imageWorkbench: imageWorkbench()
    case .settings: settings()
    case .about: about()
    case .quit: quit()
    }
  }
  private func refreshShortcutTitles(_ bindings: ShortcutBindings) {
    let selectors: [ShortcutAction: Selector] = [
      .capture: #selector(shot), .ocr: #selector(ocr), .colorPicker: #selector(colorPick),
      .repeatCapture: #selector(repeatShot),
      .allScreens: #selector(allScreens), .scrollCapture: #selector(longShot),
      .reopenLastCapture: #selector(reopenLastCapture), .clipboardPin: #selector(clipboardPin),
      .pastePin: #selector(pastePin), .togglePins: #selector(togglePins),
      .clickThroughPins: #selector(clickThroughPins), .restorePins: #selector(restorePins),
      .closePins: #selector(closePins), .history: #selector(history), .settings: #selector(settings),
      .imageWorkbench: #selector(imageWorkbench),
      .about: #selector(about), .quit: #selector(quit),
    ]
    for action in ShortcutAction.allCases {
      guard let item = status.menu?.actionItems.first(where: { $0.action == selectors[action] }) else { continue }
      item.title = action.title
      item.keyEquivalent = bindings[action]?.menuKey ?? ""
      item.keyEquivalentModifierMask = bindings[action]?.menuModifiers ?? []
    }
  }
  @objc func pastePin() {
    if captureStorage?.handlePinShortcut() == true || HistoryEditor.shared.pinIfFocused() { return }
    if let last = RecentCapture.shared.latest {
      Pin.showImportedImage(NSImage(cgImage: last.rendered, size: last.size), near: NSEvent.mouseLocation)
      return
    }
    clipboardPin()
  }
  @objc func reopenLastCapture() {
    if let captureStorage, captureStorage.isCapturePending || !captureStorage.captureWindows.isEmpty { return }
    guard !ScrollCaptureFlow.shared.isActive else { return }
    guard let last = RecentCapture.shared.latest else {
      Feedback.show("最近 10 分钟内没有可编辑的截图")
      return
    }
    HistoryEditor.shared.show(image: last.original, manifest: last.manifest, title: "Snapin · 上一次截图", recentID: last.id)
  }
  @objc func clipboardPin() {
    if !Pin.showFromClipboard() { Feedback.show("剪贴板中没有可用图片。") }
  }
  @objc func togglePins() { Pin.toggleAllVisibility() }
  @objc func clickThroughPins() { Pin.setAllClickThrough(true) }
  @objc func restorePins() { Pin.restoreAllInteraction() }
  @objc func history() { HistoryPanel.shared.show() }
  @objc func settings() {
    settingsOpen = true
    unregisterKeys()
    SettingsPanel.shared.show(
      onApplyShortcuts: { [weak self] bindings in
        guard let self else { return "应用已退出。" }
        return self.applyKeys(bindings)
      },
      onClose: { [weak self] in
        guard let self else { return }
        self.settingsOpen = false
        self.unregisterKeys()
        if let error = self.registerBindings(AppPreferences.shared.shortcutBindings, keepAvailable: true)
        {
          Feedback.show(error)
        }
      })
  }
  @objc func demo() { capture.demo() }
  @objc func closePins() { Pin.closeAll() }
  @objc func imageWorkbench() { ImageWorkbench.shared.show() }
  @objc func about() {
    AboutPanel.show()
  }
  @objc func quit() { NSApp.terminate(nil) }
}

/// Menu-bar apps do not receive AppKit's default Edit menu automatically. Text controls still
/// edit through the responder chain, so these standard actions restore native editing shortcuts
/// without coupling them to a particular input field.
@MainActor
enum StandardEditMenu {
  static func make() -> NSMenuItem {
    let root = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
    let menu = NSMenu(title: "编辑")
    menu.autoenablesItems = true
    menu.addItem(item("撤销", #selector(UndoManager.undo), "z"))
    let redo = item("重做", #selector(UndoManager.redo), "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    menu.addItem(redo)
    menu.addItem(.separator())
    menu.addItem(item("剪切", #selector(NSText.cut(_:)), "x"))
    menu.addItem(item("复制", #selector(NSText.copy(_:)), "c"))
    menu.addItem(item("粘贴", #selector(NSText.paste(_:)), "v"))
    menu.addItem(item("全选", #selector(NSText.selectAll(_:)), "a"))
    root.submenu = menu
    return root
  }

  static func install(in application: NSApplication) {
    let main = application.mainMenu ?? NSMenu(title: "Snapin")
    guard !main.items.contains(where: { $0.submenu?.title == "编辑" }) else { return }
    main.addItem(make())
    application.mainMenu = main
  }

  private static func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.target = nil
    item.keyEquivalentModifierMask = [.command]
    return item
  }
}

enum HotKeyBridge {
  @MainActor static weak var app: App?
  static let handler: EventHandlerUPP = { _, event, _ in
    guard let event else { return noErr }
    var id = EventHotKeyID()
    let result = GetEventParameter(
      event, EventParamName(kEventParamDirectObject),
      EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard result == noErr else { return result }
    guard id.signature == 0x5350_4E31 else { return OSStatus(eventNotHandledErr) }
    let number = id.id
    Task { @MainActor in app?.triggerHotKey(number) }
    return noErr
  }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.run()
