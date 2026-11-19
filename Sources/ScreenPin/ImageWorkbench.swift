import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ImageWorkbenchMode: Int, Sendable { case horizontal, vertical, compare }
enum ImageWorkbenchError: LocalizedError {
  case count, oversized, invalidImage, mismatchedDimensions
  var errorDescription: String? {
    switch self {
    case .count: "请选择 2–3 张图片；差异对比需要 2 张。"
    case .oversized: "图片过大，请缩小后重试（输出最多 600 万像素）。"
    case .invalidImage: "无法读取图片，请选择 PNG、JPEG 或其他静态图片。"
    case .mismatchedDimensions: "两张图片尺寸不同，无法直接对比。"
    }
  }
}
struct ImageWorkbenchOutput: @unchecked Sendable {
  let image: CGImage
  let summary: String
}

/// Independent of UI so import limits and composition can be regression tested.
enum ImageWorkbenchProcessor {
  static let maximumPixels = 6_000_000
  static let maximumInputBytes: Int64 = 32 * 1_024 * 1_024

  static func encodeClipboardImage(_ image: CGImage) throws -> Data {
    try Task.checkCancellation()
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else { throw ImageWorkbenchError.invalidImage }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw ImageWorkbenchError.invalidImage }
    try Task.checkCancellation()
    return data as Data
  }

  static func validateDimensions(_ dimensions: [(Int, Int)], mode: ImageWorkbenchMode) throws {
    guard (2...3).contains(dimensions.count), mode != .compare || dimensions.count == 2 else { throw ImageWorkbenchError.count }
    guard dimensions.allSatisfy({ $0.0 > 0 && $0.1 > 0 && $0.0 <= 16_384 && $0.1 <= 16_384 && $0.0 <= maximumPixels / $0.1 }),
      dimensions.reduce(0, { $0 + $1.0 * $1.1 }) <= maximumPixels * 2 else { throw ImageWorkbenchError.oversized }
    if mode == .compare {
      guard dimensions[0].0 == dimensions[1].0, dimensions[0].1 == dimensions[1].1 else { throw ImageWorkbenchError.mismatchedDimensions }
    } else {
      let gap = 16 * (dimensions.count - 1)
      let width = mode == .horizontal ? dimensions.reduce(gap) { $0 + $1.0 } : dimensions.map(\.0).max()!
      let height = mode == .vertical ? dimensions.reduce(gap) { $0 + $1.1 } : dimensions.map(\.1).max()!
      guard width <= 16_384, height <= 16_384, width <= maximumPixels / height else { throw ImageWorkbenchError.oversized }
    }
  }

  static func process(urls: [URL], mode: ImageWorkbenchMode) throws -> ImageWorkbenchOutput {
    guard (2...3).contains(urls.count), mode != .compare || urls.count == 2 else { throw ImageWorkbenchError.count }
    var sources: [CGImageSource] = []
    var dimensions: [(Int, Int)] = []
    var totalBytes = 0
    // Preflight all headers and combined dimensions before decoding any bitmap.
    for url in urls {
      try Task.checkCancellation()
      guard ImportedContentLimits.acceptsRegularFile(at: url, maximumBytes: maximumInputBytes) else { throw ImageWorkbenchError.oversized }
      let data = try Data(contentsOf: url, options: .mappedIfSafe)
      totalBytes += data.count
      guard data.count <= maximumInputBytes, totalBytes <= 64 * 1_024 * 1_024 else { throw ImageWorkbenchError.oversized }
      guard ImportedContentLimits.acceptsImage(data: data),
        let source = CGImageSourceCreateWithData(data as CFData, nil),
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { throw ImageWorkbenchError.invalidImage }
      sources.append(source); dimensions.append((width, height))
    }
    try validateDimensions(dimensions, mode: mode)
    let images = try sources.map { source -> CGImage in
      try Task.checkCancellation()
      guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { throw ImageWorkbenchError.invalidImage }
      return image
    }
    try Task.checkCancellation()
    if mode == .compare {
      let (image, comparison) = try AgentImageComposition.compare(images[0], images[1], threshold: 24, ignoreRegions: [], maximumBytes: maximumPixels * 4)
      return .init(image: image, summary: String(format: "红色标出差异 · %.1f%% 像素变化", comparison.changedFraction * 100))
    }
    let image = try AgentImageComposition.combine(images, horizontal: mode == .horizontal, gap: 16, maximumBytes: maximumPixels * 4)
    return .init(image: image, summary: "\(image.width) × \(image.height) · \(images.count) 张图片")
  }
}

@MainActor
private final class WorkbenchPreview: NSImageView {
  override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
}

@MainActor
final class ImageWorkbench: NSObject, NSWindowDelegate {
  static let shared = ImageWorkbench()
  private var window: NSWindow?
  private var worker: Task<ImageWorkbenchOutput, Error>?
  private let copyOperation = ImageDeliveryOperation()
  private var generation = UUID()
  private var urls: [URL] = []
  private var result: CGImage?
  private var imageView = NSImageView()
  private var status = NSTextField(labelWithString: "选择 2–3 张图片，拼接或对比")
  private var files = NSTextField(labelWithString: "")
  private var mode = NSSegmentedControl()
  private var copyButton = NSButton()
  private var editButton = NSButton()

  func show() {
    if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    panel.title = "图片拼接与对比"; panel.isReleasedWhenClosed = false; panel.delegate = self
    panel.minSize = NSSize(width: 460, height: 320)
    let root = NSView(); panel.contentView = root
    let choose = NSButton(title: "选择图片…", target: self, action: #selector(chooseImages))
    choose.toolTip = "选择 2–3 张图片"
    mode = NSSegmentedControl(labels: ["横向", "纵向", "对比"], trackingMode: .selectOne, target: self, action: #selector(modeChanged))
    mode.selectedSegment = 0; mode.toolTip = "排列方式或差异对比"
    let header = NSStackView(views: [choose, mode]); header.orientation = .horizontal; header.spacing = 12
    files = NSTextField(labelWithString: ""); files.font = .systemFont(ofSize: 11); files.textColor = .secondaryLabelColor
    files.lineBreakMode = .byTruncatingMiddle
    files.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    files.identifier = NSUserInterfaceItemIdentifier("workbench.files")
    imageView = WorkbenchPreview(); imageView.imageScaling = .scaleProportionallyUpOrDown
    imageView.identifier = NSUserInterfaceItemIdentifier("workbench.preview")
    imageView.wantsLayer = true; imageView.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
    imageView.layer?.cornerRadius = 8
    status = NSTextField(labelWithString: "选择 2–3 张图片，拼接或对比")
    status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
    status.lineBreakMode = .byTruncatingTail
    copyButton = NSButton(title: "复制", target: self, action: #selector(copyResult)); copyButton.toolTip = "复制结果"
    editButton = NSButton(title: "编辑", target: self, action: #selector(editResult)); editButton.toolTip = "继续标注"
    copyButton.isEnabled = false; editButton.isEnabled = false
    let footer = NSStackView(views: [copyButton, editButton]); footer.spacing = 8
    for view in [header, files, imageView, status, footer] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
    NSLayoutConstraint.activate([
      header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), header.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
      header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
      files.leadingAnchor.constraint(equalTo: header.leadingAnchor), files.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16), files.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
      imageView.topAnchor.constraint(equalTo: files.bottomAnchor, constant: 10), imageView.leadingAnchor.constraint(equalTo: header.leadingAnchor), imageView.trailingAnchor.constraint(equalTo: files.trailingAnchor),
      imageView.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -10),
      status.leadingAnchor.constraint(equalTo: header.leadingAnchor), status.trailingAnchor.constraint(equalTo: files.trailingAnchor),
      status.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
      footer.trailingAnchor.constraint(equalTo: files.trailingAnchor), footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
    ])
    window = panel; panel.center(); panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func chooseImages() {
    guard let window else { return }
    let dialog = NSOpenPanel(); dialog.allowedContentTypes = [.image]; dialog.allowsMultipleSelection = true
    dialog.canChooseDirectories = false; dialog.prompt = "选择"; dialog.message = "选择 2–3 张图片；差异对比请选 2 张同尺寸图片。"
    dialog.beginSheetModal(for: window) { [weak self] response in
      guard response == .OK, let self, self.window != nil else { return }
      self.urls = dialog.urls
      self.files.stringValue = dialog.urls.map(\.lastPathComponent).joined(separator: " · ")
      self.files.toolTip = self.files.stringValue
      self.render()
    }
  }
  @objc private func modeChanged() { render() }
  private func render() {
    worker?.cancel(); copyOperation.invalidate()
    generation = UUID(); result = nil; imageView.image = nil
    copyButton.isEnabled = false; editButton.isEnabled = false
    guard !urls.isEmpty else { return }
    let token = generation, selected = urls, selectedMode = ImageWorkbenchMode(rawValue: mode.selectedSegment) ?? .horizontal
    status.stringValue = "正在处理…"
    let job = Task.detached(priority: .userInitiated) { try ImageWorkbenchProcessor.process(urls: selected, mode: selectedMode) }
    worker = job
    Task { [weak self] in
      do {
        let output = try await job.value
        guard let self, self.generation == token, self.window != nil else { return }
        self.result = output.image; self.imageView.image = NSImage(cgImage: output.image, size: .zero)
        self.status.stringValue = output.summary; self.status.toolTip = output.summary
        self.copyButton.isEnabled = true; self.editButton.isEnabled = true; self.worker = nil
      } catch {
        guard let self, self.generation == token, self.window != nil else { return }
        self.status.stringValue = (error as? ImageWorkbenchError)?.localizedDescription ?? "处理失败，请更换较小的静态图片重试。"
        self.status.toolTip = self.status.stringValue; self.worker = nil
      }
    }
  }
  @objc private func copyResult() {
    guard let result, let request = copyOperation.begin() else { return }
    let token = generation
    copyButton.isEnabled = false; status.stringValue = "正在复制…"
    let task = Task { [weak self] in
      let data = await ImageClipboard.prepareTIFF(result)
      guard let self, !Task.isCancelled, self.generation == token, self.window != nil,
        self.copyOperation.isCurrent(request) else { return }
      defer { self.copyOperation.finish(request); self.copyButton.isEnabled = true }
      self.status.stringValue = data.map { ImageClipboard.commitPreparedTIFF($0) } == true
        ? "已复制" : "复制失败，请重试"
    }
    copyOperation.attach(task, for: request)
  }
  @objc private func editResult() {
    guard let result else { return }
    guard !HistoryEditor.shared.isOpen else {
      status.stringValue = "请先完成或关闭当前编辑窗口。"
      return
    }
    HistoryEditor.shared.show(image: result, title: "Snapin · 编辑组合图片")
  }
  func windowWillClose(_ notification: Notification) {
    worker?.cancel(); worker = nil; copyOperation.invalidate()
    generation = UUID(); urls = []; result = nil
    imageView.image = nil; window = nil
  }
}
