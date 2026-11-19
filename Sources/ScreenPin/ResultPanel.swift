import AppKit

final class DismissiblePanel: NSPanel {
  override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

enum OCRCopyFormat {
  static func merged(_ text: String) -> String {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
      .map { $0.trimmingCharacters(in: .whitespaces) }
    var output = ""
    var previous = ""
    for (index, line) in lines.enumerated() {
      if index > 0 {
        if line.isEmpty || previous.isEmpty || isListLine(line) || isListLine(previous) {
          output += "\n"
        } else if let last = previous.unicodeScalars.last, let first = line.unicodeScalars.first,
          !isCJK(last), !isCJK(first)
        {
          output += " "
        }
      }
      output += line
      previous = line
    }
    return output
  }

  private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF,
      0x20000...0x323AF:
      return true
    default: return false
    }
  }

  private static func isListLine(_ line: String) -> Bool {
    line.range(
      of: #"^(?:[-*•·] |\d+[.)、] ?|[一二三四五六七八九十]+、)"#,
      options: .regularExpression) != nil
  }
}

final class OCRTextView: NSTextView {
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command else {
      return super.performKeyEquivalent(with: event)
    }
    switch event.charactersIgnoringModifiers?.lowercased() {
    case "a": selectAll(nil)
    case "c": copy(nil)
    case "v": paste(nil)
    case "x": cut(nil)
    case "z": undoManager?.undo()
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}

/// A normal, nonmodal window: never starts a nested AppKit run loop.
@MainActor
final class ResultPanel: NSObject, NSWindowDelegate {
  let panel: DismissiblePanel
  let textView = OCRTextView()
  private let status = NSTextField(labelWithString: "")
  private let progress = NSProgressIndicator()
  private let copyButton = NSButton(title: "复制文字", target: nil, action: nil)
  private let closeButton = NSButton(title: "关闭", target: nil, action: nil)
  private let mergeButton = NSButton(title: "合并段落复制", target: nil, action: nil)
  private let retryButton = NSButton(title: "重试", target: nil, action: nil)
  private let reselectButton = NSButton(title: "重新框选", target: nil, action: nil)
  var onClose: (() -> Void)?
  var onRetry: (() -> Void)?
  var onReselect: (() -> Void)?

  override init() {
    panel = DismissiblePanel(
      contentRect: NSRect(x: 0, y: 0, width: 560, height: 360),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    super.init()
    panel.title = "Snapin · 文字识别"
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.delegate = self
    panel.minSize = NSSize(width: 480, height: 260)
    guard let root = panel.contentView else { return }
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.borderType = .noBorder
    scroll.wantsLayer = true
    scroll.layer?.cornerRadius = 8
    scroll.layer?.masksToBounds = true
    textView.isEditable = true
    textView.isRichText = false
    textView.allowsUndo = true
    textView.font = .systemFont(ofSize: 16)
    textView.textContainerInset = NSSize(width: 14, height: 14)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.frame = NSRect(x: 0, y: 0, width: 520, height: 240)
    textView.minSize = NSSize(width: 0, height: 0)
    textView.maxSize = NSSize(
      width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.textContainer?.widthTracksTextView = true
    textView.autoresizingMask = [.width]
    scroll.documentView = textView
    status.lineBreakMode = .byTruncatingTail
    status.font = .systemFont(ofSize: 12)
    status.textColor = .secondaryLabelColor
    progress.style = .spinning
    progress.controlSize = .small
    progress.isDisplayedWhenStopped = false
    copyButton.target = self
    copyButton.action = #selector(copyText)
    copyButton.bezelStyle = .rounded
    closeButton.target = self
    closeButton.action = #selector(close)
    closeButton.bezelStyle = .rounded
    closeButton.keyEquivalent = "\u{1b}"
    mergeButton.target = self
    mergeButton.action = #selector(copyMerged)
    mergeButton.bezelStyle = .rounded
    retryButton.target = self
    retryButton.action = #selector(retry)
    retryButton.bezelStyle = .rounded
    reselectButton.target = self
    reselectButton.action = #selector(reselect)
    reselectButton.bezelStyle = .rounded
    reselectButton.toolTip = "取消当前识别，重新选择更清晰的文字区域"
    for view in [
      scroll, status, progress, copyButton, closeButton, mergeButton, retryButton, reselectButton,
    ] {
      view.translatesAutoresizingMaskIntoConstraints = false
      root.addSubview(view)
    }
    NSLayoutConstraint.activate([
      status.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
      status.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
      status.trailingAnchor.constraint(equalTo: progress.leadingAnchor, constant: -10),
      progress.trailingAnchor.constraint(equalTo: reselectButton.leadingAnchor, constant: -10),
      progress.centerYAnchor.constraint(equalTo: status.centerYAnchor),
      reselectButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      reselectButton.centerYAnchor.constraint(equalTo: status.centerYAnchor),
      scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
      scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      scroll.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 14),
      scroll.bottomAnchor.constraint(equalTo: closeButton.topAnchor, constant: -14),
      closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
      closeButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
      copyButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -10),
      copyButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
      mergeButton.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -8),
      mergeButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
      retryButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
      retryButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
    ])
    panel.center()
  }

  func show(
    title: String, message: String, busy: Bool = false, copyEnabled: Bool = false,
    retryEnabled: Bool = false, reselectEnabled: Bool = false
  ) {
    panel.title = title
    textView.string = message
    status.stringValue = busy ? "本地识别中，可随时取消，不影响继续截图" : (copyEnabled ? "识别完成，文字已复制到剪贴板" : "提示")
    copyButton.isEnabled = copyEnabled
    copyButton.title = "原文复制"
    mergeButton.isHidden = !copyEnabled
    retryButton.isHidden = !retryEnabled
    reselectButton.isHidden = !reselectEnabled
    textView.isEditable = copyEnabled
    closeButton.title = busy ? "取消识别" : "关闭"
    if busy { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    if copyEnabled { panel.makeFirstResponder(textView) }
  }

  @objc private func retry() { onRetry?() }
  @objc private func reselect() { onReselect?() }
  @objc private func copyMerged() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(OCRCopyFormat.merged(textView.string), forType: .string)
    status.stringValue = "已合并复制，保留段落和列表换行"
  }

  @objc private func copyText() {
    guard !textView.string.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(textView.string, forType: .string)
    status.stringValue = "已复制"
  }
  @objc private func close() { panel.performClose(nil) }
  func windowWillClose(_ notification: Notification) { onClose?() }
}

@MainActor
final class OCRFlow {
  static let shared = OCRFlow()
  let coordinator: OCRCoordinator
  private let copyText: (String) -> Bool
  private let notify: (OCRNoticeContent, (() -> Void)?) -> Void
  var onReselect: (() -> Void)?
  private var historyEntryID: String?

  init(coordinator: OCRCoordinator = OCRCoordinator(service: VisionOCRService()),
    copyText: @escaping (String) -> Bool = { text in
      NSPasteboard.general.clearContents()
      return NSPasteboard.general.setString(text, forType: .string)
    },
    notify: @escaping (OCRNoticeContent, (() -> Void)?) -> Void = { OCRNotice.shared.show($0, action: $1) }
  ) {
    self.coordinator = coordinator
    self.copyText = copyText
    self.notify = notify
    coordinator.onChange = { [weak self] state in
      guard let self else { return }
      switch state {
      case .recognizing:
        notify(.recognizing, { [weak self] in self?.coordinator.cancel() })
      case .succeeded(let text):
        HistoryStore.shared.updateOCRText(text, for: historyEntryID)
        historyEntryID = nil
        notify(copyText(text) ? .copied : .copyFailed, nil)
      case .failed(let error):
        historyEntryID = nil
        notify(.failed(error), onReselect == nil ? nil : { [weak self] in
          self?.notify(.hidden, nil)
          self?.onReselect?()
        })
      case .idle, .cancelled:
        historyEntryID = nil
        notify(.hidden, nil)
      }
    }
  }
  func start(_ image: CGImage) {
    coordinator.start(image)
  }
  func start(_ image: CGImage, historyEntryID: String?) {
    self.historyEntryID = historyEntryID
    coordinator.start(image)
  }
}

@MainActor
enum Feedback {
  static func show(_ message: String) { FeedbackNotice.shared.show(message) }
  static func show(title: String, message: String) { FeedbackNotice.shared.show(message) }
}
