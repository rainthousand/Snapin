import AppKit
import ImageIO
import XCTest
@testable import ScreenPin

private actor CopyPreparationProbe {
  private var waiting: [CheckedContinuation<Data?, Never>] = []
  private(set) var calls = 0
  func prepare(_ image: CGImage) async -> Data? {
    calls += 1
    return await withCheckedContinuation { waiting.append($0) }
  }
  func resolve(_ data: Data?) { waiting.removeFirst().resume(returning: data) }
}

private actor CopyRenderingProbe {
  private var waiting: [CheckedContinuation<CGImage?, Never>] = []
  private(set) var calls = 0
  func render(_ snapshot: CaptureRenderSnapshot) async -> CGImage? {
    calls += 1
    return await withCheckedContinuation { waiting.append($0) }
  }
  func resolve(_ image: CGImage?) { waiting.removeFirst().resume(returning: image) }
}

@MainActor
private final class CopyEffects {
  var commits = 0
  var completedImages = 0
  var historyWrites = 0
  var selectionCommits = 0
  var dismissals = 0
  var failures = 0
  var commitSucceeds = true
}

final class AsyncImageCopyTests: XCTestCase {
  @MainActor
  private func overlay(_ probe: CopyPreparationProbe, _ effects: CopyEffects,
    rendering: CopyRenderingProbe? = nil, timeout: UInt64 = 8_000_000_000,
    performance: PerformanceLedger = .shared) throws -> Overlay {
    let size = CGSize(width: 200, height: 140)
    let image = try XCTUnwrap(DemoCapture.image(size: size, scale: 1))
    return Overlay(image: NSImage(cgImage: image, size: size), cg: image,
      mode: .capture, done: { effects.dismissals += 1 },
      initialSelection: CGRect(x: 10, y: 10, width: 80, height: 60),
      onSelectionCommitted: { _ in effects.selectionCommits += 1 },
      onImageCompleted: { _ in effects.completedImages += 1 },
      renderCopy: { snapshot in
        if let rendering { return await rendering.render(snapshot) }
        return try? await ImageDelivery.prepareValue { snapshot.render() }
      },
      prepareCopy: { await probe.prepare($0) },
      commitCopy: { _ in effects.commits += 1; return effects.commitSucceeds },
      recordCopy: { _ in effects.historyWrites += 1 },
      reportCopyFailure: { effects.failures += 1 },
      copyTimeoutNanoseconds: timeout, copyPerformance: performance)
  }

  @MainActor
  func testRenderingWaitDoesNotBlockUIAndEscapePreventsEncodingOrClipboardEffects() async throws {
    let rendering = CopyRenderingProbe(), probe = CopyPreparationProbe(), effects = CopyEffects()
    let ledger = PerformanceLedger()
    let view = try overlay(probe, effects, rendering: rendering, performance: ledger)
    view.copyImage()
    try await waitFor { await rendering.calls == 1 }
    for _ in 0..<10 { view.copyImage() }
    var heartbeat = false
    Task { @MainActor in heartbeat = true }
    try await waitFor { heartbeat }
    view.cancelOperation(nil)
    await rendering.resolve(view.cg)
    try await drainTasks()
    let renderCalls = await rendering.calls, encodeCalls = await probe.calls
    XCTAssertEqual(renderCalls, 1)
    XCTAssertEqual(encodeCalls, 0)
    XCTAssertEqual(effects.commits, 0)
    XCTAssertEqual(effects.dismissals, 1)
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.cancelled])
  }

  @MainActor
  func testHungRenderingTimesOutAndDiscardsLatePixelsBeforeEncoding() async throws {
    let rendering = CopyRenderingProbe(), probe = CopyPreparationProbe(), effects = CopyEffects()
    let ledger = PerformanceLedger()
    let view = try overlay(probe, effects, rendering: rendering, timeout: 80_000_000,
      performance: ledger)
    let selection = view.sel
    view.copyImage()
    try await waitFor { await rendering.calls == 1 }
    try await waitFor { effects.failures == 1 }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.sel, selection)
    await rendering.resolve(view.cg)
    try await drainTasks()
    let encodeCalls = await probe.calls
    XCTAssertEqual(encodeCalls, 0)
    XCTAssertEqual(effects.commits, 0)
    XCTAssertEqual(effects.historyWrites, 0)
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.timeout])
    XCTAssertEqual(ledger.snapshot().map(\.code), [.operationTimeout])
    // The timed-out generation no longer locks the editor.
    view.copyImage()
    try await waitFor { await rendering.calls == 2 }
    view.cancelOperation(nil)
    await rendering.resolve(nil)
  }

  @MainActor
  func testHungEncodingAllowsRetryAndCannotCommitOverNewCopy() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects(), ledger = PerformanceLedger()
    let view = try overlay(probe, effects, timeout: 120_000_000, performance: ledger)
    let selection = view.sel
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    try await waitFor { effects.failures == 1 }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.sel, selection)
    view.copyImage()
    try await waitFor { await probe.calls == 2 }
    await probe.resolve(Data([1])) // Old native work finishes after the retry started.
    try await drainTasks()
    XCTAssertEqual(effects.commits, 0)
    await probe.resolve(Data([2]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.historyWrites, 1)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.dismissals, 1)
    XCTAssertEqual(effects.failures, 1)
    XCTAssertEqual(ledger.snapshot().map(\.outcome), [.timeout, .success])
  }

  @MainActor
  func testRenderingFailureKeepsEditorAndAllowsRetryWithoutClipboardChanges() async throws {
    let rendering = CopyRenderingProbe(), probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects, rendering: rendering)
    view.copyImage()
    try await waitFor { await rendering.calls == 1 }
    await rendering.resolve(nil)
    try await waitFor { effects.failures == 1 }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(effects.commits, 0)
    view.copyImage()
    try await waitFor { await rendering.calls == 2 }
    await rendering.resolve(view.cg)
    try await waitFor { await probe.calls == 1 }
    await probe.resolve(Data([1]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
  }

  @MainActor
  func testCancellationReenteringClipboardCommitCannotPublishRemainingEffects() async throws {
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 100, height: 100), scale: 1))
    for commitSucceeded in [false, true] {
      let effects = CopyEffects(), ledger = PerformanceLedger()
      var view: Overlay!
      view = Overlay(image: NSImage(cgImage: image, size: CGSize(width: 100, height: 100)), cg: image,
        mode: .capture, done: { effects.dismissals += 1 },
        initialSelection: CGRect(x: 10, y: 10, width: 60, height: 60),
        onSelectionCommitted: { _ in effects.selectionCommits += 1 },
        onImageCompleted: { _ in effects.completedImages += 1 },
        prepareCopy: { _ in Data([1]) },
        commitCopy: { _ in
          effects.commits += 1
          view.cancelOperation(nil)
          return commitSucceeded
        }, recordCopy: { _ in effects.historyWrites += 1 },
        reportCopyFailure: { effects.failures += 1 }, copyPerformance: ledger)
      defer { view = nil }
      view.copyImage()
      try await waitFor { view.closed }
      try await drainTasks()
      XCTAssertEqual(effects.commits, 1)
      XCTAssertEqual(effects.dismissals, 1)
      XCTAssertEqual(effects.completedImages, 0)
      XCTAssertEqual(effects.historyWrites, 0)
      XCTAssertEqual(effects.selectionCommits, 0)
      XCTAssertEqual(effects.failures, 0)
      XCTAssertEqual(ledger.snapshot().map(\.outcome), [.cancelled])
    }
  }

  @MainActor
  func testRealAnnotatedCopyPublishesOneLosslessImageAndClosesOnce() async throws {
    let board = NSPasteboard(name: .init("SnapinAnnotatedCopy.\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let size = CGSize(width: 768, height: 512)
    let image = try XCTUnwrap(DemoCapture.image(size: size, scale: 2))
    let effects = CopyEffects()
    let view = Overlay(image: NSImage(cgImage: image, size: size), cg: image,
      mode: .capture, done: { effects.dismissals += 1 },
      initialSelection: CGRect(x: 20, y: 20, width: 700, height: 460),
      onSelectionCommitted: { _ in effects.selectionCommits += 1 },
      onImageCompleted: { _ in effects.completedImages += 1 },
      commitCopy: { ImageClipboard.commitPreparedTIFF($0, to: board) },
      recordCopy: { _ in effects.historyWrites += 1 },
      reportCopyFailure: { effects.failures += 1 })
    view.marks = [
      Mark(tool: .rect, a: CGPoint(x: 40, y: 40), b: CGPoint(x: 240, y: 180)),
      Mark(tool: .blur, a: CGPoint(x: 260, y: 40), b: CGPoint(x: 380, y: 180)),
      Mark(tool: .text, a: CGPoint(x: 40, y: 220), b: .zero, text: "Snapin 921878"),
    ]
    let expected = try XCTUnwrap(view.rendered())
    let before = board.changeCount
    view.copyImage()
    view.copy(nil) // Menu/responder copy and toolbar copy share the same generation.
    try await waitFor { view.closed }
    let data = try XCTUnwrap(board.data(forType: .tiff))
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let copied = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    func pixels(_ image: CGImage) throws -> Data {
      let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: image.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return Data(bytes: try XCTUnwrap(context.data), count: context.bytesPerRow * context.height)
    }
    XCTAssertEqual(copied.width, expected.width)
    XCTAssertEqual(copied.height, expected.height)
    XCTAssertEqual(try pixels(copied), try pixels(expected))
    XCTAssertEqual(board.changeCount, before + 1)
    XCTAssertEqual(board.pasteboardItems?.count, 1)
    XCTAssertEqual(effects.dismissals, 1)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.historyWrites, 1)
    XCTAssertEqual(effects.selectionCommits, 1)
    XCTAssertEqual(effects.failures, 0)
  }

  @MainActor
  private func waitFor(_ condition: @escaping @MainActor () async -> Bool) async throws {
    for _ in 0..<500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("Copy pipeline did not settle")
  }

  @MainActor
  private func drainTasks() async throws {
    // A probe deliberately ignores cancellation, like a native encoder already in flight.
    for _ in 0..<10 { try await Task.sleep(for: .milliseconds(1)) }
  }

  @MainActor
  func testRepeatedCopyWhilePreparingCommitsExactlyOnceWithoutBlockingMainActor() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects)
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    for _ in 0..<10 { view.copyImage() }
    var heartbeat = false
    Task { @MainActor in heartbeat = true }
    try await waitFor { heartbeat }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(effects.commits, 0)
    await probe.resolve(Data([1]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.historyWrites, 1)
    XCTAssertEqual(effects.selectionCommits, 1)
    XCTAssertEqual(effects.dismissals, 1)
    XCTAssertEqual(effects.failures, 0)
    let calls = await probe.calls
    XCTAssertEqual(calls, 1)
  }

  @MainActor
  func testEscapeAndControllerCancellationDiscardLatePreparedData() async throws {
    for controllerCancellation in [false, true] {
      let probe = CopyPreparationProbe(), effects = CopyEffects()
      let view = try overlay(probe, effects)
      view.copyImage()
      try await waitFor { await probe.calls == 1 }
      if controllerCancellation { view.invalidateCapture() }
      else { view.cancelOperation(nil) }
      await probe.resolve(Data([1]))
      try await drainTasks()
      XCTAssertTrue(view.closed)
      XCTAssertEqual(effects.commits, 0)
      XCTAssertEqual(effects.completedImages, 0)
      XCTAssertEqual(effects.historyWrites, 0)
      XCTAssertEqual(effects.selectionCommits, 0)
      XCTAssertEqual(effects.failures, 0)
      XCTAssertEqual(effects.dismissals, controllerCancellation ? 0 : 1)
    }
  }

  @MainActor
  func testSwitchingSelectionOnAnotherDisplayInvalidatesCopyGeneration() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects)
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    view.resetSelectionForPeer()
    view.sel = CGRect(x: 15, y: 15, width: 70, height: 50)
    view.copyImage()
    try await waitFor { await probe.calls == 2 }
    await probe.resolve(Data([1]))
    try await drainTasks()
    XCTAssertFalse(view.closed)
    XCTAssertEqual(effects.commits, 0)
    await probe.resolve(Data([2]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.historyWrites, 1)
  }

  @MainActor
  func testPreparationFailurePreservesSelectionAndAllowsRetry() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects)
    let selection = view.sel
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    await probe.resolve(nil)
    try await waitFor { effects.failures == 1 }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.sel, selection)
    XCTAssertEqual(effects.commits, 0)
    XCTAssertEqual(effects.completedImages, 0)
    XCTAssertEqual(effects.historyWrites, 0)
    view.copyImage()
    try await waitFor { await probe.calls == 2 }
    await probe.resolve(Data([1]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.historyWrites, 1)
  }

  @MainActor
  func testCommitFailurePreservesSelectionAndDoesNotPublishCompletion() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    effects.commitSucceeds = false
    let view = try overlay(probe, effects)
    let selection = view.sel
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    await probe.resolve(Data([1]))
    try await waitFor { effects.failures == 1 }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.sel, selection)
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.completedImages, 0)
    XCTAssertEqual(effects.historyWrites, 0)
    XCTAssertEqual(effects.selectionCommits, 0)
    effects.commitSucceeds = true
    view.copyImage()
    try await waitFor { await probe.calls == 2 }
    await probe.resolve(Data([1]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 2)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.historyWrites, 1)
  }

  @MainActor
  func testPreparedTIFFIsLosslessAndCommitsOnePrivatePasteboardGeneration() async throws {
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 40, height: 30), scale: 2))
    let prepared = await ImageClipboard.prepareTIFF(image)
    let data = try XCTUnwrap(prepared)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
    let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    XCTAssertEqual(decoded.width, image.width)
    XCTAssertEqual(decoded.height, image.height)
    let pasteboard = NSPasteboard(name: .init("AsyncImageCopy.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.clearContents()
    pasteboard.setString("previous", forType: .string)
    let before = pasteboard.changeCount
    XCTAssertTrue(ImageClipboard.commitPreparedTIFF(data, to: pasteboard))
    XCTAssertEqual(pasteboard.changeCount, before + 1)
    XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    XCTAssertEqual(pasteboard.data(forType: .tiff), data)
    XCTAssertNil(pasteboard.string(forType: .string))
  }

  @MainActor
  func testAlreadyCancelledPreparationCannotProduceClipboardData() async throws {
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 40, height: 30), scale: 1))
    let task = Task { await ImageClipboard.prepareTIFF(image) }
    task.cancel()
    let prepared = await task.value
    XCTAssertNil(prepared)
  }

  @MainActor
  func testToolbarColorClickCancelsPreparedSnapshotWithoutCanvasMouseDown() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects)
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 60, y: 50))]
    view.selectAnnotation(at: CGPoint(x: 20, y: 35))
    func descendants(_ root: NSView) -> [NSView] {
      root.subviews + root.subviews.flatMap(descendants)
    }
    let blue = try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }
      .first { $0.identifier?.rawValue == "蓝" })
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    blue.performClick(nil)
    XCTAssertEqual(view.marks[0].style.color, .systemBlue)
    await probe.resolve(Data([1]))
    try await drainTasks()
    XCTAssertFalse(view.closed)
    XCTAssertEqual(effects.commits, 0)
    XCTAssertEqual(effects.completedImages, 0)
    XCTAssertEqual(effects.historyWrites, 0)
    view.copyImage()
    try await waitFor { await probe.calls == 2 }
    await probe.resolve(Data([2]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
  }

  @MainActor
  func testKeyboardAndDirectEditMutationsCancelOldSnapshotAndPermitFreshCopy() async throws {
    let mutations: [(String, (Overlay) -> Void)] = [
      ("keyboard nudge", { $0.nudge(keyCode: 124, fast: false, resize: false) }),
      ("keyboard resize", { $0.nudge(keyCode: 124, fast: false, resize: true) }),
      ("exact crop", { _ = $0.setExactSelectionSize(CGSize(width: 50, height: 40)) }),
      ("direct move", { $0.moveSelection(dx: 2, dy: 2) }),
      ("crop constraint", { $0.setSelectionAspectRatio(1) }),
      ("delete mark", { $0.deleteSelectedMark() }),
      ("style", { view in var style = MarkStyle(); style.lineWidth = 8; view.applySelectedStyle(style) }),
      ("picker keyboard tool", { view in
        if let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
          timestamp: 0, windowNumber: 0, context: nil, characters: "i",
          charactersIgnoringModifiers: "i", isARepeat: false, keyCode: 34) { view.keyDown(with: key) }
      }),
    ]
    for (name, mutate) in mutations {
      let probe = CopyPreparationProbe(), effects = CopyEffects()
      let view = try overlay(probe, effects)
      view.marks = [Mark(tool: .rect, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 60, y: 50))]
      view.selectAnnotation(at: CGPoint(x: 20, y: 35))
      view.copyImage()
      try await waitFor { await probe.calls == 1 }
      mutate(view)
      await probe.resolve(Data([1]))
      try await drainTasks()
      XCTAssertFalse(view.closed, name)
      XCTAssertEqual(effects.commits, 0, name)
      XCTAssertEqual(effects.completedImages, 0, name)
      XCTAssertEqual(effects.historyWrites, 0, name)
      view.copyImage()
      try await waitFor { await probe.calls == 2 }
      await probe.resolve(Data([2]))
      try await waitFor { view.closed }
      XCTAssertEqual(effects.commits, 1, name)
    }
  }

  @MainActor
  func testCopyCommitsActiveTextBeforeReservingAsyncGeneration() async throws {
    let probe = CopyPreparationProbe(), effects = CopyEffects()
    let view = try overlay(probe, effects)
    let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
      timestamp: 0, windowNumber: 0, context: nil, characters: "t",
      charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17))
    view.keyDown(with: key)
    let mouse = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
      location: CGPoint(x: 30, y: 30), modifierFlags: [], timestamp: 0,
      windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    view.mouseDown(with: mouse)
    let editor = try XCTUnwrap(view.subviews.compactMap { $0 as? InlineTextField }.first)
    editor.stringValue = "Visible text"
    view.copyImage()
    try await waitFor { await probe.calls == 1 }
    XCTAssertEqual(view.marks.last?.text, "Visible text")
    await probe.resolve(Data([1]))
    try await waitFor { view.closed }
    XCTAssertEqual(effects.commits, 1)
    XCTAssertEqual(effects.completedImages, 1)
    XCTAssertEqual(effects.historyWrites, 1)
  }
}
