import AppKit
import OSLog
import VisionKit

/// VisionKit handles gestures over glyphs. A drag started on blank space must not move the pin.
@MainActor
private final class PinTextSurface: NSView {
  private var hint: HoverHelpPanel?
  private var hintTimer: Task<Void, Never>?

  func showLoadingAfterDelay() {
    hintTimer = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      self?.showHint("正在识别文字")
    }
  }

  func showReady() {
    hintTimer?.cancel()
    showHint("可拖选文字")
    hintTimer = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(950)) } catch { return }
      self?.hideHint()
    }
  }

  private func showHint(_ text: String) {
    guard let parent = window, parent.isVisible, DesktopNoticePresentationPolicy.allowsDesktopPresentation
    else { return }
    let pointer = NSEvent.mouseLocation
    let screen = parent.frame.contains(pointer)
      ? NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? parent.screen : parent.screen
    guard let area = screen?.visibleFrame else { return }
    let visible = parent.frame.intersection(area)
    guard !visible.isEmpty else { return }
    let anchor = visible.contains(pointer) ? pointer : CGPoint(x: visible.midX, y: visible.minY)
    // Outside the pin when needed, so 20-point pins and large, clipped pins get legible hints.
    // HoverHelpPanel never becomes key or intercepts mouse events.
    let panel = hint ?? HoverHelpPanel()
    if hint == nil {
      hint = panel
      panel.level = parent.level
      panel.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
      panel.setFrameOrigin(anchor)
      parent.addChildWindow(panel, ordered: .above)
    }
    panel.present(text: text, anchor: CGRect(origin: anchor, size: .zero), visibleFrame: area)
  }

  func hideHint() {
    hintTimer?.cancel()
    hintTimer = nil
    guard let hint else { return }
    hint.parent?.removeChildWindow(hint)
    hint.orderOut(nil)
    self.hint = nil
  }

  override func mouseDown(with event: NSEvent) {}
  override func mouseDragged(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {}
}

@MainActor
final class PinTextSelection: ImageAnalysisOverlayViewDelegate {
  private static let log = Logger(subsystem: "local.screenpin.app", category: "PinLiveText")
  private weak var imageView: NSView?
  private var surface: PinTextSurface?
  private(set) var overlay: ImageAnalysisOverlayView?
  private var onReady: (() -> Void)?
  private var onUnavailable: ((String) -> Void)?

  // Each PinView owns one selection. Reuse its result across Esc and zoom changes until
  // the owner replaces the image or closes. Nothing is shared between pins or written to disk.
  private var cachedAnalysis: ImageAnalysis?
  private var requestID: UUID?
  private var analysisTask: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private let timeout: Duration
  private let recognize: (CGImage) async throws -> ImageAnalysis

  var isActive: Bool { surface != nil }

  init(timeout: Duration = .seconds(15), recognize: @escaping (CGImage) async throws -> ImageAnalysis = {
    try await PinTextPrewarm.recognize($0)
  }) {
    self.timeout = timeout
    self.recognize = recognize
  }

  func start(in view: NSView, image: @autoclosure () -> CGImage?, onReady: @escaping () -> Void = {},
    onUnavailable: @escaping (String) -> Void) {
    guard !isActive else { return }
    guard ImageAnalyzer.isSupported else { onUnavailable("此 Mac 无法使用实况文本"); return }
    let surface = PinTextSurface(frame: view.bounds)
    surface.autoresizingMask = [.width, .height]
    let overlay = ImageAnalysisOverlayView(frame: surface.bounds)
    overlay.delegate = self
    overlay.preferredInteractionTypes = .textSelection
    overlay.isSupplementaryInterfaceHidden = true
    overlay.autoresizingMask = [.width, .height]
    self.surface = surface
    self.overlay = overlay
    self.onReady = onReady
    self.onUnavailable = onUnavailable
    imageView = view
    surface.addSubview(overlay)
    view.addSubview(surface)

    if let cachedAnalysis {
      Self.log.info("Selection reused cached analysis")
      display(cachedAnalysis)
      return
    }
    surface.showLoadingAfterDelay()
    if requestID != nil {
      Self.log.info("Selection joined pending analysis")
      return
    }
    guard let pixels = image() else { unavailable("无法读取贴图"); return }
    let id = UUID()
    requestID = id
    let start = ProcessInfo.processInfo.systemUptime
    let recognize = self.recognize
    Self.log.info("Selection analysis started")
    analysisTask = Task { [weak self] in
      do {
        let analysis = try await recognize(pixels)
        guard let self, requestID == id, !Task.isCancelled else { return }
        finishRequest()
        cachedAnalysis = analysis
        let duration = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        Self.log.info("Selection analysis finished milliseconds=\(duration, privacy: .public)")
        display(analysis)
      } catch {
        guard let self, requestID == id, !Task.isCancelled else { return }
        finishRequest()
        Self.log.notice("Selection analysis failed")
        unavailable("文字识别失败，请重试")
      }
    }
    let timeout = self.timeout
    deadline = Task { [weak self] in
      do { try await Task.sleep(for: timeout) } catch { return }
      guard let self, requestID == id else { return }
      analysisTask?.cancel()
      finishRequest()
      Self.log.notice("Selection analysis timed out")
      unavailable("文字识别超时，请重试")
    }
  }

  private func display(_ analysis: ImageAnalysis) {
    guard let overlay, let surface else { return }
    guard analysis.hasResults(for: .text) else { unavailable("未识别到文字"); return }
    overlay.analysis = analysis
    overlay.layoutSubtreeIfNeeded()
    surface.showReady()
    Self.log.info("Selection ready")
    let callback = onReady
    onReady = nil
    callback?()
  }

  private func unavailable(_ message: String) {
    let callback = onUnavailable
    stop()
    callback?(message)
  }

  private func finishRequest() {
    deadline?.cancel()
    deadline = nil
    analysisTask = nil
    requestID = nil
  }

  /// Esc ends interaction immediately. In-flight analysis may finish for this same pin, without
  /// reopening the overlay, and a quick re-entry joins it rather than starting a duplicate.
  func stop() {
    onReady = nil
    onUnavailable = nil
    if let surface, let responder = surface.window?.firstResponder as? NSView,
      responder === surface || responder.isDescendant(of: surface) {
      surface.window?.makeFirstResponder(imageView)
    }
    overlay?.analysis = nil
    overlay?.delegate = nil
    surface?.hideHint()
    surface?.removeFromSuperview()
    overlay = nil
    surface = nil
    imageView = nil
  }

  func invalidateImage() {
    analysisTask?.cancel()
    finishRequest()
    cachedAnalysis = nil
    stop()
  }

  @discardableResult
  func copySelectedText(to pasteboard: NSPasteboard = .general) -> Bool {
    guard let overlay, overlay.hasActiveTextSelection else { return false }
    if #available(macOS 14, *) {
      let text = overlay.selectedText
      guard !text.isEmpty else { return false }
      pasteboard.clearContents()
      return pasteboard.setString(text, forType: .string)
    }
    // Ventura provides native selection and Copy, but no public selectedText getter.
    // Dispatch only to the text responder in this particular pin.
    let copy = #selector(NSText.copy(_:))
    guard pasteboard.name == NSPasteboard.general.name,
      let responder = overlay.window?.firstResponder as? NSView,
      responder.isDescendant(of: overlay), responder.responds(to: copy) else { return false }
    return NSApp.sendAction(copy, to: responder, from: overlay)
  }

  func contentView(for overlayView: ImageAnalysisOverlayView) -> NSView? { imageView }
  func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
    // PinView draws the source image into its full bounds at every zoom level.
    CGRect(x: 0, y: 0, width: 1, height: 1)
  }
}
