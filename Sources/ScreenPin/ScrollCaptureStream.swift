import AppKit
@preconcurrency import ScreenCaptureKit
import CoreImage
import OSLog

/// The flow owns lifetime and UI; the stream owns native frame production. The
/// boundary also lets lifecycle regressions run without recording a real screen.
protocol ScrollCaptureStreaming: Sendable {
  var frames: AsyncThrowingStream<CGImage, Error> { get }
  @MainActor func start(display: DisplayGeometry, region: CGRect,
    includeOwnApplication: Bool) async throws
  @MainActor func stop() async
}

enum ScrollStreamGeometry {
  static func pixels(display: DisplayGeometry, region: CGRect) -> CGRect? {
    SelectionGeometry.pixels(for: region.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY),
      in: CGRect(origin: .zero, size: display.frame.size),
      imageSize: CGSize(width: ceil(display.frame.width * display.scale),
        height: ceil(display.frame.height * display.scale)))
  }
}

/// The system can finish starting a stream after its awaiting task was cancelled.
/// This small cross-queue state gate prevents late frames and asks that late
/// successful startup callback to stop its underlying stream again.
final class ScrollStreamLifetime: @unchecked Sendable {
  private let lock = NSLock()
  private var started = false
  private var stopped = false
  private var nativeSession: ScrollNativeSessionLease?

  func begin() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !started, !stopped else { return false }
    started = true
    return true
  }
  var acceptsFrames: Bool {
    lock.lock(); defer { lock.unlock() }
    return started && !stopped
  }
  func requestStop() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !stopped else { return false }
    stopped = true
    return true
  }
  var mustStopLateStart: Bool {
    lock.lock(); defer { lock.unlock() }
    return stopped
  }
  func attachNativeSession(_ session: ScrollNativeSessionLease) {
    lock.lock()
    nativeSession = session
    let alreadyStopped = stopped
    lock.unlock()
    if alreadyStopped { session.abandonIfNotStarted() }
  }
  func nativeStreamStopped() {
    lock.lock()
    stopped = true
    let session = nativeSession
    lock.unlock()
    session?.nativeStopped()
  }
}

/// A separate lease follows the real native stream, not just its startup
/// callback. A missing/failed stop callback must not allow unlimited subsequent
/// streams. No stream/output reference is retained here (no ARC capture cycle).
final class ScrollNativeSessionLease: @unchecked Sendable {
  private let lock = NSLock()
  private var lease: CaptureFrameworkLease?
  private var requestedStart = false
  private var finishedStart = false
  private var abandoned = false

  init(_ lease: CaptureFrameworkLease) { self.lease = lease }
  func beginStart() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !abandoned, !requestedStart else { return false }
    requestedStart = true
    return true
  }
  func abandonIfNotStarted() {
    lock.lock()
    guard !requestedStart else { lock.unlock(); return }
    abandoned = true
    let release = lease; lease = nil
    lock.unlock()
    release?.release()
  }
  func startCompleted(succeeded: Bool) {
    lock.lock()
    finishedStart = true
    let release = succeeded ? nil : lease
    if !succeeded { lease = nil }
    lock.unlock()
    release?.release()
  }
  var stopIsAfterStart: Bool {
    lock.lock(); defer { lock.unlock() }
    return finishedStart
  }
  func stopCompleted(succeeded: Bool, issuedAfterStart: Bool) {
    lock.lock()
    // A stop sent while startup was in flight cannot confirm that a late
    // successful start is stopped. Its callback must perform a fresh stop.
    let release = succeeded && issuedAfterStart && finishedStart ? lease : nil
    if release != nil { lease = nil }
    lock.unlock()
    release?.release()
  }
  func nativeStopped() {
    lock.lock()
    // didStopWithError confirms the running stream ended even when a later
    // stopCapture reports already-stopped. While startup is still unresolved,
    // keep the slot: a late successful start must receive its own fresh stop.
    let release = finishedStart ? lease : nil
    if release != nil { lease = nil }
    lock.unlock()
    release?.release()
  }
}

private final class ScrollNativeStreamBox: @unchecked Sendable {
  // Cross-queue use is limited to ScreenCaptureKit's documented async start /
  // stop methods. Sample output remains on its dedicated serial queue.
  let stream: SCStream
  let sessionLease: ScrollNativeSessionLease
  init(stream: SCStream, lease: ScrollNativeSessionLease) {
    self.stream = stream; sessionLease = lease
  }
  func stop() {
    Self.stop(stream, lease: sessionLease)
  }
  private static func stop(_ stream: SCStream, lease: ScrollNativeSessionLease) {
    let afterStart = lease.stopIsAfterStart
    // Deliberately use the callback API: cancellation must not skip cleanup.
    // The callback only retains the small lease, not the stream or its output.
    stream.stopCapture { error in
      lease.stopCompleted(succeeded: error == nil, issuedAfterStart: afterStart)
    }
  }
  static func start(_ boxed: ScrollNativeStreamBox, lifetime: ScrollStreamLifetime,
    limiter: CaptureFrameworkLimiter) async throws {
    do {
      let _: Bool = try await CaptureFrameworkAwaiter.run(timeout: 7, limiter: limiter) { complete in
        let lease = boxed.sessionLease
        guard lease.beginStart() else { complete(.failure(CancellationError())); return }
        // Do not retain the stream through its own potentially missing callback.
        boxed.stream.startCapture { [weak stream = boxed.stream] error in
          lease.startCompleted(succeeded: error == nil)
          if let error { complete(.failure(error)) }
          else {
            if lifetime.mustStopLateStart, let stream { Self.stop(stream, lease: lease) }
            complete(.success(true))
          }
        }
      }
    } catch {
      boxed.sessionLease.abandonIfNotStarted()
      throw error
    }
  }
}

/// One display stream per session. Only a small, bounded number of selected-region
/// images survives the output callback; recording is never written to disk.
final class ScrollCaptureStream: NSObject, SCStreamOutput, SCStreamDelegate,
  ScrollCaptureStreaming, @unchecked Sendable {
  let frames: AsyncThrowingStream<CGImage, Error>
  private let continuation: AsyncThrowingStream<CGImage, Error>.Continuation
  private let queue = DispatchQueue(label: "local.screenpin.scroll.frames", qos: .userInitiated)
  private let context = CIContext(options: [.cacheIntermediates: false])
  private let lifetime = ScrollStreamLifetime()
  // A non-responsive long-capture operation must not consume the ordinary
  // screenshot service's slots. Keep its own underlying native work bounded.
  private static let operationLimiter = CaptureFrameworkLimiter(maximumOutstanding: 4)
  private static let sessionLimiter = CaptureFrameworkLimiter(maximumOutstanding: 2)
  private var stream: ScrollNativeStreamBox?
  // Accessed exclusively on the serial sample output queue.
  private var receivedFrames = 0
  private var droppedFrames = 0

  override init() {
    let pair = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(3))
    frames = pair.stream
    continuation = pair.continuation
    super.init()
  }
  @MainActor
  func start(display: DisplayGeometry, region: CGRect, includeOwnApplication: Bool = false) async throws {
    guard lifetime.begin() else { throw CancellationError() }
    let content = try await ScreenCaptureService.content()
    try Task.checkCancellation()
    guard let screen = content.displays.first(where: { $0.displayID == display.id }) else {
      throw DesktopCaptureFailure.noDisplay
    }
    let own = content.applications.filter {
      !includeOwnApplication && $0.processID == ProcessInfo.processInfo.processIdentifier
    }
    let filter = SCContentFilter(display: screen, excludingApplications: own, exceptingWindows: [])
    let config = SCStreamConfiguration()
    guard let pixels = ScrollStreamGeometry.pixels(display: display, region: region) else {
      throw DesktopCaptureFailure.failed("选区已失效")
    }
    config.sourceRect = CGRect(x: pixels.minX / display.scale, y: pixels.minY / display.scale,
      width: pixels.width / display.scale, height: pixels.height / display.scale)
    config.width = Int(pixels.width)
    config.height = Int(pixels.height)
    guard config.width > 0, config.height > 0,
      config.width <= 16_000_000 / config.height else { throw DesktopCaptureFailure.tooLarge }
    config.minimumFrameInterval = CMTime(value: 1, timescale: 20)
    config.queueDepth = 3
    config.showsCursor = false
    config.capturesAudio = false
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    let lease = ScrollNativeSessionLease(try Self.sessionLimiter.acquire())
    lifetime.attachNativeSession(lease)
    let boxed = ScrollNativeStreamBox(stream: stream, lease: lease)
    self.stream = boxed
    try await ScrollNativeStreamBox.start(boxed, lifetime: lifetime, limiter: Self.operationLimiter)
    try Task.checkCancellation()
  }
  @MainActor
  func stop() async {
    continuation.finish()
    let firstStop = lifetime.requestStop()
    let stream = stream
    self.stream = nil
    // The delegate may already have closed the gate. Still drop our owner
    // reference; do not retain a terminated stream/output through the session.
    guard firstStop else { return }
    if let stream {
      // Cancellation is already set on the capture task during Esc/finish.
      // Invoke cleanup directly; do not let that cancellation skip stopCapture.
      // There is no reason to hold the UI/session lock waiting for its callback.
      stream.stop()
    }
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    lifetime.nativeStreamStopped()
    continuation.finish(throwing: error)
  }
  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType) {
    guard lifetime.acceptsFrames, type == .screen, sampleBuffer.isValid,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let status = attachments.first?[.status] as? Int,
      status == SCFrameStatus.complete.rawValue,
      let buffer = sampleBuffer.imageBuffer else { return }
    autoreleasepool {
      let image = CIImage(cvPixelBuffer: buffer)
      if let cg = context.createCGImage(image, from: image.extent) {
        receivedFrames += 1
        if case .dropped = continuation.yield(cg) { droppedFrames += 1 }
        if receivedFrames == 1 || receivedFrames % 40 == 0 {
          Logger(subsystem: "local.screenpin.app", category: "ScrollCapture").info(
            "frames=\(self.receivedFrames) dropped=\(self.droppedFrames) size=\(cg.width)x\(cg.height)")
        }
      }
    }
  }
}
