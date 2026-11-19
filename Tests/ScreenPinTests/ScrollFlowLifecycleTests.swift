import AppKit
import XCTest
@testable import ScreenPin

/// Exercises the actual flow with in-memory frames and hidden panels. These
/// tests neither record a display nor synthesize system sleep or input events.
final class ScrollFlowLifecycleTests: XCTestCase {
  @MainActor
  func testDisplayAndSleepEventsStopIdleCaptureAndPreserveExplicitPartialCompletion() async throws {
    _ = NSApplication.shared
    for (center, event) in lifecycleEvents {
      let stream = FakeScrollFlowStream()
      let cancellation = CaptureCancellation(usesSystemEvents: false)
      let flow = makeFlow(stream: stream, cancellation: cancellation)
      var completions: [(CGImage?, Bool)] = []
      flow.start(region: region, agentCompletion: { completions.append(($0, $1)) })
      await waitUntil { stream.starts == 1 }
      let first = try fixture(offset: 0)
      stream.send(first)
      await waitUntil { flow.ready }
      XCTAssertTrue(flow.isActive)
      XCTAssertTrue(cancellation.isActive)

      // No more frames arrive. The lifecycle notification must still stop the
      // native producer instead of waiting for the old every-30-frames poll.
      center.post(name: event, object: nil)
      await waitUntil { stream.stops == 1 }
      XCTAssertTrue(flow.isActive, "Trusted pixels remain available for an explicit finish")
      XCTAssertTrue(completions.isEmpty, "Display changes must not silently export or copy")
      stream.send(try fixture(offset: 120))
      flow.finish()
      await waitUntil { completions.count == 1 }
      XCTAssertEqual(completions.count, 1)
      let result = try XCTUnwrap(completions.first?.0)
      XCTAssertEqual(bytes(result), bytes(first), "Late frames must not change the retained image")
      XCTAssertEqual(completions.first?.1, true)
      XCTAssertFalse(flow.isActive)
      XCTAssertFalse(cancellation.isActive)
    }
  }

  @MainActor
  func testLifecycleChangeBeforeFirstFrameCancelsAndLateStartupCannotReopen() async throws {
    _ = NSApplication.shared
    let stream = FakeScrollFlowStream(suspendStartup: true)
    let cancellation = CaptureCancellation(usesSystemEvents: false)
    let flow = makeFlow(stream: stream, cancellation: cancellation)
    var completions: [(CGImage?, Bool)] = []
    flow.start(region: region, agentCompletion: { completions.append(($0, $1)) })
    await waitUntil { stream.starts == 1 }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    await waitUntil { !flow.isActive }
    XCTAssertEqual(completions.count, 1)
    XCTAssertNil(completions.first?.0)
    XCTAssertFalse(cancellation.isActive)

    stream.completeStartup()
    stream.send(try fixture(offset: 0))
    await waitUntil { stream.stops == 1 }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(10))
    XCTAssertEqual(stream.starts, 1, "Wake must not implicitly record another screen")
    XCTAssertEqual(completions.count, 1)
    XCTAssertFalse(flow.isActive)
  }

  @MainActor
  func testExplicitCaptureAfterLifecycleStopUsesNewSessionOnly() async throws {
    _ = NSApplication.shared
    let old = FakeScrollFlowStream(), fresh = FakeScrollFlowStream()
    var streams = [old, fresh]
    let cancellation = CaptureCancellation(usesSystemEvents: false)
    let flow = ScrollCaptureFlow(makeStream: { streams.removeFirst() },
      displays: { [self.display] }, hasPermission: { true },
      cancellation: cancellation, showsPreview: false)
    var results: [(CGImage?, Bool)] = []
    flow.start(region: region, agentCompletion: { results.append(($0, $1)) })
    await waitUntil { old.starts == 1 }
    old.send(try fixture(offset: 0))
    await waitUntil { flow.ready }
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    await waitUntil { old.stops == 1 }
    flow.finish()
    await waitUntil { results.count == 1 }

    flow.start(region: region, agentCompletion: { results.append(($0, $1)) })
    await waitUntil { fresh.starts == 1 }
    old.send(try fixture(offset: 120))
    let next = try fixture(offset: 600)
    fresh.send(next)
    await waitUntil { flow.ready }
    flow.finish()
    await waitUntil { results.count == 2 }
    XCTAssertEqual(results.count, 2)
    XCTAssertEqual(results.first?.1, true)
    XCTAssertEqual(results.last?.1, false)
    XCTAssertEqual(bytes(try XCTUnwrap(results.last?.0)), bytes(next))
    XCTAssertFalse(flow.isActive)
    XCTAssertFalse(cancellation.isActive)
  }

  func testStreamCropOnNegativeAndAbovePrimaryMixedScaleScreensUsesReturnedPixelCoordinates() {
    for (frame, scale) in [
      (CGRect(x: -1920, y: -300, width: 1920, height: 1080), CGFloat(1)),
      (CGRect(x: 0, y: 982, width: 1512, height: 982), CGFloat(2)),
      (CGRect(x: -1512, y: 80, width: 1512, height: 982), CGFloat(2)),
    ] {
      let display = DisplayGeometry(id: 8, frame: frame, scale: scale)
      let region = CGRect(x: frame.minX + 20, y: frame.minY + 100, width: 300, height: 200)
      XCTAssertEqual(ScrollStreamGeometry.pixels(display: display, region: region),
        CGRect(x: 20 * scale, y: (frame.height - 300) * scale,
          width: 300 * scale, height: 200 * scale))
    }
  }

  @MainActor
  private func makeFlow(stream: FakeScrollFlowStream, cancellation: CaptureCancellation) -> ScrollCaptureFlow {
    ScrollCaptureFlow(makeStream: { stream }, displays: { [self.display] },
      hasPermission: { true }, cancellation: cancellation, showsPreview: false)
  }
  private var display: DisplayGeometry {
    DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1024, height: 768), scale: 1)
  }
  private var region: CGRect { CGRect(x: 100, y: 100, width: 240, height: 300) }
  private var lifecycleEvents: [(NotificationCenter, Notification.Name)] {
    [(.default, NSApplication.didChangeScreenParametersNotification),
      (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
      (NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification),
      (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)]
  }
  @MainActor
  private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<500 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(2))
    }
    XCTFail("Timed out waiting for flow transition", file: file, line: line)
  }
  private func fixture(offset: Int) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: 240, height: 300,
      bitsPerComponent: 8, bytesPerRow: 240 * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    for row in 0..<300 {
      context.setFillColor(CGColor(gray: CGFloat((row + offset) % 251) / 250, alpha: 1))
      context.fill(CGRect(x: 0, y: row, width: 240, height: 1))
    }
    return try XCTUnwrap(context.makeImage())
  }
  private func bytes(_ image: CGImage) -> Data {
    let context = CGContext(data: nil, width: image.width, height: image.height,
      bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: context.data!, count: image.width * image.height * 4)
  }
}

private final class FakeScrollFlowStream: ScrollCaptureStreaming, @unchecked Sendable {
  let frames: AsyncThrowingStream<CGImage, Error>
  private let continuation: AsyncThrowingStream<CGImage, Error>.Continuation
  private let suspendStartup: Bool
  @MainActor private var pendingStart: CheckedContinuation<Void, Never>?
  @MainActor private(set) var starts = 0
  @MainActor private(set) var stops = 0
  init(suspendStartup: Bool = false) {
    let pair = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(3))
    frames = pair.stream; continuation = pair.continuation; self.suspendStartup = suspendStartup
  }
  @MainActor func start(display: DisplayGeometry, region: CGRect, includeOwnApplication: Bool) async throws {
    starts += 1
    if suspendStartup { await withCheckedContinuation { pendingStart = $0 } }
  }
  @MainActor func stop() async { stops += 1; continuation.finish() }
  @MainActor func completeStartup() { pendingStart?.resume(); pendingStart = nil }
  func send(_ image: CGImage) { continuation.yield(image) }
}
