import AppKit
@preconcurrency import ScreenCaptureKit

struct DisplayGeometry: Equatable, Sendable {
  let id: CGDirectDisplayID
  let frame: CGRect
  let scale: CGFloat
}

private final class ShareableContentBox: @unchecked Sendable {
  // Immutable framework snapshot, read only by capture tasks; filters/configurations
  // are created separately for each display and never shared between tasks.
  let value: SCShareableContent?
  init(_ value: SCShareableContent?) { self.value = value }
}

/// ScreenCaptureKit's async overlay does not guarantee that cancelling its Task resumes the
/// awaiting caller. Bridge the callbacks ourselves, so an overdue reply cannot keep the UI's
/// capture lock held, or publish an image after the Agent request has already been cancelled.
/// This bounds the wait, not the framework's underlying work (which has no cancellation API).
enum CaptureFrameworkAwaiter {
  static func run<Value: Sendable>(
    timeout: TimeInterval = 7, limiter: CaptureFrameworkLimiter = .shared,
    start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
  ) async throws -> Value {
    try Task.checkCancellation()
    let lease = try limiter.acquire()
    let pending = CaptureFrameworkCompletion<Value>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard pending.attach(continuation), !Task.isCancelled else {
          pending.finish(.failure(CancellationError()))
          lease.release()
          return
        }
        pending.scheduleTimeout(after: timeout)
        start { result in
          // A timed-out native operation still occupies a slot until its actual callback.
          // Repeated retries must not accumulate unbounded framework requests or bitmaps.
          lease.release()
          pending.finish(result)
        }
      }
    } onCancel: {
      pending.finish(.failure(CancellationError()))
    }
  }
}

final class CaptureFrameworkLimiter: @unchecked Sendable {
  static let shared = CaptureFrameworkLimiter(maximumOutstanding: 4)
  private let lock = NSLock()
  private let maximumOutstanding: Int
  private var outstanding = 0

  init(maximumOutstanding: Int) { self.maximumOutstanding = maximumOutstanding }

  func acquire() throws -> CaptureFrameworkLease {
    lock.lock()
    defer { lock.unlock() }
    guard outstanding < maximumOutstanding else {
      throw DesktopCaptureFailure.failed("系统屏幕采集服务尚未响应，请稍后重试；若持续出现，请重新启动 Snapin。")
    }
    outstanding += 1
    return CaptureFrameworkLease { [self] in
      lock.lock()
      outstanding -= 1
      lock.unlock()
    }
  }
}

final class CaptureFrameworkLease: @unchecked Sendable {
  private let lock = NSLock()
  private var releaseWork: (@Sendable () -> Void)?
  init(release: @escaping @Sendable () -> Void) { releaseWork = release }
  func release() {
    lock.lock()
    let work = releaseWork
    releaseWork = nil
    lock.unlock()
    work?()
  }
}

private final class CaptureFrameworkCompletion<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var result: Result<Value, Error>?
  private var timer: DispatchWorkItem?

  func attach(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
    lock.lock()
    if let result {
      lock.unlock()
      continuation.resume(with: result)
      return false
    }
    self.continuation = continuation
    lock.unlock()
    return true
  }

  func scheduleTimeout(after seconds: TimeInterval) {
    let timer = DispatchWorkItem { [weak self] in
      self?.finish(.failure(DesktopCaptureFailure.failed(
        "系统屏幕采集超时，请重试；若持续出现，请检查屏幕录制权限或重新启动 Snapin。")))
    }
    lock.lock()
    guard result == nil else { lock.unlock(); return }
    self.timer = timer
    lock.unlock()
    DispatchQueue.global(qos: .userInitiated).asyncAfter(
      deadline: .now() + max(0, seconds), execute: timer)
  }

  func finish(_ result: Result<Value, Error>) {
    lock.lock()
    guard self.result == nil else { lock.unlock(); return }
    self.result = result
    let continuation = continuation
    self.continuation = nil
    let timer = timer
    self.timer = nil
    lock.unlock()
    timer?.cancel()
    continuation?.resume(with: result)
  }
}

/// Shared by normal screenshots and Agent screenshots; no extra enumeration or prewarming is
/// introduced on the normal capture path. Immutable framework values cross the callback safely.
enum ScreenCaptureService {
  private final class Content: @unchecked Sendable {
    let value: SCShareableContent
    init(_ value: SCShareableContent) { self.value = value }
  }

  static func content() async throws -> SCShareableContent {
    let boxed: Content = try await CaptureFrameworkAwaiter.run { complete in
      SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { value, error in
        if let error { complete(.failure(error)) }
        else if let value { complete(.success(Content(value))) }
        else { complete(.failure(DesktopCaptureFailure.failed("系统未返回可采集窗口。"))) }
      }
    }
    try Task.checkCancellation()
    return boxed.value
  }

  @available(macOS 14.0, *)
  static func image(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
    let image: CGImage = try await CaptureFrameworkAwaiter.run { complete in
      SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
        if let error { complete(.failure(error)) }
        else if let image, image.width > 0, image.height > 0 { complete(.success(image)) }
        else { complete(.failure(DesktopCaptureFailure.failed("系统未返回有效图像。"))) }
      }
    }
    try Task.checkCancellation()
    return image
  }
}

enum DesktopGeometry {
  /// Ignore enumeration order, but reject an image captured against stale IDs/scale/positions.
  static func validateUnchanged(_ before: [DisplayGeometry], _ after: [DisplayGeometry]) throws {
    guard before.sorted(by: { $0.id < $1.id }) == after.sorted(by: { $0.id < $1.id }) else {
      throw DesktopCaptureFailure.failed("显示器配置已改变，请重新截图。")
    }
  }
  /// Reject impossible/oversized allocations before querying the capture service.
  static func validateCaptureBudget(_ displays: [DisplayGeometry], composited: Bool) throws {
    guard !displays.isEmpty else { throw DesktopCaptureFailure.noDisplay }
    var total: Double = 0
    for display in displays {
      let frame = display.frame
      guard frame.width.isFinite, frame.height.isFinite, frame.minX.isFinite, frame.minY.isFinite,
        frame.width > 0, frame.height > 0, display.scale.isFinite, display.scale > 0
      else { throw DesktopCaptureFailure.tooLarge }
      let pixels = ceil(frame.width * display.scale) * ceil(frame.height * display.scale)
      guard pixels <= 40_000_000 else { throw DesktopCaptureFailure.tooLarge }
      total += pixels
    }
    guard total <= 60_000_000 else { throw DesktopCaptureFailure.tooLarge }
    if composited {
      let canvas = union(displays)
      let scale = displays.map(\.scale).max() ?? 1
      guard ceil(canvas.width * scale) * ceil(canvas.height * scale) <= 40_000_000 else {
        throw DesktopCaptureFailure.tooLarge
      }
    }
  }
  static func union(_ displays: [DisplayGeometry]) -> CGRect {
    displays.reduce(CGRect.null) { $0.union($1.frame) }
  }
  static func localWindow(_ quartz: CGRect, primaryTop: CGFloat, canvas: CGRect) -> CGRect {
    CGRect(
      x: quartz.minX - canvas.minX, y: primaryTop - quartz.maxY - canvas.minY,
      width: quartz.width, height: quartz.height
    ).intersection(CGRect(origin: .zero, size: canvas.size))
  }
}

enum DesktopCaptureFailure: LocalizedError {
  case noDisplay, tooLarge
  case failed(String)
  var errorDescription: String? {
    switch self {
    case .noDisplay: "没有找到可用显示器。"
    case .tooLarge: "屏幕图像超过安全内存上限，请降低显示器分辨率或暂时断开部分显示器后重试。"
    case .failed(let detail): "屏幕采集失败：\(detail)"
    }
  }
}

@MainActor
enum DesktopCapture {
  private static var busy = false
  struct Snapshot {
    let image: CGImage
    let frame: CGRect
    let windows: [CGRect]
  }
  private struct IndexedImage: @unchecked Sendable {
    let index: Int
    let image: CGImage
  }
  nonisolated private static func captureImages(
    _ displays: [DisplayGeometry], contentBox: ShareableContentBox,
    excludedOwnWindowIDs: Set<CGWindowID>, includeCursor: Bool
  ) async throws -> [IndexedImage] {
    try await withThrowingTaskGroup(of: IndexedImage.self) { group in
      // Keep healthy large monitor setups supported without exceeding the native-call cap.
      // The common one-to-four-display path remains fully parallel.
      let initialCount = min(displays.count, 4)
      for index in 0..<initialCount {
        let display = displays[index]
        group.addTask {
          IndexedImage(index: index, image: try await captureDisplay(
            display, contentBox: contentBox, excludedOwnWindowIDs: excludedOwnWindowIDs,
            includeCursor: includeCursor))
        }
      }
      var captured: [IndexedImage] = []
      captured.reserveCapacity(displays.count)
      var nextIndex = initialCount
      for try await item in group {
        captured.append(item)
        if nextIndex < displays.count {
          let index = nextIndex
          let display = displays[index]
          nextIndex += 1
          group.addTask {
            IndexedImage(index: index, image: try await captureDisplay(
              display, contentBox: contentBox, excludedOwnWindowIDs: excludedOwnWindowIDs,
              includeCursor: includeCursor))
          }
        }
      }
      return captured.sorted { $0.index < $1.index }
    }
  }
  static func displays() -> [DisplayGeometry] {
    NSScreen.screens.compactMap { screen in
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
      else { return nil }
      return DisplayGeometry(
        id: id.uint32Value, frame: screen.frame, scale: screen.backingScaleFactor)
    }
  }
  /// ScreenPin's capture chrome must never be baked into a screenshot, but pinned images are
  /// user-visible content and intentionally remain capturable on subsequent screenshots.
  static func excludedOwnWindowIDs(_ windows: [NSWindow] = NSApp.windows) -> Set<CGWindowID> {
    Set(windows.compactMap { window in
      guard !(window is PinPanel) else { return nil }
      return validWindowID(window.windowNumber)
    })
  }
  static func validWindowID(_ number: Int) -> CGWindowID? {
    guard number > 0 else { return nil }
    return CGWindowID(exactly: number)
  }
  /// One shareable-content query for the whole session. Native display images are
  /// retained directly: no second full-sized bitmap allocation or Retina upscaling.
  static func captureSurfaces(includeCursor: Bool = false) async throws -> [Snapshot] {
    guard !busy else { throw DesktopCaptureFailure.failed("已有屏幕采集尚未结束，请稍候。") }
    busy = true
    defer { busy = false }
    let available = displays()
    try DesktopGeometry.validateCaptureBudget(available, composited: false)
    let content = try await shareableContent()
    let contentBox = ShareableContentBox(content)
    let excludedOwnWindowIDs = excludedOwnWindowIDs()
    let canvas = DesktopGeometry.union(available)
    // Window enumeration is a separate WindowServer round trip. Start the display capture first
    // so both requests overlap instead of adding their latency on the screenshot hot path.
    async let pendingImages = captureImages(available, contentBox: contentBox,
      excludedOwnWindowIDs: excludedOwnWindowIDs, includeCursor: includeCursor)
    let candidates = windowCandidates(canvas: canvas)
    let images = try await pendingImages
    try DesktopGeometry.validateUnchanged(available, displays())
    var result: [Snapshot] = []
    result.reserveCapacity(available.count)
    for (display, captured) in zip(available, images) {
      let localBounds = CGRect(origin: .zero, size: display.frame.size)
      let windows = candidates.compactMap { candidate -> CGRect? in
        let local = candidate.offsetBy(dx: canvas.minX - display.frame.minX,
          dy: canvas.minY - display.frame.minY).intersection(localBounds)
        return !local.isNull && local.width > 40 && local.height > 40 ? local : nil
      }
      result.append(Snapshot(image: captured.image, frame: display.frame, windows: windows))
    }
    return result
  }
  private static func shareableContent() async throws -> SCShareableContent? {
    try Task.checkCancellation()
    if #available(macOS 14.0, *) {
      let content = try await ScreenCaptureService.content()
      try Task.checkCancellation()
      return content
    }
    return nil
  }
  nonisolated private static func captureDisplay(
    _ display: DisplayGeometry, contentBox: ShareableContentBox,
    excludedOwnWindowIDs: Set<CGWindowID>, includeCursor: Bool = false
  ) async throws -> CGImage {
    try Task.checkCancellation()
    let image: CGImage
    if #available(macOS 14.0, *), let content = contentBox.value {
      guard let scDisplay = content.displays.first(where: { $0.displayID == display.id }) else {
        throw DesktopCaptureFailure.noDisplay
      }
      let ownWindows = content.windows.filter {
        $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
          && excludedOwnWindowIDs.contains($0.windowID)
      }
      let filter = SCContentFilter(display: scDisplay, excludingWindows: ownWindows)
      let configuration = SCStreamConfiguration()
      configuration.width = Int(ceil(display.frame.width * display.scale))
      configuration.height = Int(ceil(display.frame.height * display.scale))
      configuration.showsCursor = includeCursor
      configuration.capturesAudio = false
      image = try await ScreenCaptureService.image(filter: filter, configuration: configuration)
    } else {
      guard let captured = CGDisplayCreateImage(display.id) else {
        throw DesktopCaptureFailure.failed("系统未返回图像，请检查录屏权限。")
      }
      image = captured
    }
    try Task.checkCancellation()
    return image
  }
  static func capture(
    allDisplays: Bool = false, target: CGDirectDisplayID? = nil, includeCursor: Bool = false
  ) async throws
    -> Snapshot
  {
    guard !busy else { throw DesktopCaptureFailure.failed("已有屏幕采集尚未结束。请稍候；若持续无响应，请重新启动应用。") }
    busy = true
    defer { busy = false }
    let available = displays()
    let pointer = NSEvent.mouseLocation
    let selected =
      allDisplays
      ? available
      : available.filter { display in
        if let target { return display.id == target }
        return display.frame.contains(pointer)
      }
    if target != nil && selected.isEmpty { throw DesktopCaptureFailure.noDisplay }
    let displays = selected.isEmpty ? Array(available.prefix(1)) : selected
    try DesktopGeometry.validateCaptureBudget(displays, composited: allDisplays)
    let content = try await shareableContent()
    let contentBox = ShareableContentBox(content)
    let excludedOwnWindowIDs = excludedOwnWindowIDs()
    if displays.count == 1, let display = displays.first {
      async let pendingImage = captureDisplay(
        display, contentBox: contentBox, excludedOwnWindowIDs: excludedOwnWindowIDs,
        includeCursor: includeCursor)
      let windows = windowCandidates(canvas: display.frame)
      let image = try await pendingImage
      try DesktopGeometry.validateUnchanged(available, Self.displays())
      return Snapshot(image: image, frame: display.frame, windows: windows)
    }
    let canvas = DesktopGeometry.union(displays)
    let scale = displays.map(\.scale).max() ?? 1
    let width = Int(ceil(canvas.width * scale))
    let height = Int(ceil(canvas.height * scale))
    guard width > 0, height > 0, Double(width) * Double(height) <= 40_000_000 else {
      throw DesktopCaptureFailure.tooLarge
    }
    async let pendingImages = captureImages(displays, contentBox: contentBox,
      excludedOwnWindowIDs: excludedOwnWindowIDs, includeCursor: includeCursor)
    let windows = windowCandidates(canvas: canvas)
    let captured = try await pendingImages
    let snapshot = try await composite(captured, displays: displays, canvas: canvas, scale: scale,
      windows: windows)
    try DesktopGeometry.validateUnchanged(available, Self.displays())
    return snapshot
  }

  /// Bitmap allocation and drawing run on Swift's generic executor, never the AppKit main actor.
  nonisolated private static func composite(
    _ images: [IndexedImage], displays: [DisplayGeometry], canvas: CGRect, scale: CGFloat,
    windows: [CGRect]
  ) async throws -> Snapshot {
    try Task.checkCancellation()
    let width = Int(ceil(canvas.width * scale))
    let height = Int(ceil(canvas.height * scale))
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else {
      throw DesktopCaptureFailure.tooLarge
    }
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    for (display, captured) in zip(displays, images) {
      try Task.checkCancellation()
      context.draw(captured.image, in: display.frame.offsetBy(dx: -canvas.minX, dy: -canvas.minY))
    }
    guard let image = context.makeImage() else { throw DesktopCaptureFailure.tooLarge }
    return Snapshot(image: image, frame: canvas, windows: windows)
  }
  static func windowCandidates(canvas: CGRect) -> [CGRect] {
    let primaryTop = NSScreen.screens.first?.frame.maxY ?? canvas.maxY
    let records =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return records.compactMap { record in
      guard
        (record[kCGWindowOwnerPID as String] as? Int32)
          != ProcessInfo.processInfo.processIdentifier,
        (record[kCGWindowLayer as String] as? Int) == 0,
        (record[kCGWindowAlpha as String] as? Double ?? 1) > 0,
        let raw = record[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: raw)
      else { return nil }
      let local = DesktopGeometry.localWindow(frame, primaryTop: primaryTop, canvas: canvas)
      return local.width > 40 && local.height > 40 && !local.isNull ? local : nil
    }
  }
}
