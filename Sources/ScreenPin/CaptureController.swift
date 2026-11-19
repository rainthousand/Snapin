import AppKit
import OSLog

@MainActor
final class CaptureController {
  var window: NSWindow?
  private(set) var captureWindows: [CaptureWindow] = []
  private weak var exportingOverlay: Overlay?
  private var exportVisibleSurfaces: Set<ObjectIdentifier> = []

  /// A save dialog temporarily reveals the desktop without discarding the editor. Only
  /// surfaces that were visible before this dialog may be restored; tests/hidden peers
  /// must not unexpectedly appear. Escape still belongs to the active capture session.
  func setExportActivity(_ active: Bool, source: Overlay) {
    if active {
      guard !source.closed, captureWindows.contains(where: { $0.contentView === source }) else { return }
      exportingOverlay = source
      exportVisibleSurfaces = Set(captureWindows.filter(\.isVisible).map(ObjectIdentifier.init))
      for surface in captureWindows {
        (surface.contentView as? Overlay)?.setPointer(nil)
        surface.orderOut(nil)
      }
    } else {
      guard exportingOverlay === source else { return }
      exportingOverlay = nil
      let visible = exportVisibleSurfaces
      exportVisibleSurfaces.removeAll()
      guard !source.closed else { return }
      for surface in captureWindows where visible.contains(ObjectIdentifier(surface)) {
        surface.orderFrontRegardless()
      }
      if let surface = captureWindows.first(where: { $0.contentView === source }),
        visible.contains(ObjectIdentifier(surface)) {
        window = surface
        surface.makeKeyAndOrderFront(nil)
        surface.makeFirstResponder(source)
      }
    }
  }
  func activateSelection(on source: Overlay) {
    for surface in captureWindows {
      guard let overlay = surface.contentView as? Overlay else { continue }
      if overlay === source {
        window = surface
        surface.makeKey()
      }
      else { overlay.resetSelectionForPeer() }
    }
  }
  func shouldFocus(_ source: Overlay) -> Bool {
    guard let selected = captureWindows.compactMap({ $0.contentView as? Overlay })
      .first(where: { $0.sel != nil }) else { return true }
    return selected === source
  }
  /// A capture session owns one pointer, even though macOS needs one surface per display.
  /// Every move clears siblings; correctness does not depend on mouseExited delivery.
  func synchronizePointer(at screenPoint: CGPoint) {
    let owner = captureWindows.first { $0.frame.contains(screenPoint) }
    for surface in captureWindows {
      guard let overlay = surface.contentView as? Overlay else { continue }
      let local = surface === owner
        ? overlay.convert(surface.convertPoint(fromScreen: screenPoint), from: nil) : nil
      overlay.setPointer(local)
    }
  }
  private func moveSelection(
    from _: Overlay, cursor: CGPoint, anchor: CGPoint, original: CGRect
  ) -> Bool {
    guard let current = captureWindows.compactMap({ $0.contentView as? Overlay })
      .first(where: { $0.sel != nil }) else { return false }
    let targetSurface = captureWindows.first(where: { $0.frame.contains(cursor) })
      ?? captureWindows.first(where: { $0.contentView === current })
    guard let targetSurface, let target = targetSurface.contentView as? Overlay else { return false }
    let desired = original.offsetBy(dx: cursor.x - anchor.x, dy: cursor.y - anchor.y)
    current.moveSelection(to: target, screenRect: desired)
    window = targetSurface
    synchronizePointer(at: cursor)
    return true
  }
  private func completeSelectionMove(from _: Overlay) -> Bool {
    guard let surface = captureWindows.first(where: {
      ($0.contentView as? Overlay)?.sel != nil
    }), let overlay = surface.contentView as? Overlay else { return false }
    overlay.completeForwardedSelectionMove()
    window = surface
    surface.makeKey()
    surface.makeFirstResponder(overlay)
    return true
  }
  private func dismissSurfaces() {
    exportingOverlay = nil
    exportVisibleSurfaces.removeAll()
    CaptureCancellation.shared.end(escapeSession)
    escapeSession = nil
    for surface in captureWindows {
      (surface.contentView as? Overlay)?.invalidateCapture()
      (surface.contentView as? Overlay)?.setPointer(nil)
      surface.orderOut(nil)
    }
    captureWindows.removeAll()
    window = nil
  }
  private var capturePending = false
  private var escapeSession: UUID?
  private func reserveEscape() {
    guard escapeSession == nil else { return }
    escapeSession = CaptureCancellation.shared.begin { [weak self] in self?.cancel() }
  }
  private var sourceApplication: NSRunningApplication?
  private var agentScrollSelection: ((CGRect, NSRunningApplication?) -> Void)?
  private var agentScrollCancellation: (() -> Void)?

  /// Dedicated completion channel: never infer an Agent scroll result from unrelated history.
  func beginAgentScrollingSelection(
    selected: @escaping (CGRect, NSRunningApplication?) -> Void,
    cancelled: @escaping () -> Void
  ) {
    guard !capturePending, captureTask == nil, captureWindows.isEmpty,
      !ScrollCaptureFlow.shared.isActive else { cancelled(); return }
    agentScrollSelection = selected
    agentScrollCancellation = cancelled
    begin(.scroll)
    if !capturePending && captureWindows.isEmpty { cancelAgentScrollSelection() }
  }

  private func cancelAgentScrollSelection() {
    let callback = agentScrollCancellation
    agentScrollSelection = nil; agentScrollCancellation = nil
    callback?()
  }

  /// A finishing Agent request must not dismiss a new ordinary screenshot. Once
  /// selection is handed to ScrollCaptureFlow (or cancelled), it no longer owns
  /// this controller's surfaces; only cancel while its selection is still pending.
  func cancelPendingAgentScrollingSelection() {
    guard agentScrollSelection != nil || agentScrollCancellation != nil else { return }
    cancel()
  }
  private let selectionMemory = SelectionMemory(defaults: .standard)
  private var generation = UUID()
  private var captureTask: Task<Void, Never>?
  private var deadlineTask: Task<Void, Never>?
  private var screenObserver: DisplayLifecycleObservation?
  private let captureOperation: (CaptureOptions) async throws -> [DesktopCapture.Snapshot]
  private let hasPermission: () -> Bool
  private let requestPermission: () -> Void
  private let reportError: (String) -> Void
  private let preparationDelay: Duration
  private let captureTimeout: Duration
  private let performance: PerformanceLedger
  private var diagnosticTiming: (id: UUID, startedAt: UInt64)?
  var isCapturePending: Bool { capturePending }
  var hasCaptureTask: Bool { captureTask != nil }
  init(
    captureOperation: ((Bool) async throws -> [DesktopCapture.Snapshot])? = nil,
    hasPermission: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
    requestPermission: @escaping () -> Void = { ScreenRecordingPermissionPrompt.shared.show() },
    reportError: @escaping (String) -> Void = { Feedback.show($0) },
    preparationDelay: Duration = .milliseconds(80), captureTimeout: Duration = .seconds(12),
    performance: PerformanceLedger = .shared
  ) {
    if let captureOperation {
      self.captureOperation = { try await captureOperation($0.scope == .allDisplays) }
    } else {
      self.captureOperation = { options in
        switch options.scope {
        case .region, .window:
          return try await DesktopCapture.captureSurfaces(includeCursor: options.includeCursor)
        case .currentDisplay:
          return [try await DesktopCapture.capture(includeCursor: options.includeCursor)]
        case .allDisplays:
          return [try await DesktopCapture.capture(allDisplays: true, includeCursor: options.includeCursor)]
        }
      }
    }
    self.hasPermission = hasPermission
    self.requestPermission = requestPermission
    self.reportError = reportError
    self.preparationDelay = preparationDelay
    self.captureTimeout = captureTimeout
    self.performance = performance
    screenObserver = DisplayLifecycleObservation { [weak self] in self?.cancel() }
  }
  func cancel() {
    finishDiagnosticTiming(outcome: .cancelled)
    cancelAgentScrollSelection()
    if capturePending || !captureWindows.isEmpty {
      AgentLastCapture.shared.noteSelectionCancellation()
    }
    generation = UUID()
    capturePending = false
    captureTask?.cancel()
    deadlineTask?.cancel()
    dismissSurfaces()
  }
  /// The global pin shortcut is contextual: while a screenshot is open it
  /// completes and pins that selection. Returning true means the capture flow
  /// consumed the shortcut, including while it is still preparing.
  @discardableResult
  func handlePinShortcut() -> Bool {
    guard !captureWindows.isEmpty else { return capturePending }
    guard let overlay = captureWindows.compactMap({ $0.contentView as? Overlay })
      .first(where: { $0.sel != nil && !$0.closed && $0.mode == .capture }) else { return true }
    overlay.pin()
    return true
  }
  func begin(
    _ mode: Mode, allDisplays: Bool = false, reuseSelection: Bool = false,
    initiatedFromMenu: Bool = false, options suppliedOptions: CaptureOptions? = nil
  ) {
    var options = suppliedOptions ?? CaptureOptions(scope: allDisplays ? .allDisplays : .region)
    if allDisplays { options.scope = .allDisplays }
    if ScrollCaptureFlow.shared.isActive {
      ScrollCaptureFlow.shared.show()
      return
    }
    if let existing = window as? CaptureWindow {
      (captureWindows.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? existing).present()
      return
    }
    guard captureTask == nil else {
      reportError(capturePending ? "正在获取屏幕图像，请稍候。" : "上次屏幕采集正在取消。若持续无响应，请退出并重新打开 Snapin。")
      return
    }
    guard hasPermission() else {
      requestPermission()
      return
    }
    // Rewarm after idle while the user is selecting, not after they release the mouse.
    // The service throttles this and gives real recognition priority over queued warmups.
    if mode == .ocr { VisionOCRService.prepare() }
    sourceApplication = NSWorkspace.shared.frontmostApplication
    capturePending = true
    reserveEscape()
    let token = UUID()
    generation = token
    deadlineTask = Task { [weak self] in
      let timeout = self?.captureTimeout ?? .seconds(12)
      try? await Task.sleep(for: timeout + .seconds(options.delaySeconds))
      guard !Task.isCancelled, let self, generation == token, capturePending else { return }
      finishDiagnosticTiming(id: token, outcome: .timeout)
      generation = UUID()
      capturePending = false
      captureTask?.cancel()
      dismissSurfaces()
      reportError("屏幕采集超时，已取消本次操作。底层采集退出后可重试；若系统采集服务持续无响应，请重新启动应用。")
      cancelAgentScrollSelection()
    }
    captureTask = Task {
      let clock = ContinuousClock()
      let started = clock.now
      defer {
        captureTask = nil
        deadlineTask?.cancel()
      }
      do {
        // Wait for menu tracking to finish so it is not baked into the capture.
        if initiatedFromMenu { try await Task.sleep(for: preparationDelay) }
        if options.delaySeconds > 0 { try await Task.sleep(for: .seconds(options.delaySeconds)) }
        guard generation == token else { return }
        // Exclude menu tracking and intentional countdowns. Measure capture-to-visible only,
        // never the user's later selection or annotation time.
        diagnosticTiming = (token, DispatchTime.now().uptimeNanoseconds)
        // Prepare every snapshot before presenting any screen; never capture an overlay.
        let snapshots = try await captureOperation(options)
        let captured = clock.now
        guard !snapshots.isEmpty else { throw DesktopCaptureFailure.noDisplay }
        guard generation == token else { return }
        capturePending = false
        for snapshot in snapshots {
        var initial: CGRect?
        if reuseSelection, let lastSelection = selectionMemory.rectangle {
          let local = lastSelection.offsetBy(dx: -snapshot.frame.minX, dy: -snapshot.frame.minY)
          if CGRect(origin: .zero, size: snapshot.frame.size).contains(local) { initial = local }
        } else if options.scope == .currentDisplay || options.scope == .allDisplays {
          initial = CGRect(origin: .zero, size: snapshot.frame.size)
        } else if options.scope == .window {
          let mouse = NSEvent.mouseLocation
          let pointer = CGPoint(x: mouse.x - snapshot.frame.minX, y: mouse.y - snapshot.frame.minY)
          initial = snapshot.windows.first(where: { $0.contains(pointer) }) ?? snapshot.windows.first
        } else if let pixels = options.exactPixelSize {
          let mouse = NSEvent.mouseLocation
          let pointer = CGPoint(x: mouse.x - snapshot.frame.minX, y: mouse.y - snapshot.frame.minY)
          initial = SelectionConstraint.exactRectangle(
            pixels: pixels, anchoredAt: pointer,
            imagePixels: CGSize(width: snapshot.image.width, height: snapshot.image.height),
            within: CGRect(origin: .zero, size: snapshot.frame.size))
        }
        present(
          snapshot.image, frame: snapshot.frame, mode: mode, candidates: snapshot.windows,
          initial: initial, show: false, options: options)
        }
        let constructed = clock.now
        for surface in captureWindows { surface.orderFrontRegardless() }
        let pointer = NSEvent.mouseLocation
        captureWindows.first(where: { $0.frame.contains(pointer) })?.present()
        synchronizePointer(at: pointer)
        finishDiagnosticTiming(id: token, outcome: .success)
        let visible = clock.now
        Logger(subsystem: "local.screenpin.app", category: "CaptureLatency").info(
          "capture=\(started.duration(to: captured).description, privacy: .public) construct=\(captured.duration(to: constructed).description, privacy: .public) visible=\(constructed.duration(to: visible).description, privacy: .public) displays=\(snapshots.count)"
        )
      } catch {
        guard generation == token else { return }
        finishDiagnosticTiming(id: token, outcome: error is CancellationError ? .cancelled : .failure)
        capturePending = false
        dismissSurfaces()
        if !hasPermission() { requestPermission() }
        else { reportError(error.localizedDescription) }
        cancelAgentScrollSelection()
      }
    }
  }
  private func finishDiagnosticTiming(id: UUID? = nil, outcome: DiagnosticOutcome) {
    guard let timing = diagnosticTiming, id == nil || timing.id == id else { return }
    diagnosticTiming = nil
    let code: DiagnosticCode? = switch outcome {
    case .success: nil
    case .cancelled: .cancelled
    case .timeout: .operationTimeout
    default: .captureFailed
    }
    performance.record(.capture, startedAt: timing.startedAt, outcome: outcome, code: code)
  }
  func demo() {
    guard let screen = NSScreen.main,
      let image = DemoCapture.image(size: screen.frame.size, scale: screen.backingScaleFactor)
    else { return }
    cancel()
    present(
      image, frame: screen.frame, mode: .capture,
      candidates: [CGRect(x: 70, y: screen.frame.height - 330, width: 650, height: 190)])
    captureWindows.last?.present()
  }
  func present(
    _ cg: CGImage, frame: CGRect, mode: Mode, candidates: [CGRect], initial: CGRect? = nil,
    show: Bool = true, options: CaptureOptions = .standard
  ) {
    reserveEscape()
    var completedImage = false
    let view = Overlay(
      image: NSImage(cgImage: cg, size: frame.size), cg: cg, mode: mode,
      done: { [weak self] in
        if !completedImage {
          AgentLastCapture.shared.noteSelectionCancellation()
          self?.cancelAgentScrollSelection()
        }
        self?.dismissSurfaces()
      }, windowCandidates: candidates, initialSelection: initial,
      detectsPanels: mode == .capture && options.scope == .region && initial == nil
        && options.aspectRatio == nil && options.exactPixelSize == nil,
      selectionAspectRatio: options.aspectRatio, exactPixelSize: options.exactPixelSize,
      onSelectionCommitted: { [weak self] selection in
        // Scroll selection calls done before onScrollCapture. Treat this transition as a
        // handoff, not an Escape cancellation, so the dedicated Agent waiter stays alive.
        if mode == .scroll { completedImage = true }
        self?.selectionMemory.rectangle = selection.offsetBy(dx: frame.minX, dy: frame.minY)
      },
       onScrollCapture: { [weak self] selection in
         if let callback = self?.agentScrollSelection {
           self?.agentScrollSelection = nil; self?.agentScrollCancellation = nil
           callback(selection.offsetBy(dx: frame.minX, dy: frame.minY), self?.sourceApplication)
           return
         }
        let pixels = SelectionGeometry.pixels(for: selection,
          in: CGRect(origin: .zero, size: frame.size),
          imageSize: CGSize(width: cg.width, height: cg.height))
         ScrollCaptureFlow.shared.start(region: selection.offsetBy(dx: frame.minX, dy: frame.minY),
           initialImage: pixels.flatMap { cg.cropping(to: $0) },
           sourceApplication: self?.sourceApplication)
       }, onImageCompleted: { image in
         completedImage = true
         AgentLastCapture.shared.update(image)
       })
    view.onPointerMoved = { [weak self] point in self?.synchronizePointer(at: point) }
    view.shouldTakeKeyboardFocus = { [weak self, weak view] in
      guard let self, let view else { return false }
      return self.shouldFocus(view)
    }
    view.onSelectionStarted = { [weak self, weak view] in
      guard let view else { return }
      self?.activateSelection(on: view)
    }
    view.onSelectionMoving = { [weak self, weak view] cursor, anchor, original in
      guard let self, let view else { return false }
      return self.moveSelection(from: view, cursor: cursor, anchor: anchor, original: original)
    }
    view.onSelectionMoveEnded = { [weak self, weak view] in
      guard let self, let view else { return false }
      return self.completeSelectionMove(from: view)
    }
    view.onExportActivityChanged = { [weak self, weak view] active in
      guard let self, let view else { return }
      self.setExportActivity(active, source: view)
    }
    let captureWindow = CaptureWindow(screenFrame: frame, overlay: view)
    window = captureWindow
    captureWindows.append(captureWindow)
    if show { captureWindow.orderFrontRegardless() }
  }
}
