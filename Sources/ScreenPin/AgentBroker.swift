import AppKit
import Foundation
import SnapinAgentProtocol
import OSLog

@MainActor
final class AgentBroker {
  private let store: AgentArtifactStore
  private let socketServer: AgentSocketServer
  private let captureController: () -> CaptureController
  private let isHumanCaptureActive: () -> Bool
  private let onActivity: (Bool) -> Void
  private let pairingToken: String
  private var targetKinds: [String: CaptureTargetKind] = [:]
  private var busy = false
  private var inFlightWork = 0
  private var cleanupTimer: Timer?
  private let edits = AgentEditStore()
  private let delivery = AgentDelivery()
  private var accessObserver: AgentAccessObserver?
  private var accessClearTask: Task<Void, Never>?

  init(
    captureController: @escaping () -> CaptureController,
    isHumanCaptureActive: @escaping () -> Bool = { false },
    onActivity: @escaping (Bool) -> Void = { _ in }
  ) throws {
    let store = try AgentArtifactStore()
    try store.prepare()
    _ = try store.cleanupExpired()
    let pairingToken = try store.loadOrCreatePairingToken()
    self.store = store
    self.pairingToken = pairingToken
    self.captureController = captureController
    self.isHumanCaptureActive = isHumanCaptureActive
    self.onActivity = onActivity
    self.socketServer = AgentSocketServer(
      socketURL: store.rootDirectory.appendingPathComponent("snapin.sock"))
  }

  func start() throws {
    accessObserver = AgentAccessObserver { [weak self] in
      guard let self else { return }
      let previous = self.accessClearTask
      self.accessClearTask = Task { await previous?.value; await self.edits.clear() }
    }
    cleanupTimer?.invalidate()
    cleanupTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let root = self?.store.rootDirectory else { return }
        await self?.edits.cleanupExpired()
        _ = await Task.detached(priority: .utility) {
          try? AgentArtifactStore(rootDirectory: root).cleanupExpired()
        }.value
      }
    }
    try socketServer.start { [weak self] request in
      guard let self else {
        return AgentIPCResponse(id: request.id,
          error: AgentError(code: .unavailable, message: "Snapin is stopping."))
      }
      return await self.handle(request)
    }
  }

  func stop() {
    cleanupTimer?.invalidate(); cleanupTimer = nil; accessObserver = nil
    socketServer.stop()
    Task { await edits.clear() }
  }

  private func handle(_ request: AgentIPCRequest) async -> AgentIPCResponse {
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let response = await handleOperation(request)
    if AgentDiagnosticTiming.shouldMeasure(request.payload) {
      PerformanceLedger.shared.record(.mcp, startedAt: startedAt,
        outcome: AgentDiagnosticTiming.outcome(response), code: AgentDiagnosticTiming.code(response))
    }
    return response
  }

  private func handleOperation(_ request: AgentIPCRequest) async -> AgentIPCResponse {
    guard request.protocolVersion == AgentProtocolVersion.current else {
      return failure(request, .invalidRequest, "Unsupported Agent protocol version.")
    }
    guard let supplied = request.authenticationToken,
      AgentPairingToken.securelyMatches(supplied, pairingToken)
    else { return failure(request, .userDenied, "Local Agent authentication failed.") }

    MCPConnectionActivity.shared.record(client: request.client, payload: request.payload)

    if case .screenStatus = request.payload {
      return success(request, .screenStatus(statusResult()))
    }
    guard AppPreferences.shared.agentCaptureEnabled else {
      await edits.clear()
      return failure(request, .consentRequired,
        "Open Snapin Settings and enable local AI Agent screenshots.")
    }
    let needsScreen: Bool
    switch request.payload {
    case .editCapture, .processCapture, .deliverCapture, .findText: needsScreen = false
    default: needsScreen = true
    }
    if let locked = DesktopSessionAvailability.captureError(needsScreen: needsScreen,
      isScreenLocked: DesktopSessionAvailability.isScreenLocked) {
      return AgentIPCResponse(id: request.id, error: locked)
    }
    guard !needsScreen || CGPreflightScreenCaptureAccess() else {
      ScreenRecordingPermissionPrompt.shared.show(automated: true)
      return failure(request, .permissionRequired,
        "Allow Snapin in System Settings > Privacy & Security > Screen Recording, then restart it.")
    }
    guard !busy, !isHumanCaptureActive() else {
      return AgentIPCResponse(id: request.id, error: AgentError(
        code: .busy, message: "Another Snapin capture is in progress.",
        retryAfterMilliseconds: 350))
    }

    busy = true
    onActivity(true)
    let started = ContinuousClock.now
    defer {
      busy = false; onActivity(false)
      // Performance telemetry contains only operation and duration, never pixels, OCR or titles.
      Logger(subsystem: "local.screenpin.app", category: "AgentLatency").info(
        "method=\(request.payload.method.rawValue, privacy: .public) elapsed=\(started.duration(to: .now).description, privacy: .public)")
    }
    do {
      let duration = Duration.seconds(AgentRequestTiming.operationTimeout(for: request.payload))
      let textWait: AgentTextWaitDeadline?
      if case .capture(let input) = request.payload, let options = input.waitForText {
        try input.validateWaitOptions()
        textWait = AgentTextWaitDeadline(timeout: .milliseconds(options.timeoutMilliseconds))
      } else { textWait = nil }
      let epoch = AppPreferences.agentAccessEpoch
      return try await withDeadline(duration: duration, textWait: textWait) {
        try await AgentEditAccess.$epoch.withValue(epoch) { try await self.execute(request, textWait: textWait) }
      }
    } catch is CancellationError {
      return failure(request, .cancelled, "The capture request was cancelled; no image was returned.")
    } catch let error as AgentSelectionWaitError {
      switch error {
      case .cancelled: return failure(request, .cancelled, "The user cancelled selection.")
      case .timedOut: return failure(request, .cancelled, "User selection timed out.")
      }
    } catch let error as AgentCaptureError {
      switch error {
      case .expiredTarget: return failure(request, .expired, error.localizedDescription)
      case .targetNotFound, .targetChanged:
        return failure(request, .targetNotFound, error.localizedDescription)
      case .invalidRegion: return failure(request, .invalidRequest, error.localizedDescription)
      case .captureFailed:
        if let locked = DesktopSessionAvailability.captureError(needsScreen: needsScreen,
          isScreenLocked: DesktopSessionAvailability.isScreenLocked) {
          return AgentIPCResponse(id: request.id, error: locked)
        }
        return failure(request, .unavailable, error.localizedDescription)
      }
    } catch let error as DesktopCaptureFailure {
      switch error {
      case .tooLarge: return failure(request, .limitExceeded, error.localizedDescription)
      case .noDisplay, .failed:
        if let locked = DesktopSessionAvailability.captureError(needsScreen: needsScreen,
          isScreenLocked: DesktopSessionAvailability.isScreenLocked) {
          return AgentIPCResponse(id: request.id, error: locked)
        }
        if needsScreen && !CGPreflightScreenCaptureAccess() {
          ScreenRecordingPermissionPrompt.shared.show(automated: true)
          return failure(request, .permissionRequired,
            "Screen Recording access is no longer available. Allow Snapin in Privacy & Security, then retry.")
        }
        return failure(request, .unavailable, error.localizedDescription)
      }
    } catch let error as AgentImageProcessingError {
      return failure(request, .limitExceeded, error.localizedDescription)
    } catch let error as AgentArtifactStoreError {
      return failure(request, .limitExceeded, error.localizedDescription)
    } catch let error as AgentError {
      return AgentIPCResponse(id: request.id, error: error)
    } catch {
      if let locked = DesktopSessionAvailability.captureError(needsScreen: needsScreen,
        isScreenLocked: DesktopSessionAvailability.isScreenLocked) {
        return AgentIPCResponse(id: request.id, error: locked)
      }
      if let classified = AgentCaptureFailureClassifier.classify(error) {
        if classified.code == .permissionRequired {
          ScreenRecordingPermissionPrompt.shared.show(automated: true)
        }
        return AgentIPCResponse(id: request.id, error: classified)
      }
      return failure(request, .internalError, error.localizedDescription)
    }
  }

  private func execute(_ request: AgentIPCRequest, textWait: AgentTextWaitDeadline?) async throws -> AgentIPCResponse {
      await accessClearTask?.value
      try checkAccess()
      switch request.payload {
      case .screenStatus:
        return success(request, .screenStatus(statusResult()))
      case .listCaptureTargets(let input):
        return success(request, .listCaptureTargets(try await listTargets(input)))
      case .capture(let input):
        return success(request, .capture(try await capture(input, textWait: textWait)))
      case .findText(let input):
        try input.validate()
        let snapshot = try await edits.snapshot(captureID: input.captureID,
          expectedRevision: input.expectedRevision)
        let box = AgentCGImageBox(snapshot.image)
        let document = try await Task.detached(priority: .userInitiated) {
          try AgentImageProcessor.recognizeText(in: box.image)
        }.value
        try checkAccess()
        guard snapshot.artifact.expiresAt > Date() else {
          throw AgentError(code: .expired, message: "Capture expired while recognizing text. Capture again.")
        }
        return success(request, .findText(try AgentTextMatcher.find(input, document: document,
          revision: snapshot.artifact.revision, width: snapshot.image.width, height: snapshot.image.height)))
      case .editCapture(let input):
        let result = try await edits.edit(input)
        do { try checkAccess() }
        catch {
          await edits.discard(captureID: result.artifact.captureID, revision: result.artifact.revision)
          throw error
        }
        let artifact = try await makeArtifact(image: result.image,
          capturedAt: result.artifact.capturedAt,
          frame: cgRect(result.artifact.screenFramePoints), scale: result.artifact.image.scale,
          target: result.artifact.target, maximumDimension: 4096,
          includeOCR: false, previewFile: input.previewFile, editedMetadata: result.artifact)
        return success(request, .editCapture(artifact))
      case .processCapture(let input):
        let result = try await edits.process(input)
        do { try checkAccess() }
        catch {
          await edits.discard(captureID: result.artifact.captureID, revision: result.artifact.revision)
          throw error
        }
        let artifact = try await makeArtifact(image: result.image,
          capturedAt: result.artifact.capturedAt,
          frame: cgRect(result.artifact.screenFramePoints), scale: result.artifact.image.scale,
          target: result.artifact.target, maximumDimension: max(result.image.width, result.image.height),
          includeOCR: false, previewFile: input.previewFile, editedMetadata: result.artifact)
        return success(request, .processCapture(artifact))
      case .deliverCapture(let input):
        try input.validate()
        let snapshot: AgentEditResult
        if input.action == .edit {
          snapshot = try await edits.editableSnapshot(captureID: input.captureID,
            expectedRevision: input.expectedRevision)
        } else {
          snapshot = try await edits.snapshot(captureID: input.captureID,
            expectedRevision: input.expectedRevision)
        }
        try checkAccess()
        let result = try await delivery.deliver(input, snapshot: snapshot)
        return success(request, .deliverCapture(result))
      case .getLastCapture(let input):
        guard let snapshot = AgentLastCapture.shared.snapshot(maxAge: 10 * 60) else {
          return success(request, .getLastCapture(nil))
        }
        let artifact = try await makeArtifact(image: snapshot.image, capturedAt: snapshot.capturedAt,
          frame: CGRect(x: 0, y: 0, width: snapshot.image.width, height: snapshot.image.height),
          scale: 1, target: nil, maximumDimension: input.maximumDimension,
          includeOCR: input.includeOCR, previewFile: input.previewFile)
        return success(request, .getLastCapture(artifact))
      }
  }

  private func statusResult() -> ScreenStatusResult {
    let availability = DesktopSessionAvailability.status(
      agentEnabled: AppPreferences.shared.agentCaptureEnabled,
      isScreenLocked: DesktopSessionAvailability.isScreenLocked)
    return ScreenStatusResult(
      appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        ?? "development",
      permission: CGPreflightScreenCaptureAccess() ? .granted : .denied,
      broker: availability.broker,
      capabilities: ["display", "window", "region", "user_selection", "last_capture", "ocr",
        "edit_capture", "process_capture", "deliver_capture", "user_scrolling", "ocr_boxes",
        "native_crop", "compare", "combine", "number", "spotlight", "find_text",
        "text_only", "wait_for_stable", "wait_for_text"],
      diagnostics: availability.diagnostics)
  }

  private func listTargets(_ input: ListCaptureTargetsRequest) async throws
    -> ListCaptureTargetsResult
  {
    let result = try await AgentCapture.listTargets()
    try checkAccess()
    targetKinds.removeAll(keepingCapacity: true)
    var targets: [CaptureTargetDescriptor] = []
    if input.kinds.contains(.display) {
      targets += result.displays.map { display in
        targetKinds[display.token] = .display
        return CaptureTargetDescriptor(token: display.token, kind: .display,
          name: display.name, framePoints: rect(display.frame), scale: Double(display.scale),
          isFrontmost: display.isCurrent)
      }
    }
    if input.kinds.contains(.window) {
      targets += result.windows.map { window in
        targetKinds[window.token] = .window
        return CaptureTargetDescriptor(token: window.token, kind: .window,
          name: input.includeTitles ? window.title : nil, applicationName: window.application,
          bundleIdentifier: window.bundleIdentifier, framePoints: rect(window.frame),
          scale: Double(window.scale), isFrontmost: window.isFrontmost)
      }
    }
    return ListCaptureTargetsResult(targets: targets, expiresAt: result.expiresAt)
  }

  private func capture(_ input: CaptureRequest, textWait: AgentTextWaitDeadline?) async throws -> CaptureArtifact {
    let purpose = input.purpose.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !purpose.isEmpty, purpose.count <= 240 else {
      throw AgentError(code: .invalidRequest, message: "Capture purpose must be 1-240 characters.")
    }
    guard !input.textOnly || !input.previewFile else {
      throw AgentError(code: .invalidRequest, message: "text_only cannot create a preview_file.")
    }
    try input.validateWaitOptions()
    let sample: CaptureSample
    var warnings: [String]?
    switch input.target {
    case .frontmostWindow:
      sample = try await captureReadOnly(.frontmost, input: input)
    case .currentDisplay:
      sample = try await captureReadOnly(.currentDisplay, input: input)
    case .allDisplays:
      sample = try await captureReadOnly(.allDisplays, input: input)
    case .target(let token):
      guard let kind = targetKinds[token] else { throw AgentCaptureError.expiredTarget }
      sample = try await captureReadOnly(
        kind == .window ? .window(token: token) : .display(token: token),
        input: input)
    case .region(let displayToken, let value, .screenPoints):
      sample = try await captureReadOnly(
        .region(frame: cgRect(value), displayToken: displayToken),
        input: input)
    case .userSelection:
      let controller = captureController()
      // Framework timeouts, disabled access and abandoned selections must release the human UI
      // as well as the IPC waiter; never leave a stale overlay after returning CANCELLED.
      defer { controller.cancel() }
      let baseline = AgentLastCapture.shared.snapshot()?.capturedAt
      let generation = AgentLastCapture.shared.cancellationGeneration
      controller.begin(.capture, options: CaptureOptions(scope: .region,
        includeCursor: input.includeCursor))
      let selected = try await AgentLastCapture.shared.waitForCapture(
        after: baseline, cancellationGeneration: generation)
      sample = CaptureSample(result: AgentCapture.Result(image: selected.image, application: nil,
        bundleIdentifier: nil, window: nil, display: nil,
        frame: CGRect(x: 0, y: 0, width: selected.image.width, height: selected.image.height),
        scale: 1))
    case .userScrolling:
      let output = try await captureScrollingSelection()
      sample = CaptureSample(result: AgentCapture.Result(image: output.image, application: nil,
        bundleIdentifier: nil, window: nil, display: nil,
        frame: CGRect(x: 0, y: 0, width: output.image.width, height: output.image.height), scale: 1))
      warnings = output.partial ? ["Partial capture: tracking was interrupted or the length limit was reached. Only verified captured content is included."] : nil
    }
    try checkAccess()
    try textWait?.confirmMatch()
    let result = sample.result
    var artifact = try await makeArtifact(image: result.image, capturedAt: sample.capturedAt, frame: result.frame,
      scale: result.scale, target: descriptor(result), maximumDimension: input.maximumDimension,
      includeOCR: input.includeOCR || input.textOnly, previewFile: input.previewFile, warnings: warnings,
      textSample: sample.text, omitImageBytes: input.textOnly)
    artifact.matchedTextBlocks = sample.text?.matches
    if input.textOnly {
      guard artifact.editingAvailable == true else {
        throw AgentError(code: .limitExceeded, message: "Text-only capture requires retained pixels. Request a smaller maximum_dimension.")
      }
      artifact.imageOmitted = true
    }
    return artifact
  }

  private struct CaptureSample {
    let result: AgentCapture.Result
    var capturedAt = Date()
    var text: AgentTextSample?
  }

  private func captureReadOnly(_ requested: AgentCapture.Request,
    input: CaptureRequest) async throws -> CaptureSample {
    guard let duration = input.waitForText?.timeoutMilliseconds ?? input.waitForStable?.timeoutMilliseconds else {
      return CaptureSample(result: try await AgentCapture.capture(requested, includeCursor: input.includeCursor))
    }
    let started = ContinuousClock.now
    let deadline = started.advanced(by: .milliseconds(duration))
    let fixed = try await AgentCapture.fixedRequest(requested)
    let displays = DesktopCapture.displays()
    var detector = AgentStabilityDetector()
    var frame: CGRect?
    var dimensions: CGSize?
    func checkSamplingAccess() throws {
      try checkAccess()
      guard DesktopCapture.displays() == displays else { throw AgentCaptureError.targetChanged }
      guard CGPreflightScreenCaptureAccess() else {
        throw AgentError(code: .permissionRequired, message: "Screen Recording access changed during capture.")
      }
      if let error = DesktopSessionAvailability.captureError(needsScreen: true,
        isScreenLocked: DesktopSessionAvailability.isScreenLocked) { throw error }
    }
    // At most 41 frames and two full images transiently, independent of a slow framework.
    for _ in 0..<41 {
      try checkSamplingAccess()
      guard ContinuousClock.now < deadline else { break }
      let result = try await AgentCapture.capture(fixed, includeCursor: input.includeCursor)
      let capturedAt = Date()
      let size = CGSize(width: result.image.width, height: result.image.height)
      guard frame.map({ $0 == result.frame }) ?? true,
        dimensions.map({ $0 == size }) ?? true else { throw AgentCaptureError.targetChanged }
      frame = result.frame; dimensions = size
      if let options = input.waitForText {
        // Recognize the requested output size. Only the actual matching frame is encoded/cached.
        let found = try await AgentTextSample.recognize(result.image, limit: input.maximumDimension, options: options)
        try checkSamplingAccess()
        guard ContinuousClock.now < deadline else { break }
        if let found { return CaptureSample(result: result, capturedAt: capturedAt, text: found) }
      } else if let options = input.waitForStable {
        let signal = try AgentStabilityDetector.signal(result.image)
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        try checkSamplingAccess()
        guard ContinuousClock.now < deadline else { break }
        if detector.observe(signal, timestamp: seconds, quietMilliseconds: options.quietMilliseconds) {
          return CaptureSample(result: result, capturedAt: capturedAt)
        }
      }
      let interval = Duration.milliseconds(input.waitForText == nil ? 250 : 400)
      try await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: interval)), clock: .continuous)
    }
    if input.waitForText != nil { throw AgentTextWaitDeadline.failure }
    throw AgentError(code: .unavailable, message: "The target did not become visually quiet before timeout. No screenshot was returned.",
      details: ["reason": .string("stability_timeout")])
  }

  private func captureScrollingSelection() async throws -> (image: CGImage, partial: Bool) {
    let controller = captureController()
    var completed: Result<(CGImage, Bool), AgentSelectionWaitError>?
    defer {
      controller.cancelPendingAgentScrollingSelection()
      ScrollCaptureFlow.shared.cancelAgentCapture()
    }
    controller.beginAgentScrollingSelection(selected: { region, application in
      ScrollCaptureFlow.shared.start(region: region, sourceApplication: application,
        agentCompletion: { image, partial in
          if let image { completed = .success((image, partial)) }
          else { completed = .failure(.cancelled) }
        })
    }, cancelled: { completed = .failure(.cancelled) })
    let deadline = ContinuousClock.now.advanced(by: .seconds(120))
    while ContinuousClock.now < deadline {
      try checkAccess()
      if let completed {
        let value = try completed.get()
        return (value.0, value.1)
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    throw AgentSelectionWaitError.timedOut
  }

  private func makeArtifact(
    image: CGImage, capturedAt: Date, frame: CGRect, scale: CGFloat,
    target: CaptureTargetDescriptor?, maximumDimension: Int?, includeOCR: Bool, previewFile: Bool,
    editedMetadata: CaptureArtifact? = nil, warnings: [String]? = nil, textSample: AgentTextSample? = nil,
    omitImageBytes: Bool = false
  ) async throws -> CaptureArtifact {
    let box = AgentCGImageBox(image)
    let processed = try await Task.detached(priority: .userInitiated) {
      if let textSample {
        return try AgentImageProcessor.encode(textSample.image, ocr: includeOCR ? textSample.document : nil)
      }
      return try AgentImageProcessor.process(box.image, maximumDimension: maximumDimension,
        includeOCR: includeOCR, preserveDimensions: editedMetadata != nil)
    }.value
    try checkAccess()
    // Only an explicit opt-in creates a preview. Request data never selects its destination.
    var stored: AgentArtifact?
    var committed = false
    defer {
      // Encoding/cache registration can fail after preview creation too. Never leave a
      // failed request's preview behind merely because the TTL cleaner will run later.
      if !committed, let stored { try? store.remove(stored.id) }
    }
    if previewFile {
      let root = store.rootDirectory
      let png = processed.png
      stored = try await Task.detached(priority: .utility) {
        try AgentArtifactStore(rootDirectory: root).storePNG(png)
      }.value
      try checkAccess()
    }
    let captureID = stored?.id.uuidString.lowercased() ?? UUID().uuidString.lowercased()
    let expiresAt = stored?.expiresAt ?? Date().addingTimeInterval(60)
    let outputScale = scale * CGFloat(processed.image.width) / CGFloat(max(1, image.width))
    let captureImage = CaptureImage(
      widthPixels: processed.image.width, heightPixels: processed.image.height,
      scale: Double(outputScale), sha256: processed.sha256, byteLength: processed.png.count,
      base64Data: omitImageBytes ? nil : processed.png.base64EncodedString(), localPreviewPath: stored?.url.path)
    var artifact = CaptureArtifact(captureID: captureID, capturedAt: capturedAt,
      expiresAt: expiresAt, target: target, screenFramePoints: rect(frame),
      image: captureImage, ocr: processed.ocr, grantID: "settings-opt-in")
    artifact.warnings = warnings
    if let metadata = editedMetadata {
      artifact.captureID = metadata.captureID
      artifact.expiresAt = metadata.expiresAt
      artifact.annotations = metadata.annotations
      artifact.revision = metadata.revision
      artifact.editingAvailable = true
      artifact.sourcePixelSize = metadata.sourcePixelSize
      artifact.comparison = metadata.comparison
      artifact.warnings = metadata.warnings
    } else {
      do {
        let metadata = try await edits.register(image: processed.image, artifact: artifact, sourceImage: image)
        artifact.captureID = metadata.captureID
        artifact.expiresAt = metadata.expiresAt
        artifact.annotations = metadata.annotations
        artifact.revision = metadata.revision
        artifact.editingAvailable = true
        artifact.sourcePixelSize = metadata.sourcePixelSize
      } catch let error as AgentError where error.code == .limitExceeded {
        // Large captures remain usable even when they cannot fit the bounded editing cache.
        artifact.editingAvailable = false
      }
    }
    do { try checkAccess() }
    catch {
      // A cancelled framework/encoding task can resume after the next IPC request completed.
      // Clean up only this artifact; access revocation still clears the store via its observer.
      await edits.discard(captureID: artifact.captureID, revision: artifact.revision)
      throw error
    }
    committed = true
    return artifact
  }

  private func descriptor(_ result: AgentCapture.Result) -> CaptureTargetDescriptor? {
    if let title = result.window {
      return CaptureTargetDescriptor(token: "", kind: .window, name: title,
        applicationName: result.application, bundleIdentifier: result.bundleIdentifier,
        framePoints: rect(result.frame), scale: Double(result.scale), isFrontmost: true)
    }
    if result.display != nil {
      return CaptureTargetDescriptor(token: "", kind: .display, name: result.display,
        framePoints: rect(result.frame), scale: Double(result.scale), isFrontmost: false)
    }
    return nil
  }

  private func success(_ request: AgentIPCRequest, _ result: AgentResultPayload)
    -> AgentIPCResponse
  {
    if case .screenStatus = request.payload {
      return AgentIPCResponse(id: request.id, result: result)
    }
    guard AppPreferences.shared.agentCaptureEnabled, !Task.isCancelled else {
      return failure(request, .consentRequired, "Local Agent screenshots are disabled.")
    }
    return AgentIPCResponse(id: request.id, result: result)
  }

  private func checkAccess() throws {
    try Task.checkCancellation()
    if let epoch = AgentEditAccess.epoch, epoch != AppPreferences.agentAccessEpoch {
      throw AgentError(code: .consentRequired, message: "Agent access changed; request again only with current user consent.")
    }
    guard AppPreferences.shared.agentCaptureEnabled else {
      throw AgentError(code: .consentRequired, message: "Local Agent screenshots are disabled.")
    }
  }

  /// An unresponsive framework callback must not retain the broker's busy state forever.
  /// Unstructured work is cancelled on timeout, and checks access before producing any result.
  private func withDeadline<T: Sendable>(duration: Duration, textWait: AgentTextWaitDeadline?,
    operation: @escaping @MainActor () async throws -> T) async throws -> T
  {
    // Framework calls may ignore cancellation. Bound orphaned work as well as live IPC clients.
    guard inFlightWork < 2 else {
      throw AgentError(code: .unavailable,
        message: "macOS capture is not responding. Restart Snapin before trying again.")
    }
    try Task.checkCancellation()
    let pending = AgentBrokerCompletion<T>()
    defer { textWait?.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        pending.attach(continuation)
        guard !Task.isCancelled else { pending.cancel(); return }
        inFlightWork += 1
        let work = Task { @MainActor in
          defer { self.inFlightWork -= 1 }
          do { pending.finish(.success(try await operation())) }
          catch { pending.finish(.failure(error)) }
        }
        pending.work = work
        textWait?.arm {
          if pending.finish(.failure(AgentTextWaitDeadline.failure)) { work.cancel() }
        }
        pending.timer = Task { @MainActor in
          do { try await Task.sleep(for: duration) }
          catch { return }
          if pending.finish(.failure(AgentError(code: .unavailable,
            message: "Snapin capture timed out. Please try again.",
            details: ["reason": .string("operation_timeout")]))) { work.cancel() }
        }
      }
    } onCancel: {
      Task { @MainActor in pending.cancel() }
    }
  }

  private func failure(_ request: AgentIPCRequest, _ code: AgentErrorCode, _ message: String)
    -> AgentIPCResponse
  {
    AgentIPCResponse(id: request.id, error: AgentError(code: code, message: message))
  }

  private func rect(_ value: CGRect) -> RectValue {
    RectValue(x: value.minX, y: value.minY, width: value.width, height: value.height)
  }

  private func cgRect(_ value: RectValue) -> CGRect {
    CGRect(x: value.x, y: value.y, width: value.width, height: value.height)
  }
}

enum AgentDiagnosticTiming {
  static func code(_ response: AgentIPCResponse) -> DiagnosticCode? {
    if let error = response.error {
      if error.details?["reason"] == .string("operation_timeout") { return .operationTimeout }
      if error.details?["reason"] == .string("screen_session_locked") { return .screenSessionLocked }
      // The raw value originates in a closed, typed protocol enum, never an error message.
      return DiagnosticCode(rawValue: error.code.rawValue)
    }
    return outcome(response) == .cancelled ? .cancelled : nil
  }
  static func shouldMeasure(_ payload: AgentRequestPayload) -> Bool {
    switch payload {
    case .capture(let input):
      switch input.target {
      case .userSelection, .userScrolling: return false
      default: return true
      }
    case .deliverCapture(let input): return input.action != .export
    default: return true
    }
  }

  static func outcome(_ response: AgentIPCResponse) -> DiagnosticOutcome {
    if let error = response.error {
      switch error.code {
      case .cancelled: return .cancelled
      case .permissionRequired: return .permissionRequired
      case .busy: return .busy
      default:
        return error.details?["reason"] == .string("operation_timeout") ? .timeout : .failure
      }
    }
    if let result = response.result, case .deliverCapture(let delivery) = result,
      delivery.status == .cancelled {
      return .cancelled
    }
    return response.result == nil ? .failure : .success
  }
}

/// ScreenCaptureKit or Vision can stall. Race the OCR phase against a wall-clock
/// limit, then allow the accepted frame to encode under the independent operation limit.
@MainActor
final class AgentTextWaitDeadline {
  static let failure = AgentError(code: .unavailable,
    message: "No frame with the requested OCR text was recognized before the deadline.",
    details: ["reason": .string("text_wait_timeout")])
  private let expiresAt: ContinuousClock.Instant
  private var timer: Task<Void, Never>?

  init(timeout: Duration, now: ContinuousClock.Instant = .now) {
    expiresAt = now.advanced(by: timeout)
  }

  func arm(onTimeout: @escaping @MainActor () -> Void) {
    let deadline = expiresAt
    timer = Task {
      do { try await Task.sleep(until: deadline, clock: .continuous) }
      catch { return }
      guard !Task.isCancelled else { return }
      onTimeout()
    }
  }

  func confirmMatch(now: ContinuousClock.Instant = .now) throws {
    guard now < expiresAt else { throw Self.failure }
    cancel()
  }

  func cancel() { timer?.cancel(); timer = nil }
}

@MainActor
private final class AgentBrokerCompletion<T: Sendable> {
  private var continuation: CheckedContinuation<T, Error>?
  private var cancelled = false
  var work: Task<Void, Never>?
  var timer: Task<Void, Never>?
  func attach(_ continuation: CheckedContinuation<T, Error>) {
    self.continuation = continuation
    if cancelled { cancel() }
  }
  func cancel() {
    cancelled = true
    work?.cancel()
    _ = finish(.failure(CancellationError()))
  }
  @discardableResult func finish(_ result: Swift.Result<T, Error>) -> Bool {
    guard let continuation else { return false }
    self.continuation = nil
    timer?.cancel(); timer = nil; work = nil
    continuation.resume(with: result)
    return true
  }
}

private final class AgentCGImageBox: @unchecked Sendable {
  let image: CGImage
  init(_ image: CGImage) { self.image = image }
}

enum AgentEditAccess {
  @TaskLocal static var epoch: UUID?
}

private final class AgentAccessObserver: @unchecked Sendable {
  private let token: NSObjectProtocol
  @MainActor init(_ changed: @escaping @MainActor @Sendable () -> Void) {
    token = NotificationCenter.default.addObserver(forName: AppPreferences.agentAccessChanged,
      object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { changed() }
      }
  }
  deinit { NotificationCenter.default.removeObserver(token) }
}
