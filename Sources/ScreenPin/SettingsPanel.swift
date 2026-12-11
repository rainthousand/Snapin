import AppKit
import ServiceManagement

private final class ShortcutListView: NSStackView {
  override var isFlipped: Bool { true }
}

@MainActor
final class ShortcutRecorder: NSButton {
  var shortcut: KeyboardShortcut? {
    didSet {
      title = shortcut?.displayName ?? "未设置"
      if shortcut != oldValue { onChange?(shortcut) }
    }
  }
  var onChange: ((KeyboardShortcut?) -> Void)?
  private var recording = false
  init(_ value: KeyboardShortcut?) {
    shortcut = value
    super.init(frame: .zero)
    title = value?.displayName ?? "未设置"
    bezelStyle = .rounded
    target = self
    action = #selector(beginRecording)
  }
  required init?(coder: NSCoder) { fatalError() }
  override var acceptsFirstResponder: Bool { true }
  @objc private func beginRecording() {
    recording = true
    title = "按下新快捷键…（Esc 取消）"
    window?.makeFirstResponder(self)
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard recording else { return super.performKeyEquivalent(with: event) }
    keyDown(with: event)
    return true
  }
  override func keyDown(with event: NSEvent) {
    guard recording else {
      super.keyDown(with: event)
      return
    }
    if event.keyCode != 53 { shortcut = KeyboardShortcut(event: event) }
    recording = false
    title = shortcut?.displayName ?? "未设置"
  }
  override func resignFirstResponder() -> Bool {
    recording = false
    title = shortcut?.displayName ?? "未设置"
    return super.resignFirstResponder()
  }
  @objc func clearShortcut() { recording = false; shortcut = nil }
}

@MainActor
final class SettingsPanel: NSObject, NSWindowDelegate {
  static let shared = SettingsPanel()
  private let preferences: AppPreferences
  private var panel: NSPanel?
  private var recorders: [ShortcutAction: ShortcutRecorder] = [:]
  private let message = NSTextField(wrappingLabelWithString: "")
  private let login = NSButton(checkboxWithTitle: "登录时启动 Snapin", target: nil, action: nil)
  private let rememberPosition = NSButton(
    checkboxWithTitle: "记住上次贴图位置（只保存位置，不保存图片）", target: nil, action: nil)
  private let agentCapture = NSButton(
    checkboxWithTitle: "允许本机 AI Agent 通过 Snapin 获取截图", target: nil, action: nil)
  private let connectCodex = NSButton(title: "连接 Codex…", target: nil, action: nil)
  private let diagnoseAgent = NSButton(title: "检查连接", target: nil, action: nil)
  private let exportDiagnostics = NSButton(title: "导出诊断…", target: nil, action: nil)
  private let attachmentFolderLabel = NSTextField(labelWithString: "")
  private let clearAttachmentFolder = NSButton(title: "清除", target: nil, action: nil)
  private let connectionMessage = NSTextField(wrappingLabelWithString: "")
  private let recentClientMessage = NSTextField(wrappingLabelWithString: "")
  private var recentClientTimer: Timer?
  private var apply: ((ShortcutBindings) -> String?)?
  private var onClose: () -> Void = {}
  private var synchronizing = false

  init(preferences: AppPreferences = .shared) {
    self.preferences = preferences
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(refreshRecentClient),
      name: MCPConnectionActivity.didChange, object: nil)
  }

  deinit { NotificationCenter.default.removeObserver(self) }

  func show(
    onApplyShortcuts: @escaping (ShortcutBindings) -> String?,
    onClose: @escaping () -> Void = {},
    visible: Bool = true
  ) {
    apply = onApplyShortcuts
    self.onClose = onClose
    if panel == nil { build() }
    synchronizing = true
    for (action, recorder) in recorders { recorder.shortcut = preferences.shortcutBindings[action] }
    synchronizing = false
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    rememberPosition.state = preferences.rememberPinPosition ? .on : .off
    agentCapture.state = preferences.agentCaptureEnabled ? .on : .off
    refreshAttachmentFolder()
    message.stringValue = ""
    refreshRecentClient()
    if visible {
      recentClientTimer?.invalidate()
      recentClientTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in self?.refreshRecentClient() }
      }
      NSApp.activate(ignoringOtherApps: true)
      panel?.makeKeyAndOrderFront(nil)
    }
  }
  private func build() {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 620, height: 680), styleMask: [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    panel.title = "Snapin 设置"
    panel.isReleasedWhenClosed = false
    panel.minSize = NSSize(width: 560, height: 560)
    panel.delegate = self
    self.panel = panel
    let content = NSStackView()
    content.orientation = .vertical
    content.alignment = .leading
    content.spacing = 12
    content.translatesAutoresizingMaskIntoConstraints = false
    let shortcutHeading = NSTextField(labelWithString: "快捷键")
    shortcutHeading.font = .systemFont(ofSize: 15, weight: .semibold)
    let shortcutHelp = NSTextField(labelWithString: "点击快捷键后直接按下新的组合；修改会自动保存。")
    shortcutHelp.font = .systemFont(ofSize: 12)
    shortcutHelp.textColor = .secondaryLabelColor
    content.addArrangedSubview(shortcutHeading)
    content.addArrangedSubview(shortcutHelp)
    let rows = ShortcutListView()
    rows.orientation = .vertical
    rows.alignment = .leading
    rows.spacing = 8
    rows.translatesAutoresizingMaskIntoConstraints = false
    for (heading, actions) in ShortcutAction.settingsGroups {
      let headingLabel = NSTextField(labelWithString: heading)
      headingLabel.font = .systemFont(ofSize: 12, weight: .semibold)
      headingLabel.textColor = .secondaryLabelColor
      rows.addArrangedSubview(headingLabel)
      for action in actions {
      let recorder = ShortcutRecorder(nil)
      recorder.onChange = { [weak self] _ in self?.shortcutChanged(action) }
      recorders[action] = recorder
      let label = NSTextField(labelWithString: action.title)
      let clear = NSButton(
        image: NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "清除快捷键")!,
        target: recorder, action: #selector(ShortcutRecorder.clearShortcut))
      clear.bezelStyle = .inline
      clear.toolTip = "清除快捷键"
      clear.setAccessibilityLabel("清除“\(action.title)”快捷键")
      let row = NSStackView(views: [label, recorder, clear])
      row.spacing = 12
      label.widthAnchor.constraint(equalToConstant: 200).isActive = true
      recorder.widthAnchor.constraint(equalToConstant: 240).isActive = true
      rows.addArrangedSubview(row)
      }
    }
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.documentView = rows
    content.addArrangedSubview(scroll)
    NSLayoutConstraint.activate([
      scroll.widthAnchor.constraint(equalTo: content.widthAnchor),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 138),
      rows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
      rows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
      rows.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
    ])
    let separator = NSBox()
    separator.boxType = .separator
    content.addArrangedSubview(separator)
    separator.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    let generalHeading = NSTextField(labelWithString: "通用")
    generalHeading.font = .systemFont(ofSize: 15, weight: .semibold)
    content.addArrangedSubview(generalHeading)
    login.target = self
    login.action = #selector(changeLogin)
    content.addArrangedSubview(login)
    rememberPosition.target = self
    rememberPosition.action = #selector(changePinPreferences)
    content.addArrangedSubview(rememberPosition)
    agentCapture.target = self
    agentCapture.action = #selector(changeAgentCapture)
    content.addArrangedSubview(agentCapture)
    let agentHelp = NSTextField(wrappingLabelWithString:
      "开启后，本机 Agent 可获取屏幕、窗口及最近 10 分钟的截图。默认不落盘；请求图片预览时临时保存 10 分钟。接收方可能保留图片。")
    agentHelp.font = .systemFont(ofSize: 11)
    agentHelp.textColor = .secondaryLabelColor
    content.addArrangedSubview(agentHelp)
    agentHelp.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    let chooseAttachmentFolder = NSButton(title: "选择文件夹…", target: self, action: #selector(chooseAttachmentDirectory))
    clearAttachmentFolder.target = self
    clearAttachmentFolder.action = #selector(clearAttachmentDirectory)
    clearAttachmentFolder.setAccessibilityLabel("清除任务附件文件夹设置")
    clearAttachmentFolder.toolTip = "取消使用这个文件夹，保留已保存的附件"
    attachmentFolderLabel.identifier = NSUserInterfaceItemIdentifier("snapin.agent.attachment-directory")
    attachmentFolderLabel.lineBreakMode = .byTruncatingMiddle
    attachmentFolderLabel.textColor = .secondaryLabelColor
    attachmentFolderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let attachmentRow = NSStackView(views: [NSTextField(labelWithString: "任务附件"), attachmentFolderLabel,
      chooseAttachmentFolder, clearAttachmentFolder])
    attachmentRow.orientation = .horizontal
    attachmentRow.spacing = 8
    content.addArrangedSubview(attachmentRow)
    attachmentRow.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor).isActive = true
    connectCodex.bezelStyle = .rounded
    connectCodex.target = self
    connectCodex.action = #selector(connectToCodex)
    connectCodex.toolTip = "配置截图 MCP 并安装截图 Skill，不会自动开启截图权限"
    diagnoseAgent.bezelStyle = .rounded
    diagnoseAgent.target = self
    diagnoseAgent.action = #selector(checkAgentConnection)
    diagnoseAgent.toolTip = "检查组件、权限与最近请求；不能读取客户端缓存的工具列表"
    exportDiagnostics.bezelStyle = .rounded
    exportDiagnostics.target = self
    exportDiagnostics.action = #selector(exportDiagnosticReport)
    exportDiagnostics.toolTip = "只导出版本、权限、结果码和耗时，不含屏幕内容或凭据"
    let agentActions = NSStackView(views: [connectCodex, diagnoseAgent, exportDiagnostics])
    agentActions.orientation = .horizontal
    agentActions.spacing = 8
    content.addArrangedSubview(agentActions)
    recentClientMessage.font = .systemFont(ofSize: 11)
    recentClientMessage.textColor = .secondaryLabelColor
    recentClientMessage.identifier = NSUserInterfaceItemIdentifier("snapin.mcp.recent-request")
    content.addArrangedSubview(recentClientMessage)
    recentClientMessage.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    connectionMessage.font = .systemFont(ofSize: 11)
    connectionMessage.textColor = .secondaryLabelColor
    content.addArrangedSubview(connectionMessage)
    connectionMessage.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    message.font = .systemFont(ofSize: 11)
    message.textColor = .secondaryLabelColor
    content.addArrangedSubview(message)
    panel.contentView?.addSubview(content)
    if let view = panel.contentView {
      NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
        content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        content.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
        content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
      ])
    }
    panel.center()
  }
  func windowWillClose(_ notification: Notification) {
    guard let closed = notification.object as? NSWindow, closed === panel else { return }
    recentClientTimer?.invalidate(); recentClientTimer = nil
    onClose()
  }
  @objc private func refreshRecentClient() {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    recentClientMessage.stringValue = MCPConnectionActivity.shared.snapshot()
      .message(installedVersion: DiagnosticMetadata.version(version))
  }
  private func shortcutChanged(_ action: ShortcutAction) {
    guard !synchronizing else { return }
    let previous = preferences.shortcutBindings
    do {
      let bindings = recorders.compactMapValues(\.shortcut)
      try AppPreferences.validate(bindings: bindings)
      if let error = apply?(bindings) {
        throw ShortcutApplyError.failed(error)
      }
      try preferences.updateShortcuts(bindings: bindings)
      message.stringValue = "已保存“\(action.title)”快捷键"
      message.textColor = .secondaryLabelColor
    } catch {
      synchronizing = true
      recorders[action]?.shortcut = previous[action]
      synchronizing = false
      message.stringValue = error.localizedDescription
      message.textColor = .systemRed
    }
  }
  func setShortcut(_ shortcut: KeyboardShortcut?, for action: ShortcutAction) {
    recorders[action]?.shortcut = shortcut
  }
  @objc private func changeLogin() {
    do {
      if login.state == .on {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      if SMAppService.mainApp.status == .requiresApproval {
        message.stringValue = "请在系统设置的“登录项”中允许 Snapin"
      } else {
        message.stringValue = "登录启动设置已保存"
      }
    } catch { message.stringValue = "登录启动设置失败：\(error.localizedDescription)" }
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
  }
  @objc private func changePinPreferences() {
    preferences.rememberPinPosition = rememberPosition.state == .on
    message.stringValue = "贴图位置偏好已保存"
  }
  @objc private func changeAgentCapture() {
    preferences.agentCaptureEnabled = agentCapture.state == .on
    if !preferences.agentCaptureEnabled { AgentLastCapture.shared.clear() }
    message.stringValue = preferences.agentCaptureEnabled ? "Agent 截图已启用" : "Agent 截图已关闭"
  }

  private func refreshAttachmentFolder() {
    let directory = preferences.taskAttachmentDirectory
    attachmentFolderLabel.stringValue = directory.map { ($0.url.path as NSString).abbreviatingWithTildeInPath } ?? "未设置"
    attachmentFolderLabel.toolTip = directory?.url.path
    clearAttachmentFolder.isHidden = directory == nil
  }

  @objc private func chooseAttachmentDirectory() {
    guard let panel else { return }
    let picker = NSOpenPanel()
    picker.prompt = "选取"
    picker.title = "任务附件文件夹"
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.canCreateDirectories = true
    picker.allowsMultipleSelection = false
    picker.directoryURL = preferences.taskAttachmentDirectory?.url
    picker.beginSheetModal(for: panel) { [weak self] response in
      guard response == .OK, let self, let url = picker.url else { return }
      do {
        preferences.taskAttachmentDirectory = try TaskAttachmentDirectory(selecting: url)
        refreshAttachmentFolder()
      } catch { message.stringValue = "无法使用这个文件夹，请重新选取。" }
    }
  }

  @objc private func clearAttachmentDirectory() {
    preferences.taskAttachmentDirectory = nil
    refreshAttachmentFolder()
  }
  @objc private func connectToCodex() {
    guard connectCodex.isEnabled else { return }
    connectCodex.isEnabled = false
    connectCodex.title = "正在配置…"
    connectionMessage.stringValue = ""
    Task { [weak self] in
      guard let self else { return }
      defer {
        self.connectCodex.isEnabled = true
        self.connectCodex.title = "连接 Codex…"
      }
      do {
        let status = try await CodexIntegration.connect()
        self.connectionMessage.textColor = .secondaryLabelColor
        self.connectionMessage.stringValue = status.message
      } catch {
        self.connectionMessage.textColor = .systemRed
        self.connectionMessage.stringValue = error.localizedDescription
      }
    }
  }

  @objc private func checkAgentConnection() {
    guard diagnoseAgent.isEnabled else { return }
    diagnoseAgent.isEnabled = false
    connectionMessage.stringValue = "正在检查…"
    Task { [weak self] in
      guard let self else { return }
      defer { diagnoseAgent.isEnabled = true }
      do {
        connectionMessage.stringValue = try await CodexIntegration.diagnose()
        connectionMessage.textColor = .secondaryLabelColor
      } catch {
        connectionMessage.stringValue = error.localizedDescription
        connectionMessage.textColor = .systemRed
      }
    }
  }
  @objc private func exportDiagnosticReport() { AppDiagnostics.export() }
}

private enum ShortcutApplyError: LocalizedError {
  case failed(String)
  var errorDescription: String? {
    guard case .failed(let message) = self else { return nil }
    return message
  }
}
