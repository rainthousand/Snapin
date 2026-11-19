import AppKit
import ImageIO
import UniformTypeIdentifiers
import OSLog

@MainActor
final class ScrollCaptureFlow: NSObject {
  static let shared = ScrollCaptureFlow()
  private var panel: ScrollPreviewPanel?
  private var outline: NSPanel?
  private var preview: ScrollPreviewView?
  private var task: Task<Void, Never>?
  private var exportTask: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var token = UUID()
  private var saving = false
  private(set) var ready = false
  private var escapeSession: UUID?
  private var session: LiveScrollSession?
  private var agentCompletion: ((CGImage?, Bool) -> Void)?
  private var trackingWasLost = false
  private let makeStream: () -> any ScrollCaptureStreaming
  private let displays: () -> [DisplayGeometry]
  private let hasPermission: () -> Bool
  private let cancellation: CaptureCancellation
  private let showsPreview: Bool
  private var displayObservation: DisplayLifecycleObservation?
  var isActive: Bool { panel != nil || task != nil }

  init(makeStream: @escaping () -> any ScrollCaptureStreaming = { ScrollCaptureStream() },
    displays: @escaping () -> [DisplayGeometry] = { DesktopCapture.displays() },
    hasPermission: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
    cancellation: CaptureCancellation = .shared, showsPreview: Bool = true) {
    self.makeStream = makeStream; self.displays = displays; self.hasPermission = hasPermission
    self.cancellation = cancellation; self.showsPreview = showsPreview
    super.init()
    displayObservation = DisplayLifecycleObservation { [weak self] in self?.stopForDisplayChange() }
  }

  func show() { if showsPreview { panel?.orderFrontRegardless() } }

  func start(region: CGRect, initialImage: CGImage? = nil,
    sourceApplication: NSRunningApplication? = nil,
    agentCompletion: ((CGImage?, Bool) -> Void)? = nil) {
    guard !isActive else { agentCompletion?(nil, false); show(); return }
    guard hasPermission() else {
      agentCompletion?(nil, false)
      ScreenRecordingPermissionPrompt.shared.show()
      return
    }
    guard region.width >= 40, region.height >= 80,
      let display = displays().first(where: { $0.frame.contains(region) }) else {
      agentCompletion?(nil, false)
      Feedback.show("请在同一块显示器内框选滚动内容区，选区高度至少 80 点。")
      return
    }
    let worker = LiveScrollSession()
    self.agentCompletion = agentCompletion
    trackingWasLost = false
    session = worker
    let current = UUID()
    token = current; saving = false; ready = false
    escapeSession = cancellation.begin { [weak self] in self?.close() }
    let view = ScrollPreviewView()
    preview = view
    view.finishButton.target = self; view.finishButton.action = #selector(finish)
    if agentCompletion != nil { view.finishButton.toolTip = "完成长截图并返回 Agent" }
    view.cancelButton.target = self; view.cancelButton.action = #selector(close)
    let panel = ScrollPreviewPanel(contentRect: CGRect(origin: .zero,
      size: ScrollPreviewView.preferredSize), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.level = .floating
    panel.isOpaque = false; panel.backgroundColor = .clear
    panel.hasShadow = true; panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.contentView = view
    let screen = NSScreen.screens.first(where: { $0.frame == display.frame })?.visibleFrame ?? display.frame
    panel.setFrame(ScrollPreviewGeometry.frame(selection: region, screen: screen,
      size: ScrollPreviewView.preferredSize), display: false)
    self.panel = panel
    let outline = ScrollRegionPanel(contentRect: region.insetBy(dx: -3, dy: -3),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    outline.level = .floating; outline.isOpaque = false; outline.backgroundColor = .clear
    outline.hasShadow = false; outline.hidesOnDeactivate = false; outline.ignoresMouseEvents = true
    outline.isReleasedWhenClosed = false
    outline.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    outline.contentView = ScrollRegionView(frame: CGRect(origin: .zero, size: outline.frame.size))
    self.outline = outline
    if showsPreview { outline.orderFrontRegardless(); panel.orderFrontRegardless() }
    if let sourceApplication, sourceApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
      sourceApplication.activate(options: [.activateIgnoringOtherApps])
    }
    // Never stitch against a stale selection snapshot. The baseline and all
    // later frames must share the same live capture pipeline and color space.
    task = Task { [weak self] in
      guard let self, current == token, !Task.isCancelled else { return }
      let capture = makeStream()
      var frames = 0, misses = 0
      var trackingFeedback = ScrollTrackingFeedback()
      var fullHeight = 0, viewport = 0
      var previewPosition = 1.0
      var lastPreview = ContinuousClock.now
      var dirty = false
      defer {
        if current == token { task = nil; deadline?.cancel(); deadline = nil }
      }
      do {
        deadline = Task { [weak self] in
          try? await Task.sleep(for: .seconds(12))
          guard !Task.isCancelled, let self, current == token else { return }
          task?.cancel(); view.status.stringValue = "启动失败，请重新框选"
          if self.agentCompletion != nil && !ready { close() }
        }
        try await capture.start(display: display, region: region, includeOwnApplication: false)
        frameLoop: for try await frame in capture.frames {
          guard current == token, !Task.isCancelled else { break }
          deadline?.cancel(); deadline = nil
          if frames % 30 == 0, !displays().contains(display) {
            stopForDisplayChange(); break
          }
          let update = await worker.consume(frame)
          guard current == token, !Task.isCancelled else { break }
          frames += 1
          let shouldExplainTrackingLoss = trackingFeedback.observe(update,
            at: ProcessInfo.processInfo.systemUptime)
          switch update {
          case .ready:
            ready = true; viewport = frame.height; fullHeight = frame.height; dirty = true
            view.status.stringValue = "向下滚动即可"
          case .advanced(let height):
            fullHeight = height; misses = 0; dirty = true; trackingWasLost = false
            if previewPosition != 1 { previewPosition = 1; view.showPosition(previewPosition) }
            view.progress.stringValue = ScrollPreviewGeometry.screenCount(imageHeight: height, viewportHeight: viewport)
            // A still frame cannot prove that an arbitrary app reached its
            // document bottom. Offer the same simple finish path there instead
            // of claiming completion or forcing another confirmation window.
            view.status.stringValue = "继续滚动，或完成"
            view.finishButton.title = "完成"
          case .reviewing:
            previewPosition = await worker.reviewedFraction
            guard current == token, !Task.isCancelled else { break frameLoop }
            view.showPosition(previewPosition)
            misses = 0; trackingWasLost = false
            view.status.stringValue = "回看已截区域"
            view.finishButton.title = "完成"
          case .tracking: break
          case .uncertain:
            misses += 1
            if shouldExplainTrackingLoss {
              trackingWasLost = true
              view.status.stringValue = "正在重新跟踪\n已截内容会保留"
              view.finishButton.title = self.agentCompletion == nil ? "复制已捕捉部分" : "完成已捕捉部分"
            }
          case .limit:
            trackingWasLost = true
            view.status.stringValue = "已到长度上限"
          }
          // Only a small thumbnail crosses to the UI, at most four times/sec.
          if dirty && (frames == 1 || lastPreview.duration(to: .now) >= .milliseconds(250)),
            let thumbnail = await worker.image(previewWidth: 112) {
            guard current == token, !Task.isCancelled else { break }
            view.update(image: thumbnail, viewportHeight: viewport, documentHeight: fullHeight, position: previewPosition)
            lastPreview = .now; dirty = false
          }
          if frames == 1 || frames % 60 == 0 {
            Logger(subsystem: "local.screenpin.app", category: "ScrollCapture").info(
              "liveTracker frames=\(frames) height=\(fullHeight) misses=\(misses)")
          }
          if update == .limit { break }
        }
      } catch {
        if current == token, !Task.isCancelled {
          trackingWasLost = true
          view.status.stringValue = "采集已停止\n可保存已有内容"
          if !hasPermission() { ScreenRecordingPermissionPrompt.shared.show() }
          if agentCompletion != nil && !ready { close() }
        }
      }
      await capture.stop()
    }
  }

  @objc func finish() {
    guard !saving, ready, let session else { return }
    saving = true
    task?.cancel(); deadline?.cancel()
    let current = UUID(); token = current
    preview?.finishButton.isEnabled = false
    preview?.status.stringValue = agentCompletion == nil ? "正在复制…" : "正在生成…"
    exportTask = Task { [weak self] in
      guard let self else { return }
      let image = await session.image()
      guard current == token, !Task.isCancelled else { return }
      guard let image else { copyFailed(); return }
      if let completion = agentCompletion {
        // Agent capture is read-only: no clipboard, history or implicit permanent save.
        agentCompletion = nil
        let partial = trackingWasLost
        close()
        completion(image, partial)
        return
      }
      let data = try? await ImageDelivery.preparePNG(image)
      guard current == token, !Task.isCancelled else { return }
      guard let data else { copyFailed(); return }
      guard ImageClipboard.commitPreparedPNG(data) else { copyFailed(); return }
      RecentCapture.shared.rememberFlat(image)
      HistoryStore.shared.record(image: image, kind: .scroll)
      close()
    }
  }

  private func copyFailed() {
    saving = false
    preview?.status.stringValue = "复制失败，请重试"
    preview?.finishButton.isEnabled = true
  }
  /// A sleeping/disconnected display may never produce another frame, so a
  /// frame-count poll cannot own this transition. Preserve trusted pixels for
  /// explicit completion, but never resume the old rectangle after wake/reflow.
  private func stopForDisplayChange() {
    guard isActive else { return }
    guard ready else { close(); return }
    token = UUID(); trackingWasLost = true; saving = false
    task?.cancel(); task = nil
    exportTask?.cancel(); exportTask = nil
    deadline?.cancel(); deadline = nil
    outline?.orderOut(nil); outline = nil
    preview?.status.stringValue = "采集已停止\n可完成已有内容"
    preview?.finishButton.title = agentCompletion == nil ? "复制已捕捉部分" : "完成已捕捉部分"
    preview?.finishButton.isEnabled = true
    if let panel {
      panel.setFrame(PinGeometry.recoveredFrame(panel.frame, screens: NSScreen.screens.map(\.visibleFrame)),
        display: showsPreview)
    }
  }

  @objc private func close() {
    let completion = agentCompletion
    agentCompletion = nil
    cancellation.end(escapeSession); escapeSession = nil
    token = UUID(); saving = false; ready = false
    task?.cancel(); task = nil
    exportTask?.cancel(); exportTask = nil
    deadline?.cancel(); deadline = nil
    outline?.orderOut(nil); outline = nil
    panel?.orderOut(nil); panel = nil; preview = nil; session = nil
    completion?(nil, trackingWasLost)
  }

  func cancelAgentCapture() {
    guard agentCompletion != nil else { return }
    close()
  }
}

/// Transient animated frames or the brief jump at a trackpad reversal should
/// not immediately replace the lightweight HUD with a failure message.
/// Recovery remains automatic; no frame is appended without a trusted match.
struct ScrollTrackingFeedback {
  private var firstMissAt: TimeInterval?
  private var misses = 0
  mutating func observe(_ update: LiveScrollSession.Update, at now: TimeInterval) -> Bool {
    switch update {
    case .ready, .advanced, .reviewing:
      firstMissAt = nil; misses = 0
    case .uncertain:
      if firstMissAt == nil { firstMissAt = now }
      misses += 1
    case .tracking, .limit: break
    }
    return misses >= 8 && now - (firstMissAt ?? now) >= 1.2
  }
}

enum ScrollImageEncoder {
  static func png(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }
}
