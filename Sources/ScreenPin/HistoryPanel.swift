import AppKit

@MainActor
private final class HistoryWindow: NSPanel {
  var commandHandler: ((NSEvent) -> Bool)?
  override func cancelOperation(_ sender: Any?) { performClose(sender) }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if commandHandler?(event) == true { return true }
    return super.performKeyEquivalent(with: event)
  }
}

@MainActor
private final class HistoryRowView: NSTableCellView {
  let thumbnail = NSImageView()
  let primary = NSTextField(labelWithString: "")
  let secondary = NSTextField(labelWithString: "")
  var representedEntryID: String?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    thumbnail.imageScaling = .scaleProportionallyUpOrDown
    thumbnail.wantsLayer = true
    thumbnail.layer?.cornerRadius = 6
    thumbnail.layer?.masksToBounds = true
    thumbnail.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
    thumbnail.translatesAutoresizingMaskIntoConstraints = false
    primary.font = .systemFont(ofSize: 13, weight: .medium)
    primary.lineBreakMode = .byTruncatingTail
    secondary.font = .systemFont(ofSize: 11)
    secondary.textColor = .secondaryLabelColor
    secondary.lineBreakMode = .byTruncatingTail
    let labels = NSStackView(views: [primary, secondary])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 3
    labels.translatesAutoresizingMaskIntoConstraints = false
    addSubview(thumbnail)
    addSubview(labels)
    NSLayoutConstraint.activate([
      thumbnail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      thumbnail.centerYAnchor.constraint(equalTo: centerYAnchor),
      thumbnail.widthAnchor.constraint(equalToConstant: 42),
      thumbnail.heightAnchor.constraint(equalToConstant: 30),
      labels.leadingAnchor.constraint(equalTo: thumbnail.trailingAnchor, constant: 8),
      labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      labels.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func configure(_ entry: HistoryEntry) {
    representedEntryID = entry.id
    thumbnail.image = NSImage(systemSymbolName: entry.kind == .ocr ? "text.viewfinder" :
      entry.kind == .scroll ? "rectangle.portrait.on.rectangle.portrait" : "photo",
      accessibilityDescription: nil)
    let excerpt = entry.ocrText?.split(whereSeparator: \Character.isNewline).first.map(String.init)
    primary.stringValue = excerpt?.isEmpty == false ? excerpt! : entry.kind.title
    secondary.stringValue = "\(entry.kind.title) · \(entry.date.formatted(date: .abbreviated, time: .shortened))"
    toolTip = entry.date.formatted(date: .long, time: .standard)
    setAccessibilityLabel("\(primary.stringValue)，\(secondary.stringValue)")
  }
}

@MainActor
final class HistoryPanel: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
  static let shared = HistoryPanel()
  private let panel = HistoryWindow(
    contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  private let table = NSTableView()
  private let preview = NSImageView()
  private let previewSpinner = NSProgressIndicator()
  private let enable = NSButton(checkboxWithTitle: "保存本地历史（可能包含敏感信息）", target: nil, action: nil)
  private let capacity = NSPopUpButton()
  private let retention = NSPopUpButton()
  private let kindFilter = NSSegmentedControl(
    labels: ["全部", "截图", "长截图"], trackingMode: .selectOne, target: nil, action: nil)
  private let search = NSSearchField()
  private let presentation = NSPopUpButton()
  private let note = NSTextField(labelWithString: "")
  private let empty = NSTextField(wrappingLabelWithString: "")
  private var selectionButtons: [NSButton] = []
  private var clearButton: NSButton?
  private var entries: [HistoryEntry] = []
  private var allEntries: [HistoryEntry] = []
  private var previewRequest = UUID()
  private var refreshRequest = UUID()
  private var actionRequest = UUID()
  private var previewTask: Task<Void, Never>?
  private var actionTask: Task<Void, Never>?
  private let deliveryOperation = ImageDeliveryOperation()
  private let thumbnailCache = NSCache<NSString, NSImage>()
  override init() {
    super.init()
    panel.title = "截图历史"
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    panel.commandHandler = { [weak self] in self?.handleShortcut($0) == true }
    panel.setContentSize(NSSize(width: 640, height: 420))
    panel.minSize = NSSize(width: 580, height: 400)
    enable.target = self
    enable.action = #selector(toggleEnabled)
    enable.title = "保存截图历史"
    enable.toolTip = "历史仅保存在这台 Mac 上，可能包含敏感信息"
    capacity.addItems(withTitles: ["10 张", "30 张", "100 张", "200 张"])
    capacity.toolTip = "最多保留数量"
    capacity.target = self
    capacity.action = #selector(changeLimit)
    retention.addItems(withTitles: ["7 天", "30 天", "90 天", "不限时间"])
    retention.toolTip = "自动清理时间"
    retention.target = self
    retention.action = #selector(changeRetention)
    kindFilter.selectedSegment = 0
    kindFilter.segmentStyle = .automatic
    kindFilter.target = self
    kindFilter.action = #selector(applyFilter)
    search.placeholderString = "搜索历史"
    search.target = self
    search.action = #selector(applyFilter)
    search.sendsSearchStringImmediately = true
    presentation.addItems(withTitles: ["保存原图", "浅色留白", "深色留白", "蓝色留白"])
    presentation.toolTip = "保存时添加圆角、留白与背景"
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("history"))
    column.title = "历史记录"
    column.width = 270
    table.addTableColumn(column)
    table.headerView = nil
    table.delegate = self
    table.rowHeight = 48
    table.intercellSpacing = NSSize(width: 0, height: 2)
    table.style = .inset
    table.dataSource = self
    table.target = self
    table.doubleAction = #selector(editImage)
    table.setDraggingSourceOperationMask(.copy, forLocal: false)
    table.setAccessibilityLabel("截图历史记录")
    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    preview.imageScaling = .scaleProportionallyUpOrDown
    // A screenshot can be several thousand pixels wide. Its intrinsic image size must never
    // participate in sizing this utility window; only scale it inside the assigned preview area.
    preview.setContentHuggingPriority(.init(1), for: .horizontal)
    preview.setContentHuggingPriority(.init(1), for: .vertical)
    preview.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    preview.setContentCompressionResistancePriority(.init(1), for: .vertical)
    preview.wantsLayer = true
    preview.layer?.cornerRadius = 10
    preview.layer?.masksToBounds = true
    preview.layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
    empty.alignment = .center
    empty.font = .systemFont(ofSize: 13, weight: .medium)
    empty.textColor = .secondaryLabelColor
    empty.translatesAutoresizingMaskIntoConstraints = false
    preview.addSubview(empty)
    previewSpinner.style = .spinning
    previewSpinner.controlSize = .small
    previewSpinner.isDisplayedWhenStopped = false
    previewSpinner.translatesAutoresizingMaskIntoConstraints = false
    preview.addSubview(previewSpinner)
    NSLayoutConstraint.activate([
      empty.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
      empty.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
      empty.widthAnchor.constraint(lessThanOrEqualTo: preview.widthAnchor, constant: -48),
      previewSpinner.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
      previewSpinner.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
    ])
    note.font = .systemFont(ofSize: 12)
    note.textColor = .secondaryLabelColor
    let divider = NSBox()
    divider.boxType = .separator
    let body = NSStackView(views: [scroll, divider, preview])
    body.orientation = .horizontal
    body.distribution = .fill
    body.spacing = 10
    scroll.widthAnchor.constraint(equalToConstant: 180).isActive = true
    divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
    let controls = NSStackView()
    controls.orientation = .horizontal
    controls.alignment = .centerY
    controls.spacing = 8
    for (title, symbol, help, action) in [
      ("复制", "doc.on.doc", "复制图片", #selector(copyImage)),
      ("", "doc.badge.plus", "复制为 PNG 文件", #selector(copyAsFile)),
      ("", "pin", "贴到屏幕", #selector(pinImage)),
      ("", "pencil", "重新编辑", #selector(editImage)),
      ("", "text.viewfinder", "识别文字", #selector(recognize)),
      ("", "square.and.arrow.down", "保存图片", #selector(saveImage)),
      ("", "trash", "删除所选记录", #selector(deleteSelected)),
    ] {
      let button = NSButton(title: title, target: self, action: action)
      button.bezelStyle = .rounded
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)
      button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
      button.toolTip = help
      button.setAccessibilityLabel(help)
      if title == "复制" { button.keyEquivalent = "\r" }
      selectionButtons.append(button)
      button.isEnabled = false
      controls.addArrangedSubview(button)
    }
    controls.addArrangedSubview(presentation)
    let openProject = NSButton(title: "打开项目…", target: self, action: #selector(openProject))
    openProject.bezelStyle = .rounded
    let headerSpacer = NSView()
    let header = NSStackView(views: [search, kindFilter, headerSpacer, openProject])
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 10
    search.widthAnchor.constraint(equalToConstant: 170).isActive = true
    headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let clear = NSButton(title: "清空…", target: self, action: #selector(clearAll))
    clear.bezelStyle = .inline
    clear.controlSize = .small
    clear.contentTintColor = .secondaryLabelColor
    clearButton = clear
    let footerSpacer = NSView()
    let footer = NSStackView(views: [enable, capacity, retention, footerSpacer, note, clear])
    footer.orientation = .horizontal
    footer.alignment = .centerY
    footer.spacing = 8
    footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let root = NSStackView(views: [header, body, controls, footer])
    root.orientation = .vertical
    root.alignment = .centerX
    root.spacing = 10
    root.translatesAutoresizingMaskIntoConstraints = false
    panel.contentView!.addSubview(root)
    NSLayoutConstraint.activate([
      root.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 16),
      root.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -16),
      root.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 14),
      root.bottomAnchor.constraint(equalTo: panel.contentView!.bottomAnchor, constant: -14),
      header.widthAnchor.constraint(equalTo: root.widthAnchor),
      body.widthAnchor.constraint(equalTo: root.widthAnchor),
      controls.widthAnchor.constraint(equalTo: root.widthAnchor),
      footer.widthAnchor.constraint(equalTo: root.widthAnchor),
      body.heightAnchor.constraint(greaterThanOrEqualToConstant: 230),
      preview.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
    ])
    let context = NSMenu()
    for (title, action) in [
      ("复制图片", #selector(copyImage)), ("复制为 PNG 文件", #selector(copyAsFile)),
      ("贴到屏幕", #selector(pinImage)), ("重新编辑", #selector(editImage)),
      ("识别文字", #selector(recognize)), ("保存图片…", #selector(saveImage)),
      ("删除", #selector(deleteSelected)),
    ] {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      context.addItem(item)
    }
    table.menu = context
    HistoryStore.shared.onChange = { [weak self] in self?.refresh() }
    panel.center()
  }
  func show() {
    refresh()
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
  }
  private func refresh() {
    let previousSelectionID = selectedEntry()?.id
    invalidateImageRequests()
    let request = UUID()
    refreshRequest = request
    enable.state = HistoryStore.shared.enabled ? .on : .off
    let index = [10, 30, 100, 200].firstIndex(of: HistoryStore.shared.limit) ?? 1
    capacity.selectItem(at: index)
    let dayIndex = [7, 30, 90, 0].firstIndex(of: HistoryStore.shared.retentionDays) ?? 1
    retention.selectItem(at: dayIndex)
    Task {
      let updated = await HistoryStore.shared.archive.entries()
      guard request == refreshRequest else { return }
      allEntries = updated
      filterEntries()
      table.reloadData()
      preview.image = nil
      note.stringValue = entries.count == allEntries.count
        ? "\(allEntries.count) 项 · 仅存储在本机"
        : "显示 \(entries.count) / \(allEntries.count) 项"
      clearButton?.isEnabled = !allEntries.isEmpty
      selectionButtons.forEach { $0.isEnabled = false }
      empty.isHidden = false
      empty.stringValue = entries.isEmpty
        ? (HistoryStore.shared.enabled ? "还没有历史记录\n完成截图后会自动出现在这里" : "截图历史已关闭\n开启后，新截图会安全地保存在本机")
        : "选择一项以预览"
      if let id = previousSelectionID, let row = entries.firstIndex(where: { $0.id == id }) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      } else if !entries.isEmpty {
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
      }
      if !entries.isEmpty {
        tableViewSelectionDidChange(
          Notification(name: NSTableView.selectionDidChangeNotification, object: table))
      }
    }
  }
  func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int)
    -> NSView?
  {
    guard entries.indices.contains(row) else { return nil }
    let identifier = NSUserInterfaceItemIdentifier("HistoryRow")
    let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? HistoryRowView
      ?? HistoryRowView()
    cell.identifier = identifier
    let entry = entries[row]
    cell.configure(entry)
    if let cached = thumbnailCache.object(forKey: entry.id as NSString) {
      cell.thumbnail.image = cached
    } else {
      Task { [weak self, weak cell] in
        guard let self else { return }
        guard let cg = try? await HistoryStore.shared.archive.image(id: entry.id, maximumPixelSize: 180)
        else { return }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbnailCache.setObject(image, forKey: entry.id as NSString)
        if cell?.representedEntryID == entry.id { cell?.thumbnail.image = image }
      }
    }
    return cell
  }
  func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int)
    -> Any?
  {
    tableColumn?.identifier.rawValue == "kind"
      ? entries[row].kind.title
      : entries[row].date.formatted(date: .abbreviated, time: .standard)
  }
  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
    guard entries.indices.contains(row) else { return nil }
    return HistoryDelivery.originalFileURL(for: entries[row]) as NSURL
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    invalidateImageRequests()
    preview.image = nil
    let selected = selectedEntry()
    selectionButtons.forEach { $0.isEnabled = selected != nil }
    empty.isHidden = selected != nil
    guard let entry = selected else { return }
    previewSpinner.startAnimation(nil)
    let request = previewRequest
    previewTask = Task {
      do {
        let cg = try await HistoryStore.shared.archive.image(id: entry.id, maximumPixelSize: 1600)
        guard !Task.isCancelled, request == previewRequest, selectedEntry()?.id == entry.id else {
          return
        }
        preview.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        previewSpinner.stopAnimation(nil)
      } catch {
        guard !Task.isCancelled, request == previewRequest else { return }
        previewSpinner.stopAnimation(nil)
        empty.isHidden = false
        empty.stringValue = "无法载入这张截图\n请稍后重试"
      }
    }
  }
  private func selectedEntry() -> HistoryEntry? {
    guard entries.indices.contains(table.selectedRow) else { return nil }
    return entries[table.selectedRow]
  }
  private func invalidateImageRequests() {
    previewRequest = UUID()
    actionRequest = UUID()
    previewTask?.cancel()
    actionTask?.cancel()
    previewTask = nil
    actionTask = nil
    deliveryOperation.invalidate()
    previewSpinner.stopAnimation(nil)
  }
  func windowWillClose(_ notification: Notification) {
    refreshRequest = UUID()
    invalidateImageRequests()
  }
  private func handleShortcut(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard modifiers == [.command] || modifiers == [.command, .shift],
      let key = event.charactersIgnoringModifiers?.lowercased()
    else { return false }
    switch (key, modifiers.contains(.shift)) {
    case ("f", false):
      panel.makeFirstResponder(search)
    case ("c", false):
      guard selectedEntry() != nil else { return false }
      copyImage()
    case ("c", true):
      guard selectedEntry() != nil else { return false }
      copyAsFile()
    case ("s", false):
      guard selectedEntry() != nil else { return false }
      saveImage()
    default: return false
    }
    return true
  }
  @objc private func toggleEnabled() { HistoryStore.shared.enabled = enable.state == .on }
  @objc private func changeLimit() {
    HistoryStore.shared.limit = [10, 30, 100, 200][capacity.indexOfSelectedItem]
  }
  @objc private func changeRetention() {
    HistoryStore.shared.retentionDays = [7, 30, 90, 0][retention.indexOfSelectedItem]
  }
  @objc private func applyFilter() {
    let previousSelectionID = selectedEntry()?.id
    filterEntries()
    table.reloadData()
    preview.image = nil
    empty.isHidden = false
    empty.stringValue = entries.isEmpty ? "没有找到匹配的记录" : "选择一项以预览"
    note.stringValue = entries.count == allEntries.count
      ? "\(allEntries.count) 项 · 仅存储在本机"
      : "显示 \(entries.count) / \(allEntries.count) 项"
    if let id = previousSelectionID, let row = entries.firstIndex(where: { $0.id == id }) {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    } else if !entries.isEmpty {
      table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    } else {
      table.deselectAll(nil)
    }
    if !entries.isEmpty {
      tableViewSelectionDidChange(
        Notification(name: NSTableView.selectionDidChangeNotification, object: table))
    }
  }
  private func filterEntries() {
    let kind: HistoryKind? = kindFilter.selectedSegment > 0
      ? HistoryKind.allCases[kindFilter.selectedSegment - 1] : nil
    let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    entries = HistoryQuery.filter(allEntries, kind: kind, text: query)
  }
  @objc private func copyImage() {
    guard let entry = selectedEntry(), let token = deliveryOperation.begin() else { return }
    actionTask?.cancel()
    let request = UUID()
    actionRequest = request
    note.stringValue = "正在复制…"
    let task = Task { [weak self] in
      do {
        let data = try await HistoryStore.shared.archive.originalPNG(id: entry.id)
        guard let self, !Task.isCancelled, request == self.actionRequest,
          self.deliveryOperation.isCurrent(token), self.selectedEntry()?.id == entry.id else {
          return
        }
        defer { self.deliveryOperation.finish(token) }
        self.note.stringValue = ImageClipboard.commitPreparedPNG(data)
          ? "已复制原图 · ⌘V 粘贴" : "复制失败，请重试"
      } catch {
        guard let self, !Task.isCancelled, self.deliveryOperation.isCurrent(token) else { return }
        self.deliveryOperation.finish(token)
        self.note.stringValue = "复制失败，请重试"
      }
    }
    deliveryOperation.attach(task, for: token)
  }
  @objc private func recognize() {
    guard let entry = selectedEntry() else { return }
    deliveryOperation.invalidate()
    actionTask?.cancel()
    let request = UUID()
    actionRequest = request
    note.stringValue = "正在后台读取原图…"
    actionTask = Task {
      do {
        let cg = try await HistoryStore.shared.archive.image(id: entry.id)
        guard !Task.isCancelled, request == actionRequest, selectedEntry()?.id == entry.id else {
          return
        }
        OCRFlow.shared.start(cg, historyEntryID: entry.id)
      } catch {
        guard !Task.isCancelled, request == actionRequest else { return }
        Feedback.show("读取历史原图失败：\(error.localizedDescription)")
      }
    }
  }
  @objc private func copyAsFile() {
    guard let entry = selectedEntry(), let token = deliveryOperation.begin() else { return }
    defer { deliveryOperation.finish(token) }
    // The archive already owns a stable PNG: do not decode/re-encode or publish lazy image
    // providers. A single concrete file URL is one pasteboard generation for file paste targets.
    NSPasteboard.general.clearContents()
    let success = NSPasteboard.general.setString(
      HistoryDelivery.originalFileURL(for: entry).absoluteString, forType: .fileURL)
    note.stringValue = success ? "已复制为 PNG 文件，可粘贴到 Finder 或聊天应用" : "复制失败，请重试"
  }
  @objc private func pinImage() {
    guard let entry = selectedEntry() else { return }
    deliveryOperation.invalidate()
    actionTask?.cancel()
    let request = UUID(); actionRequest = request
    actionTask = Task { [weak self] in
      do {
        let cg = try await HistoryStore.shared.archive.image(id: entry.id)
        guard let self, !Task.isCancelled, self.actionRequest == request,
          self.selectedEntry()?.id == entry.id else { return }
        let image = NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
        Pin.show(image, size: image.size)
      } catch {
        guard let self, !Task.isCancelled, self.actionRequest == request else { return }
        Feedback.show("读取历史原图失败：\(error.localizedDescription)")
      }
    }
  }
  @objc private func editImage() {
    guard let entry = selectedEntry() else { return }
    deliveryOperation.invalidate()
    actionTask?.cancel()
    let request = UUID(); actionRequest = request
    actionTask = Task { [weak self] in
      do {
        let cg = try await HistoryStore.shared.archive.image(id: entry.id)
        guard let self, !Task.isCancelled, self.actionRequest == request,
          self.selectedEntry()?.id == entry.id else { return }
        HistoryEditor.shared.show(image: cg)
      } catch {
        guard let self, !Task.isCancelled, self.actionRequest == request else { return }
        Feedback.show("读取历史原图失败：\(error.localizedDescription)")
      }
    }
  }
  @objc private func saveImage() {
    guard let entry = selectedEntry(), let token = deliveryOperation.begin() else { return }
    let backgrounds: [ScreenshotBackground?] = [nil, .light, .dark, .blue]
    let selectedBackground = presentation.indexOfSelectedItem
    let background = backgrounds.indices.contains(selectedBackground) ? backgrounds[selectedBackground] : nil
    let save = NSSavePanel()
    save.allowedContentTypes = [.png]
    save.nameFieldStringValue = "Snapin-\(Int(entry.date.timeIntervalSince1970)).png"
    deliveryOperation.onCancel = { [weak save] in save?.cancel(nil) }
    save.beginSheetModal(for: panel) { [weak self] response in
      guard let self, self.deliveryOperation.isCurrent(token) else { return }
      self.deliveryOperation.onCancel = nil
      guard response == .OK, let destination = save.url else {
        self.deliveryOperation.finish(token); return
      }
      self.note.stringValue = "正在保存…"
      let task = Task { [weak self] in
        do {
          let data: Data
          if let background {
            let image = try await HistoryStore.shared.archive.image(id: entry.id)
            data = try await ImageDelivery.preparePNG(image, presentation: ScreenshotPresentationOptions(
              padding: 32, cornerRadius: 14, shadowRadius: 18, background: background))
          } else {
            data = try await HistoryStore.shared.archive.originalPNG(id: entry.id)
          }
          try Task.checkCancellation()
          let staged = try await ImageDelivery.stage(data, for: destination)
          defer { staged.discard() }
          guard let self else { return }
          try staged.commit(to: destination) {
            try Task.checkCancellation()
            guard self.deliveryOperation.isCurrent(token), self.selectedEntry()?.id == entry.id
            else { throw CancellationError() }
          }
          self.deliveryOperation.finish(token)
          self.note.stringValue = "已保存"
        } catch {
          guard let self, self.deliveryOperation.isCurrent(token) else { return }
          self.deliveryOperation.finish(token)
          if !Task.isCancelled { self.note.stringValue = "保存失败，请重试" }
        }
      }
      self.deliveryOperation.attach(task, for: token)
    }
  }
  @objc private func openProject() {
    let open = NSOpenPanel()
    open.allowedContentTypes = [.package]
    open.allowsMultipleSelection = false
    open.beginSheetModal(for: panel) { response in
      guard response == .OK, let url = open.url else { return }
      Task.detached(priority: .userInitiated) {
        do {
          let package = try ScreenPinProjectArchive.read(from: url)
          guard let rep = NSBitmapImageRep(data: package.originalPNG)?.cgImage else {
            throw CocoaError(.fileReadCorruptFile)
          }
          await HistoryEditor.shared.show(image: rep, manifest: package.manifest)
        } catch {
          await MainActor.run { Feedback.show("无法打开项目：\(error.localizedDescription)") }
        }
      }
    }
  }
  @objc private func deleteSelected() {
    guard entries.indices.contains(table.selectedRow) else { return }
    HistoryStore.shared.remove(entries[table.selectedRow].id)
  }
  @objc private func clearAll() {
    let alert = NSAlert()
    alert.messageText = "清空所有本地截图历史？"
    alert.informativeText = "这些历史图片将永久删除，无法恢复。"
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "清空")
    alert.beginSheetModal(for: panel) { response in
      if response == .alertSecondButtonReturn { HistoryStore.shared.clear() }
    }
  }
}
