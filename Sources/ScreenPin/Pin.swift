import AppKit
import OSLog
import UniformTypeIdentifiers

enum PinGeometry {
  static func recoveredFrame(_ frame: CGRect, screens: [CGRect]) -> CGRect {
    guard !screens.contains(where: {
      let overlap = frame.intersection($0)
      return !overlap.isNull && overlap.width > 0 && overlap.height > 0
    }) else { return frame }
    return visibleFrame(frame, screens: screens)
  }
  static func visibleFrame(_ frame: CGRect, screens: [CGRect]) -> CGRect {
    guard
      let screen = screens.first(where: { $0.contains(frame.origin) })
        ?? screens.min(by: {
          hypot($0.midX - frame.midX, $0.midY - frame.midY)
            < hypot($1.midX - frame.midX, $1.midY - frame.midY)
        })
    else { return frame }
    return CGRect(
      x: max(screen.minX, min(frame.minX, screen.maxX - frame.width)),
      // Keep the top edge reachable even after restoring a very tall image to 100%.
      y: frame.height > screen.height
        ? screen.maxY - frame.height
        : max(screen.minY, min(frame.minY, screen.maxY - frame.height)),
      width: frame.width, height: frame.height)
  }
  static func scaledFrame(_ frame: CGRect, size: CGSize, anchor: CGPoint) -> CGRect {
    let fraction = CGPoint(
      x: (anchor.x - frame.minX) / max(1, frame.width),
      y: (anchor.y - frame.minY) / max(1, frame.height))
    return CGRect(
      x: anchor.x - fraction.x * size.width, y: anchor.y - fraction.y * size.height,
      width: size.width, height: size.height)
  }
}

enum PinVisibilityPolicy {
  /// A newly created pin joins an active Solo set without revealing any other hidden pin.
  /// Outside Solo, creation does not invent a new visibility group.
  static func addingPin<ID: Hashable>(_ id: ID, to solo: Set<ID>?) -> Set<ID>? {
    guard var solo else { return nil }
    solo.insert(id)
    return solo
  }
}

final class PinPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) {
    if (contentView as? PinView)?.exitInteractionMode() != true { close() }
  }
  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, let pin = contentView as? PinView,
      pin.isSelectingText || pin.annotationEditor != nil, pin.handleInteractionKey(event) { return }
    super.sendEvent(event)
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let pin = contentView as? PinView, pin.isSelectingText,
      pin.handleInteractionKey(event) { return true }
    return super.performKeyEquivalent(with: event)
  }
  override func close() {
    (contentView as? PinView)?.cancelImageOperations()
    super.close()
  }
}

@MainActor
final class PinView: NSView, NSDraggingSource {
  let id = UUID()
  private(set) var image: NSImage {
    willSet { cancelImageOperations() }
  }
  static let maximumZoom: CGFloat = 5
  private static let snapDistance = log(CGFloat(1.04))
  private static let releaseDistance = log(CGFloat(1.06))
  private(set) var zoom: CGFloat = 1
  private var minimumZoom: CGFloat = 0.01
  // Non-nil only after continuous input has landed on actual size.
  private var travelAtActualSize: CGFloat?
  private(set) var isLocked = false
  private let badge = NSTextField(labelWithString: "100%")
  private var badgeTask: Task<Void, Never>?
  private let deliveryOperation = ImageDeliveryOperation()
  var prepareCopyImage: (CGImage) async -> Data? = { await ImageClipboard.prepareTIFF($0) }
  var commitCopyImage: (Data) -> Bool = { ImageClipboard.commitPreparedTIFF($0) }
  private var lockItem: NSMenuItem?
  private var dragAnchor: CGPoint?
  private var originalOrigin: CGPoint?
  private var exportDragStart: CGPoint?
  private var cropStart: CGPoint?
  private var cropRect: CGRect?
  private(set) var isCropping = false
  private let textSelection = PinTextSelection()
  private let textPasteboard: NSPasteboard
  private static let textLog = Logger(subsystem: "local.screenpin.app", category: "PinLiveText")
  var isSelectingText: Bool { textSelection.isActive }
  private var annotationDocument: PinAnnotationDocument?
  private(set) var annotationEditor: PinAnnotationEditor?
  var groupID: UUID?
  var isSelected = false { didSet { needsDisplay = true } }

  init(image: NSImage, textPasteboard: NSPasteboard = .general) {
    self.image = image
    self.textPasteboard = textPasteboard
    minimumZoom = min(1, 24 / max(1, min(image.size.width, image.size.height)))
    super.init(frame: NSRect(origin: .zero, size: image.size))
    badge.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    badge.textColor = .white
    badge.backgroundColor = NSColor.black.withAlphaComponent(0.75)
    badge.drawsBackground = true
    badge.isHidden = true
    addSubview(badge)
    registerForDraggedTypes([.fileURL, .png, .tiff, .string])
    let menu = NSMenu()
    for (title, key, action) in [
      ("选择文字", "t", #selector(beginTextSelection)),
      ("画矩形", "r", #selector(beginRectangleAnnotation)),
      ("画箭头", "a", #selector(beginArrowAnnotation)),
    ] {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = []
      item.target = self
      menu.addItem(item)
    }
    menu.addItem(.separator())
    for (title, action) in [
      ("复制图片", #selector(copyImage)), ("识别文字", #selector(ocr)),
      ("保存图片…", #selector(saveImage)), ("裁剪图片…", #selector(beginCrop)),
      ("向左旋转", #selector(rotateLeft)), ("向右旋转", #selector(rotateRight)),
      ("水平翻转", #selector(flipHorizontal)), ("垂直翻转", #selector(flipVertical)),
      ("锁定位置", #selector(toggleLock)), ("置顶 / 普通窗口", #selector(toggleFloating)),
      ("在所有桌面显示", #selector(toggleAllSpaces)),
      ("鼠标穿透（菜单栏可恢复）", #selector(enableClickThrough)),
      ("将所选贴图编组", #selector(groupSelected)), ("取消当前编组", #selector(ungroup)),
      ("Solo 显示所选贴图", #selector(toggleSolo)),
      ("自动备份恢复贴图（敏感图片慎用）", #selector(toggleRecovery)),
      ("恢复原尺寸", #selector(resetSize)), ("关闭贴图", #selector(closePin)),
    ] {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      menu.addItem(item)
      if action == #selector(toggleLock) { lockItem = item }
    }
    self.menu = menu
    toolTip = "拖动以移动 · T 选字 · R 矩形 · A 箭头 · ⌥ 拖出 PNG"
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  override var acceptsFirstResponder: Bool { true }
  override var needsPanelToBecomeKey: Bool { true }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { cancelImageOperations() }
    refreshControls()
  }
  func refreshControls() {
    window?.invalidateCursorRects(for: self)
  }
  override func layout() {
    super.layout()
    refreshControls()
    guard !badge.isHidden else { return }
    badge.sizeToFit()
    // A magnified pin can extend beyond several screen edges. Keep the percentage
    // inside the part the user is looking at, even when the pin's origin is offscreen.
    var visible = bounds
    if let window {
      let pointer = NSEvent.mouseLocation
      let screen = window.frame.contains(pointer)
        ? NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? window.screen : window.screen
      if let screen {
        let intersection = bounds.intersection(convert(window.convertFromScreen(screen.visibleFrame), from: nil))
        if !intersection.isEmpty { visible = intersection }
      }
    }
    badge.setFrameOrigin(CGPoint(
      x: visible.minX + min(12, max(0, visible.width - badge.frame.width)),
      y: visible.minY + min(12, max(0, visible.height - badge.frame.height))))
  }
  override func resetCursorRects() {
    addCursorRect(bounds, cursor: isLocked ? .arrow : .openHand)
  }
  override func draw(_ dirtyRect: NSRect) {
    // The editor draws the unmodified base and its current vectors. Repainting the
    // flattened pin underneath would show deleted marks through transparent pixels.
    guard annotationEditor == nil else { return }
    image.draw(in: bounds)
    if isSelected {
      NSColor.controlAccentColor.withAlphaComponent(0.8).setStroke()
      let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)); path.lineWidth = 2; path.stroke()
    }
    if let cropRect {
      NSColor.black.withAlphaComponent(0.35).setFill(); bounds.fill()
      NSGraphicsContext.current?.saveGraphicsState()
      NSBezierPath(rect: cropRect).addClip(); image.draw(in: bounds)
      NSGraphicsContext.current?.restoreGraphicsState()
      NSColor.white.withAlphaComponent(0.9).setStroke()
      let path = NSBezierPath(rect: cropRect); path.lineWidth = 1; path.stroke()
    }
  }
  override func mouseDown(with event: NSEvent) {
    exportDragStart = nil
    dragAnchor = nil
    originalOrigin = nil
    window?.makeKey()
    window?.makeFirstResponder(self)
    if isCropping {
      cropStart = convert(event.locationInWindow, from: nil); cropRect = nil; return
    }
    Pin.select(window: window as? PinPanel, extending: event.modifierFlags.contains(.command))
    if event.modifierFlags.contains(.option) {
      exportDragStart = event.locationInWindow
      return
    }
    guard !isLocked else { return }
    if event.clickCount == 2 {
      resetSize()
      return
    }
    dragAnchor = NSEvent.mouseLocation
    originalOrigin = window?.frame.origin
  }
  override func mouseDragged(with event: NSEvent) {
    if isCropping, let start = cropStart {
      let point = convert(event.locationInWindow, from: nil)
      cropRect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y),
        width: abs(point.x - start.x), height: abs(point.y - start.y)).intersection(bounds)
      needsDisplay = true; return
    }
    if let start = exportDragStart {
      if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 3 {
        startFileDrag(with: event)
      }
      return
    }
    guard !isLocked, let anchor = dragAnchor, let origin = originalOrigin else { return }
    let point = NSEvent.mouseLocation
    window?.setFrameOrigin(
      CGPoint(x: origin.x + point.x - anchor.x, y: origin.y + point.y - anchor.y))
  }
  override func mouseUp(with event: NSEvent) {
    exportDragStart = nil
    if isCropping { commitCrop(); return }
    dragAnchor = nil
    originalOrigin = nil
  }
  private func startFileDrag(with event: NSEvent) {
    guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    exportDragStart = nil
    let payload = PinDragPayload(image: pixels)
    let item = NSDraggingItem(pasteboardWriter: PinDragProvider(payload: payload))
    let size = image.size
    let scale = min(1, 120 / max(size.width, size.height, 1))
    let preview = CGSize(width: size.width * scale, height: size.height * scale)
    let point = convert(event.locationInWindow, from: nil)
    item.setDraggingFrame(CGRect(origin: CGPoint(x: point.x - preview.width / 2,
      y: point.y - preview.height / 2), size: preview), contents: image)
    payload.prepare()
    beginDraggingSession(with: [item], event: event, source: self)
  }
  func draggingSession(_ session: NSDraggingSession,
    sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard sender.draggingSource as? PinView !== self else { return [] }
    return PinImport.canImport(sender.draggingPasteboard) ? .copy : []
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard sender.draggingSource as? PinView !== self else { return false }
    return Pin.showImported(from: sender.draggingPasteboard, near: NSEvent.mouseLocation) > 0
  }
  override func scrollWheel(with event: NSEvent) {
    if event.modifierFlags.contains(.shift) {
      adjustOpacity(by: event.scrollingDeltaY / 200)
    } else {
      let delta = event.scrollingDeltaY
      // Trackpads report pixel deltas, traditional wheels report lines.
      let input = event.hasPreciseScrollingDeltas ? delta / 160 : max(-4, min(4, delta)) * log(1.10)
      applyZoomInput(logDelta: input, anchor: window?.convertPoint(toScreen: event.locationInWindow),
        momentum: !event.momentumPhase.isEmpty)
    }
  }
  override func magnify(with event: NSEvent) {
    guard event.magnification > -1 else { return }
    applyZoomInput(logDelta: log1p(event.magnification),
      anchor: window?.convertPoint(toScreen: event.locationInWindow))
  }

  func applyZoomInput(logDelta: CGFloat, anchor: CGPoint? = nil, momentum: Bool = false) {
    guard window != nil, annotationEditor == nil, !isLocked, logDelta.isFinite, logDelta != 0 else { return }
    var next = log(zoom) + logDelta
    if let travel = travelAtActualSize {
      // Inertia may land on 100%, but only intentional motion can pull it free.
      guard !momentum else { return }
      let total = (travel.sign == logDelta.sign ? travel : 0) + logDelta
      if abs(total) <= Self.releaseDistance {
        travelAtActualSize = total
        return
      }
      next = total - (total > 0 ? Self.releaseDistance : -Self.releaseDistance)
      travelAtActualSize = nil
    } else if (zoom < 1 && logDelta > 0 && next >= -Self.snapDistance)
      || (zoom > 1 && logDelta < 0 && next <= Self.snapDistance) {
      travelAtActualSize = 0
      applyZoom(1, anchor: anchor)
      return
    }
    applyZoom(next >= log(Self.maximumZoom) ? Self.maximumZoom : exp(next), anchor: anchor)
  }
  func adjustOpacity(by delta: CGFloat) {
    guard let window else { return }
    window.alphaValue = max(0.2, min(1, window.alphaValue + delta))
    showBadge("透明度 \(Int((window.alphaValue * 100).rounded()))%")
  }
  func resize(to value: CGFloat, anchor: CGPoint? = nil) {
    guard value.isFinite else { return }
    travelAtActualSize = nil
    applyZoom(value, anchor: anchor)
  }
  private func applyZoom(_ value: CGFloat, anchor: CGPoint?) {
    guard let window else { return }
    zoom = max(minimumZoom, min(Self.maximumZoom, value))
    let size = CGSize(width: image.size.width * zoom, height: image.size.height * zoom)
    let previousFrame = window.frame
    let frame = PinGeometry.scaledFrame(
      previousFrame, size: size,
      anchor: anchor ?? CGPoint(x: previousFrame.midX, y: previousFrame.midY))
    if previousFrame != frame {
      window.setFrame(frame, display: true)
      // windowDidMove handles recovery when the anchor moves the frame origin.
      if window.frame.origin == previousFrame.origin && window.frame.size != previousFrame.size {
        Pin.changed()
      }
    }
    showBadge("\(Int((zoom * 100).rounded()))%")
  }
  func setInitialZoom(_ value: CGFloat) {
    guard value.isFinite, value > 0 else { return }
    travelAtActualSize = nil
    zoom = min(Self.maximumZoom, value)
    // A fitted very long image may begin smaller than the normal minimum.
    // Preserve that baseline, so its first wheel event never jumps in size.
    minimumZoom = min(minimumZoom, value)
  }
  private func showBadge(_ text: String) {
    badgeTask?.cancel()
    badge.stringValue = text
    badge.isHidden = false
    needsLayout = true
    badgeTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
      self?.badge.isHidden = true
    }
  }
  @objc func toggleLock() {
    travelAtActualSize = nil
    isLocked.toggle()
    window?.invalidateCursorRects(for: self)
    dragAnchor = nil
    originalOrigin = nil
    lockItem?.state = isLocked ? .on : .off
    showBadge(isLocked ? "位置已锁定" : "位置已解锁")
  }
  @objc func enableClickThrough() {
    window?.ignoresMouseEvents = true
    refreshControls()
    Feedback.show("贴图已穿透；从菜单栏「恢复所有贴图交互」恢复。")
  }
  @objc func resetSize() {
    guard !isLocked else { return }
    resize(to: 1)
    if let window {
      window.setFrame(
        PinGeometry.visibleFrame(window.frame, screens: NSScreen.screens.map(\.visibleFrame)),
        display: true)
    }
  }
  @objc func beginCrop() {
    guard !isLocked, annotationEditor == nil else { return }
    _ = exitInteractionMode(reason: "crop")
    isCropping = true; cropRect = nil; cropStart = nil
    showBadge("拖动选择保留区域 · Esc 取消")
    NSCursor.crosshair.set()
  }
  private func commitCrop() {
    defer { isCropping = false; cropStart = nil; cropRect = nil; needsDisplay = true }
    guard let cropRect, cropRect.width >= 4, cropRect.height >= 4,
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { showBadge("裁剪已取消"); return }
    let scaleX = CGFloat(cg.width) / max(1, bounds.width)
    let scaleY = CGFloat(cg.height) / max(1, bounds.height)
    let pixels = CGRect(x: cropRect.minX * scaleX,
      y: (bounds.height - cropRect.maxY) * scaleY,
      width: cropRect.width * scaleX, height: cropRect.height * scaleY).integral
    guard let cropped = cg.cropping(to: pixels) else { return }
    annotationDocument = nil
    // Preserve the source pixel density. The crop rectangle is in zoomed view points.
    let logicalSize = CGSize(width: CGFloat(cropped.width) * image.size.width / CGFloat(cg.width),
      height: CGFloat(cropped.height) * image.size.height / CGFloat(cg.height))
    image = NSImage(cgImage: cropped, size: logicalSize)
    travelAtActualSize = nil
    minimumZoom = min(zoom, 1, 24 / max(1, min(logicalSize.width, logicalSize.height)))
    if let window {
      let frame = CGRect(x: window.frame.minX + cropRect.minX,
        y: window.frame.minY + cropRect.minY, width: logicalSize.width * zoom, height: logicalSize.height * zoom)
      window.setFrame(frame, display: true)
    }
    Pin.changed()
  }
  @objc func rotateLeft() { transform(rotation: 90) }
  @objc func rotateRight() { transform(rotation: -90) }
  @objc func flipHorizontal() { transform(flipX: true) }
  @objc func flipVertical() { transform(flipY: true) }
  private func transform(rotation degrees: CGFloat = 0, flipX: Bool = false, flipY: Bool = false) {
    guard !isLocked, annotationEditor == nil, let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let transformed = PinImageTransform.render(source, rotation: degrees, flipX: flipX, flipY: flipY)
    else { return }
    let oldCenter = CGPoint(x: window?.frame.midX ?? 0, y: window?.frame.midY ?? 0)
    let rotated = degrees != 0
    annotationDocument = nil
    image = NSImage(cgImage: transformed,
      size: rotated ? CGSize(width: image.size.height, height: image.size.width) : image.size)
    if rotated, let window {
      let size = CGSize(width: window.frame.height, height: window.frame.width)
      window.setFrame(CGRect(x: oldCenter.x - size.width / 2, y: oldCenter.y - size.height / 2,
        width: size.width, height: size.height), display: true)
    }
    needsDisplay = true; Pin.changed()
  }
  @objc func toggleFloating() { Pin.toggleFloating(window as? PinPanel) }
  @objc func toggleAllSpaces() { Pin.toggleAllSpaces(window as? PinPanel) }
  @objc func groupSelected() { Pin.groupSelected(including: window as? PinPanel) }
  @objc func ungroup() { Pin.ungroup(window as? PinPanel) }
  @objc func toggleSolo() { Pin.toggleSolo(window as? PinPanel) }
  @objc func toggleRecovery() { Pin.toggleRecovery() }
  @objc func saveImage() {
    guard window != nil,
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let token = deliveryOperation.begin() else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.nameFieldStringValue = "Snapin-\(Int(Date().timeIntervalSince1970)).png"
    deliveryOperation.onCancel = { [weak panel] in panel?.cancel(nil) }
    panel.begin { [weak self] response in
      guard let self, self.deliveryOperation.isCurrent(token) else { return }
      self.deliveryOperation.onCancel = nil
      guard response == .OK, let url = panel.url else {
        self.deliveryOperation.finish(token); return
      }
      let task = Task { [weak self] in
        do {
          let data = try await ImageDelivery.preparePNG(cg)
          let staged = try await ImageDelivery.stage(data, for: url)
          defer { staged.discard() }
          guard let self else { return }
          try staged.commit(to: url) {
            try Task.checkCancellation()
            guard self.deliveryOperation.isCurrent(token), self.window != nil
            else { throw CancellationError() }
          }
          self.deliveryOperation.finish(token)
        } catch {
          guard let self, self.deliveryOperation.isCurrent(token) else { return }
          self.deliveryOperation.finish(token)
          if !Task.isCancelled { Feedback.show("保存失败，请重试") }
        }
      }
      self.deliveryOperation.attach(task, for: token)
    }
  }
  func cancelImageOperations() {
    deliveryOperation.invalidate()
    textSelection.invalidateImage()
    annotationEditor?.dismiss()
    annotationEditor = nil
    exportDragStart = nil
  }
  @objc func beginTextSelection() {
    guard let window, !isCropping, annotationEditor == nil, !isSelectingText else { return }
    prepareForInteraction(in: window)
    textSelection.start(in: self, image: image.cgImage(forProposedRect: nil, context: nil, hints: nil)) { [weak self] message in
      guard let self else { return }
      self.window?.makeFirstResponder(self)
      showBadge(message)
    }
  }
  @objc func beginRectangleAnnotation() { beginAnnotation(.rect) }
  @objc func beginArrowAnnotation() { beginAnnotation(.arrow) }

  private func prepareForInteraction(in window: NSWindow) {
    deliveryOperation.invalidate()
    exportDragStart = nil
    dragAnchor = nil
    originalOrigin = nil
    badge.isHidden = true
    Pin.select(window: window as? PinPanel, extending: false)
    window.makeKey()
    window.makeFirstResponder(self)
  }

  private func beginAnnotation(_ tool: Tool) {
    guard let window, !isCropping else { return }
    if let annotationEditor { annotationEditor.selectTool(tool); return }
    if isSelectingText { exitInteractionMode(reason: "annotation") }
    prepareForInteraction(in: window)
    guard let editor = PinAnnotationEditor(image: image, document: annotationDocument, tool: tool,
      completion: { [weak self] result in
        guard let self, annotationEditor != nil else { return }
        annotationEditor = nil
        needsDisplay = true
        if let result {
          image = result.image
          annotationDocument = result.document
          Pin.changed()
        }
        self.window?.makeFirstResponder(self)
      }) else { showBadge("无法标注此贴图"); return }
    annotationEditor = editor
    needsDisplay = true
    editor.attach(to: self)
  }

  @discardableResult
  func exitInteractionMode(reason: String = "escape") -> Bool {
    if let annotationEditor { annotationEditor.cancel(); return true }
    guard isSelectingText else { return false }
    textSelection.stop()
    Self.textLog.info("Selection exited reason=\(reason, privacy: .public)")
    window?.makeFirstResponder(self)
    return true
  }

  fileprivate func handleInteractionKey(_ event: NSEvent) -> Bool {
    let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
    let key = event.charactersIgnoringModifiers?.lowercased()
    if mods == [.command], key == "c", isSelectingText {
      textSelection.copySelectedText(to: textPasteboard)
      return true
    }
    guard mods.isEmpty, !isCropping else { return false }
    if event.keyCode == 53 { return event.isARepeat || exitInteractionMode() }
    if let annotationEditor, [36, 76].contains(event.keyCode) { annotationEditor.apply(); return true }
    switch key {
    case "t" where annotationEditor == nil:
      if !event.isARepeat { beginTextSelection() }
    case "r": beginRectangleAnnotation()
    case "a": beginArrowAnnotation()
    default: return false
    }
    return true
  }

  @objc func copy(_ sender: Any?) {
    if isSelectingText { textSelection.copySelectedText(to: textPasteboard) }
    else if annotationEditor == nil { copyImage() }
  }
  @objc func closePin() { window?.close() }
  @objc func copyImage() {
    guard window != nil,
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let token = deliveryOperation.begin() else { return }
    let prepare = prepareCopyImage
    let task = Task { [weak self] in
      let data = await prepare(cg)
      guard let self, !Task.isCancelled, self.deliveryOperation.isCurrent(token),
        self.window != nil else { return }
      defer { self.deliveryOperation.finish(token) }
      guard let data, self.commitCopyImage(data) else {
        Feedback.show("复制失败，请重试"); return
      }
    }
    deliveryOperation.attach(task, for: token)
  }
  @objc func ocr() {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
    OCRFlow.shared.start(cg)
  }
  override func keyDown(with event: NSEvent) {
    if handleInteractionKey(event) { return }
    if isSelectingText || annotationEditor != nil { super.keyDown(with: event); return }
    if event.keyCode == 53 {
      if isCropping {
        isCropping = false; cropRect = nil; cropStart = nil; needsDisplay = true
        showBadge("裁剪已取消")
      } else { closePin() }
    } else if [123, 124, 125, 126].contains(event.keyCode) {
      let distance: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
      let delta: CGPoint
      switch event.keyCode {
      case 123: delta = CGPoint(x: -distance, y: 0)
      case 124: delta = CGPoint(x: distance, y: 0)
      case 125: delta = CGPoint(x: 0, y: -distance)
      default: delta = CGPoint(x: 0, y: distance)
      }
      Pin.moveSelected(or: window as? PinPanel, by: delta)
    } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c" {
      copyImage()
    } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "o" {
      ocr()
    } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "s" {
      saveImage()
    } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "l" {
      toggleLock()
    } else {
      super.keyDown(with: event)
    }
  }
}

@MainActor
final class Pin: NSObject, NSWindowDelegate {
  private static let shared = Pin()
  private var windows: [PinPanel] = []
  private var hidden = false
  private var soloWindows: Set<ObjectIdentifier>?
  private var isRestoring = false
  private var displayObservation: DisplayLifecycleObservation?

  private override init() {
    super.init()
    displayObservation = DisplayLifecycleObservation { [weak self] in
      guard let self else { return }
      let screens = NSScreen.screens.map(\.visibleFrame)
      guard !screens.isEmpty else { return }
      var moved = false
      for window in windows {
        // Preserve intentional overlap with screen edges, hidden pins and click-through state.
        let recovered = PinGeometry.recoveredFrame(window.frame, screens: screens)
        guard recovered != window.frame else { continue }
        window.setFrame(recovered, display: true)
        moved = true
      }
      if moved { Self.changed() }
    }
  }

  static func show(_ image: NSImage, size: NSSize, origin: CGPoint? = nil) {
    guard image.size.width.isFinite, image.size.width > 0, image.size.height.isFinite, image.size.height > 0,
      size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0 else { return }
    let initialZoom = min(PinView.maximumZoom, size.width / image.size.width)
    let pinSize = CGSize(width: image.size.width * initialZoom, height: image.size.height * initialZoom)
    let startedAt = DispatchTime.now().uptimeNanoseconds
    defer { PerformanceLedger.shared.record(.pin, startedAt: startedAt) }
    let requestedOrigin = origin ?? AppPreferences.shared.lastPinOrigin ?? NSEvent.mouseLocation
    let frame = PinGeometry.visibleFrame(
      CGRect(origin: requestedOrigin, size: pinSize),
      screens: NSScreen.screens.map(\.visibleFrame))
    let panel = PinPanel(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let view = PinView(image: image)
    view.setInitialZoom(initialZoom)
    panel.contentView = view
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.delegate = shared
    shared.windows.append(panel)
    // Creating a pin must not reveal the user's other deliberately hidden images. In Solo,
    // include this new image in the visible set so leaving Solo can still restore the rest.
    shared.hidden = false
    shared.soloWindows = PinVisibilityPolicy.addingPin(ObjectIdentifier(panel), to: shared.soloWindows)
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(view)
    select(window: panel, extending: false)
    changed()
  }
  static func closeAll() {
    let current = shared.windows
    for window in current { window.close() }
  }
  static var count: Int { shared.windows.count }
  static var hasVisiblePins: Bool { shared.windows.contains(where: \.isVisible) }
  /// Metadata only: opening a menu must not encode screenshots or write any image to disk.
  static var managementItems: [PinManagementItem] {
    shared.windows.enumerated().compactMap { index, panel in
      guard let view = panel.contentView as? PinView else { return nil }
      return PinManagementItem(id: view.id, number: index + 1, size: view.image.size,
        isVisible: panel.isVisible, isCurrent: panel.isKeyWindow)
    }
  }
  @discardableResult
  static func locate(_ id: UUID) -> Bool {
    guard let panel = shared.windows.first(where: { ($0.contentView as? PinView)?.id == id })
    else { return false }
    // Reveal only the requested pin. Other hidden pins stay hidden; the global toggle still
    // hides/reveals the whole set based on actual visibility rather than an obsolete flag.
    shared.hidden = false
    shared.soloWindows = nil
    panel.setFrame(PinGeometry.visibleFrame(panel.frame,
      screens: NSScreen.screens.map(\.visibleFrame)), display: true)
    panel.ignoresMouseEvents = false
    (panel.contentView as? PinView)?.refreshControls()
    select(window: panel, extending: false)
    NSApp.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(panel.contentView)
    return true
  }
  static var hasClickThroughPins: Bool { shared.windows.contains { $0.ignoresMouseEvents } }
  static func setAllClickThrough(_ enabled: Bool) {
    for window in shared.windows {
      window.ignoresMouseEvents = enabled
      (window.contentView as? PinView)?.refreshControls()
    }
  }
  static func select(window: PinPanel?, extending: Bool) {
    guard let window, shared.windows.contains(where: { $0 === window }) else { return }
    let view = window.contentView as? PinView
    if extending {
      view?.isSelected.toggle()
    } else {
      let group = view?.groupID
      for candidate in shared.windows {
        let candidateView = candidate.contentView as? PinView
        candidateView?.isSelected = candidate === window || (group != nil && candidateView?.groupID == group)
      }
    }
  }
  static func moveSelected(or fallback: PinPanel?, by delta: CGPoint) {
    let selected = shared.windows.filter { ($0.contentView as? PinView)?.isSelected == true }
    let targets = selected.isEmpty ? [fallback].compactMap { $0 } : selected
    for window in targets {
      window.setFrameOrigin(CGPoint(x: window.frame.minX + delta.x, y: window.frame.minY + delta.y))
    }
    if !targets.isEmpty { changed() }
  }
  static func groupSelected(including window: PinPanel?) {
    if let window, (window.contentView as? PinView)?.isSelected != true { select(window: window, extending: false) }
    let selected = shared.windows.filter { ($0.contentView as? PinView)?.isSelected == true }
    guard selected.count >= 2 else { Feedback.show("按住 Command 点击至少两张贴图后再编组。"); return }
    let id = UUID()
    for panel in selected { (panel.contentView as? PinView)?.groupID = id }
    Feedback.show("已将 \(selected.count) 张贴图编为一组。")
    changed()
  }
  static func ungroup(_ window: PinPanel?) {
    guard let id = (window?.contentView as? PinView)?.groupID else { return }
    for panel in shared.windows where (panel.contentView as? PinView)?.groupID == id {
      (panel.contentView as? PinView)?.groupID = nil
    }
    changed()
  }
  static func toggleSolo(_ window: PinPanel?) {
    if shared.soloWindows != nil {
      shared.soloWindows = nil
      for panel in shared.windows { panel.orderFrontRegardless() }
      return
    }
    if let window, (window.contentView as? PinView)?.isSelected != true { select(window: window, extending: false) }
    let selected = shared.windows.filter { ($0.contentView as? PinView)?.isSelected == true }
    guard !selected.isEmpty else { return }
    let ids = Set(selected.map(ObjectIdentifier.init))
    shared.hidden = false
    shared.soloWindows = ids
    for panel in shared.windows {
      ids.contains(ObjectIdentifier(panel)) ? panel.orderFrontRegardless() : panel.orderOut(nil)
    }
  }
  static func toggleFloating(_ window: PinPanel?) {
    guard let window else { return }
    window.level = window.level == .floating ? .normal : .floating
    changed()
  }
  static func toggleAllSpaces(_ window: PinPanel?) {
    guard let window else { return }
    let allSpaces = window.collectionBehavior.contains(.canJoinAllSpaces)
    window.collectionBehavior = allSpaces ? [.fullScreenAuxiliary] : [.canJoinAllSpaces, .fullScreenAuxiliary]
    changed()
  }
  static func toggleRecovery() {
    PinRecovery.shared.isEnabled.toggle()
    if PinRecovery.shared.isEnabled {
      Feedback.show("已开启贴图恢复。图片会保存在本机；敏感截图请关闭此功能。")
      changed()
    } else {
      PinRecovery.shared.removeAll()
      Feedback.show("已关闭贴图恢复，并清除了已保存的贴图。")
    }
  }
  static func changed() {
    // Restoring N pins calls show N times. Avoid repeatedly walking and converting the growing
    // window list; persist once after the complete batch instead.
    guard !shared.isRestoring, PinRecovery.shared.isEnabled else { return }
    let snapshots = shared.windows.compactMap { panel -> PinRecovery.Input? in
      guard let view = panel.contentView as? PinView,
        let cg = view.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
      return PinRecovery.Input(id: view.id, image: cg, logicalSize: view.image.size, frame: panel.frame,
        alpha: panel.alphaValue, floating: panel.level == .floating,
        allSpaces: panel.collectionBehavior.contains(.canJoinAllSpaces), groupID: view.groupID)
    }
    PinRecovery.shared.save(snapshots)
  }
  static func restoreSavedPins() {
    guard PinRecovery.shared.isEnabled else { return }
    PinRecovery.shared.restore { records in
      shared.isRestoring = true
      for record in records {
        show(record.image, size: record.frame.size, origin: record.frame.origin)
        guard let panel = shared.windows.last else { continue }
        panel.alphaValue = record.alpha
        panel.level = record.floating ? .floating : .normal
        panel.collectionBehavior = record.allSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.fullScreenAuxiliary]
        (panel.contentView as? PinView)?.groupID = record.groupID
      }
      shared.isRestoring = false
      changed()
    }
  }
  /// Recovery remains reachable from the menu bar even when every pin ignores the mouse.
  static func restoreAllInteraction() {
    shared.hidden = false
    shared.soloWindows = nil
    for window in shared.windows {
      window.ignoresMouseEvents = false
      window.alphaValue = 1
      window.setFrame(
        PinGeometry.visibleFrame(window.frame, screens: NSScreen.screens.map(\.visibleFrame)),
        display: true)
      (window.contentView as? PinView)?.refreshControls()
      window.orderFrontRegardless()
    }
  }
  static func refreshControls() {
    for window in shared.windows { (window.contentView as? PinView)?.refreshControls() }
  }
  @discardableResult
  static func showFromClipboard() -> Bool {
    showImported(from: .general, near: NSEvent.mouseLocation) > 0
  }
  @discardableResult
  static func showImported(from pasteboard: NSPasteboard, near point: CGPoint) -> Int {
    let images = PinImport.images(from: pasteboard)
    for (index, image) in images.enumerated() {
      showImportedImage(image, near: point, offset: CGFloat(index * 18))
    }
    return images.count
  }
  static func showImportedImage(_ image: NSImage, near point: CGPoint, offset: CGFloat = 0) {
    let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    let area = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1000, height: 700)
    let factor = min(1, area.width * 0.7 / image.size.width, area.height * 0.7 / image.size.height)
    let size = CGSize(width: image.size.width * factor, height: image.size.height * factor)
    show(image, size: size, origin: CGPoint(x: point.x + offset, y: point.y - size.height - offset))
  }
  static func toggleAllVisibility() {
    guard !shared.windows.isEmpty else { return }
    shared.hidden = hasVisiblePins
    shared.soloWindows = nil
    for window in shared.windows {
      if shared.hidden { window.orderOut(nil) } else { window.orderFrontRegardless() }
    }
  }
  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? PinPanel else { return }
    (window.contentView as? PinView)?.cancelImageOperations()
    windows.removeAll { $0 === window }
    if var soloWindows {
      soloWindows.remove(ObjectIdentifier(window))
      self.soloWindows = soloWindows.isEmpty ? nil : soloWindows
      if soloWindows.isEmpty {
        for panel in windows { panel.orderFrontRegardless() }
      }
    }
    if windows.isEmpty {
      hidden = false
      soloWindows = nil
    }
    Self.changed()
  }
  func windowDidMove(_ notification: Notification) {
    guard let window = notification.object as? PinPanel, windows.contains(where: { $0 === window })
    else { return }
    AppPreferences.shared.lastPinOrigin = window.frame.origin
    Self.changed()
  }
}
