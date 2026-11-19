import AppKit
import XCTest
@testable import ScreenPin

private actor ExportPreparationGate {
  var waiter: CheckedContinuation<Void, Never>?
  private(set) var calls = 0
  func wait() async {
    calls += 1
    await withCheckedContinuation { waiter = $0 }
  }
  func release() { waiter?.resume(); waiter = nil }
}

private actor ExportRetryPreparation {
  private var attempts = 0
  func prepare(to destination: URL) throws -> PreparedCaptureExport {
    attempts += 1
    if attempts == 1 { throw CocoaError(.fileWriteNoPermission) }
    return .png(try AgentDeliveryFile.stage(Data("retried image".utf8), for: destination))
  }
}

final class CaptureExportSessionTests: XCTestCase {
  private func root() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("SnapinExportSession-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return url
  }
  @MainActor private func document() throws -> CaptureExportDocument {
    .png(try XCTUnwrap(DemoCapture.image(size: CGSize(width: 32, height: 24), scale: 1)))
  }
  @MainActor private func waitFor(_ condition: @escaping @MainActor () async -> Bool) async throws {
    for _ in 0..<500 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("Export session did not settle")
  }

  @MainActor func testCancelledDialogKeepsEditorAndDoesNotPrepareOrReportFailure() async throws {
    var completed = 0, failures = 0, activities: [Bool] = []
    let session = CaptureExportSession(choose: { _ in nil }, prepare: { _, _ in
      XCTFail("Cancelled save must not encode or stage")
      throw CancellationError()
    })
    session.onActivityChanged = { activities.append($0) }
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    try await waitFor { !session.isPending }
    XCTAssertEqual(completed, 0)
    XCTAssertEqual(failures, 0)
    XCTAssertEqual(activities, [true, false])
  }

  @MainActor func testCancellationDuringActivityCallbackDoesNotPresentDialog() async throws {
    var choices = 0, completed = 0, failures = 0
    let session = CaptureExportSession(choose: { _ in choices += 1; return nil })
    session.onActivityChanged = { active in if active { session.cancel() } }
    defer { session.onActivityChanged = { _ in } }
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    for _ in 0..<5 { await Task.yield() }
    XCTAssertFalse(session.isPending)
    XCTAssertEqual(choices, 0, "An already closed capture must not show a save dialog")
    XCTAssertEqual(completed, 0)
    XCTAssertEqual(failures, 0)
  }

  @MainActor func testCancellationBeforeScheduledTaskDoesNotInvokeDestinationChooser() async throws {
    var choices = 0
    let session = CaptureExportSession(choose: { _ in choices += 1; return nil })
    session.begin(try document(), completed: { XCTFail("Cancelled export cannot complete") }, failed: {})
    session.cancel()
    for _ in 0..<5 { await Task.yield() }
    XCTAssertEqual(choices, 0)
    XCTAssertFalse(session.isPending)
  }

  @MainActor func testSynchronousRetryFromCancelledChooserStartsIndependentSaveTask() async throws {
    let document = try document()
    var choices = 0, retried = false
    var session: CaptureExportSession!
    session = CaptureExportSession(choose: { _ in
      choices += 1
      if choices == 1 { session.cancel() }
      return nil
    })
    session.onActivityChanged = { active in
      guard !active, choices == 1, !retried else { return }
      XCTAssertTrue(Task.isCancelled, "The retry is invoked on the just-cancelled chooser task")
      retried = true
      XCTAssertTrue(session.begin(document, completed: {}, failed: {}))
    }
    defer {
      session.onActivityChanged = { _ in }
      session.cancel()
      session = nil
    }
    session.begin(document, completed: {}, failed: {})
    try await waitFor { retried && !session.isPending }
    XCTAssertEqual(choices, 2, "A new explicit save must run independently of the cancelled caller")
    XCTAssertFalse(session.isPending)
  }

  @MainActor func testDuplicateSaveIsIgnoredAndSlowPreparationDoesNotBlockMainActor() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    let gate = ExportPreparationGate()
    let staged = try AgentDeliveryFile.stage(Data([1, 2, 3]), for: destination)
    var completed = 0, failures = 0
    let session = CaptureExportSession(choose: { _ in destination }, prepare: { _, _ in
      await gate.wait()
      return .png(staged)
    })
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    try await waitFor { await gate.calls == 1 }
    for _ in 0..<10 {
      XCTAssertFalse(session.begin(try document(), completed: {}, failed: {}))
    }
    var heartbeat = false
    Task { @MainActor in heartbeat = true }
    try await waitFor { heartbeat }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    await gate.release()
    try await waitFor { completed == 1 }
    XCTAssertFalse(session.isPending)
    XCTAssertEqual(failures, 0)
    XCTAssertEqual(try Data(contentsOf: destination), Data([1, 2, 3]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
  }

  @MainActor func testEscapeOrClosedOwnerDiscardsLateStagingWithoutPublishing() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    try Data("previous".utf8).write(to: destination)
    let gate = ExportPreparationGate()
    let staged = try AgentDeliveryFile.stage(Data("new".utf8), for: destination)
    var completed = 0, failures = 0
    let session = CaptureExportSession(choose: { _ in destination }, prepare: { _, _ in
      // Simulate a native writer that has already started and ignores cancellation.
      await gate.wait()
      return .png(staged)
    })
    session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 })
    try await waitFor { await gate.calls == 1 }
    session.cancel()
    await gate.release()
    try await waitFor { !FileManager.default.fileExists(atPath: staged.directory.path) }
    XCTAssertEqual(try Data(contentsOf: destination), Data("previous".utf8))
    XCTAssertEqual(completed, 0)
    XCTAssertEqual(failures, 0)
    XCTAssertFalse(session.isPending)
  }

  @MainActor func testFailureRestoresEditorAndCanBeRetried() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    var completed = 0, failures = 0
    let session = CaptureExportSession(choose: { _ in destination }, prepare: { _, _ in
      throw CocoaError(.fileWriteNoPermission)
    })
    var activities: [Bool] = []
    session.onActivityChanged = { activities.append($0) }
    session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 })
    try await waitFor { failures == 1 }
    XCTAssertFalse(session.isPending)
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    try await waitFor { failures == 2 }
    XCTAssertEqual(completed, 0)
    XCTAssertEqual(activities, [true, false, true, false])
  }

  @MainActor func testWriteFailureThenSuccessfulRetryPublishesExactlyOnce() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    let original = Data("previous image".utf8)
    try original.write(to: destination)
    let preparation = ExportRetryPreparation()
    let session = CaptureExportSession(choose: { _ in destination }, prepare: { _, url in
      try await preparation.prepare(to: url)
    })
    var completed = 0, failures = 0
    session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 })
    try await waitFor { failures == 1 }
    XCTAssertEqual(try Data(contentsOf: destination), original)
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    try await waitFor { completed == 1 }
    XCTAssertEqual(failures, 1)
    XCTAssertEqual(try Data(contentsOf: destination), Data("retried image".utf8))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["image.png"])
    XCTAssertFalse(session.isPending)
  }

  @MainActor func testCancelledSlowExportCannotOverwriteImmediateSuccessfulRetry() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    let gate = ExportPreparationGate()
    let stale = try AgentDeliveryFile.stage(Data("stale image".utf8), for: destination)
    let fresh = try AgentDeliveryFile.stage(Data("fresh image".utf8), for: destination)
    let session = CaptureExportSession(choose: { _ in destination }, prepare: { _, _ in
      if await gate.calls == 0 { await gate.wait(); return .png(stale) }
      return .png(fresh)
    })
    var completed = 0, failures = 0
    session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 })
    try await waitFor { await gate.calls == 1 }
    session.cancel()
    XCTAssertTrue(session.begin(try document(), completed: { completed += 1 }, failed: { failures += 1 }))
    try await waitFor { completed == 1 }
    await gate.release()
    try await waitFor { !FileManager.default.fileExists(atPath: stale.directory.path) }
    XCTAssertEqual(try Data(contentsOf: destination), Data("fresh image".utf8))
    XCTAssertEqual(completed, 1)
    XCTAssertEqual(failures, 0)
    XCTAssertFalse(session.isPending)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["image.png"])
  }

  @MainActor func testOverlayCancelledSavePreservesSelectionMarksAndCanSaveAgain() async throws {
    var choices = 0, dismissals = 0
    let session = CaptureExportSession(choose: { _ in choices += 1; return nil })
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 200, height: 140), scale: 1))
    let selection = CGRect(x: 10, y: 10, width: 100, height: 80)
    let view = Overlay(image: NSImage(cgImage: image, size: CGSize(width: 200, height: 140)),
      cg: image, mode: .capture, done: { dismissals += 1 }, initialSelection: selection,
      exportSession: session)
    view.marks = [Mark(tool: .rect, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 60, y: 60))]
    let marks = view.marks
    view.save()
    try await waitFor { choices == 1 && !session.isPending }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.sel, selection)
    XCTAssertEqual(view.marks, marks)
    XCTAssertEqual(dismissals, 0)
    view.saveProject()
    try await waitFor { choices == 2 && !session.isPending }
    XCTAssertFalse(view.closed)
    XCTAssertEqual(view.marks, marks)
    view.invalidateCapture()
  }

  @MainActor func testOverlayEscapeInvalidatesSaveAndBlocksDuplicateOrCopyWhileSaving() async throws {
    let root = try root()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("image.png")
    let gate = ExportPreparationGate()
    let staged = try AgentDeliveryFile.stage(Data([1, 2, 3]), for: destination)
    var choices = 0, copies = 0, dismissals = 0, completed = 0
    let session = CaptureExportSession(choose: { _ in choices += 1; return destination },
      prepare: { _, _ in await gate.wait(); return .png(staged) })
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 200, height: 140), scale: 1))
    let view = Overlay(image: NSImage(cgImage: image, size: CGSize(width: 200, height: 140)),
      cg: image, mode: .capture, done: { dismissals += 1 },
      initialSelection: CGRect(x: 10, y: 10, width: 100, height: 80),
      onImageCompleted: { _ in completed += 1 },
      commitCopy: { _ in copies += 1; return true }, exportSession: session)
    view.save()
    try await waitFor { await gate.calls == 1 }
    view.save(); view.saveProject(); view.copyImage(); view.pin()
    XCTAssertEqual(choices, 1)
    XCTAssertFalse(view.closed)
    view.cancelOperation(nil)
    await gate.release()
    try await waitFor { !FileManager.default.fileExists(atPath: staged.directory.path) }
    XCTAssertTrue(view.closed)
    XCTAssertEqual(dismissals, 1)
    XCTAssertEqual(completed, 0)
    XCTAssertEqual(copies, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
  }

  @MainActor func testHiddenCaptureSurfacesAreNotPresentedWhenSaveRestores() throws {
    let image = try XCTUnwrap(DemoCapture.image(size: CGSize(width: 200, height: 140), scale: 1))
    let controller = CaptureController()
    defer { controller.cancel() }
    controller.present(image, frame: CGRect(x: 0, y: 0, width: 200, height: 140),
      mode: .capture, candidates: [], initial: CGRect(x: 10, y: 10, width: 100, height: 80), show: false)
    let surface = try XCTUnwrap(controller.captureWindows.first)
    let view = try XCTUnwrap(surface.contentView as? Overlay)
    controller.setExportActivity(true, source: view)
    controller.setExportActivity(false, source: view)
    XCTAssertFalse(surface.isVisible)
    XCTAssertFalse(view.closed)
    XCTAssertNotNil(view.sel)
    controller.setExportActivity(true, source: view)
    controller.cancel()
    controller.setExportActivity(false, source: view)
    XCTAssertTrue(controller.captureWindows.isEmpty)
    XCTAssertFalse(surface.isVisible)
  }
}
