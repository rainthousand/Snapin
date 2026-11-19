import AppKit
import XCTest
@testable import ScreenPin

final class DisplayLifecycleTests: XCTestCase {
  func testPinRecoveryOnlyMovesCompletelyOffscreenWindows() {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let partial = CGRect(x: 1430, y: 20, width: 400, height: 200)
    XCTAssertEqual(PinGeometry.recoveredFrame(partial, screens: [screen]), partial)
    let disconnected = CGRect(x: 2000, y: 20, width: 400, height: 200)
    let recovered = PinGeometry.recoveredFrame(disconnected, screens: [screen])
    XCTAssertTrue(screen.contains(recovered))
    XCTAssertEqual(recovered.size, disconnected.size)
    XCTAssertEqual(PinGeometry.recoveredFrame(disconnected, screens: []), disconnected)
  }
  func testTopologyValidationIgnoresEnumerationOrderButNotGeometryChanges() throws {
    let first = DisplayGeometry(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    let second = DisplayGeometry(id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), scale: 1)
    XCTAssertNoThrow(try DesktopGeometry.validateUnchanged([first, second], [second, first]))
    XCTAssertThrowsError(try DesktopGeometry.validateUnchanged([first, second], [first]))
    XCTAssertThrowsError(try DesktopGeometry.validateUnchanged([first], [
      DisplayGeometry(id: 1, frame: first.frame, scale: 1)]))
    XCTAssertThrowsError(try DesktopGeometry.validateUnchanged([first], [
      DisplayGeometry(id: 1, frame: first.frame.offsetBy(dx: 50, dy: 0), scale: 2)]))
  }

  @MainActor
  func testSleepCancelsOCRAndLateResultCannotCopyOrRestartOnWake() async throws {
    let engine = FakeOCR()
    let coordinator = OCRCoordinator(service: engine)
    var results: [String] = []
    coordinator.onSuccess = { results.append($0) }
    coordinator.start(try fixtureImage())
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
    for _ in 0..<100 where coordinator.state == .recognizing {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertEqual(coordinator.state, .cancelled)
    XCTAssertTrue(engine.tokens[0].wasCancelled)
    engine.callbacks[0](.success("stale"))
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(20))
    XCTAssertEqual(coordinator.state, .cancelled)
    XCTAssertEqual(engine.tokens.count, 1)
    XCTAssertTrue(results.isEmpty)
  }

  @MainActor
  func testSleepingClearsCaptureSurfacesAndWakeDoesNotReopenThem() async throws {
    _ = NSApplication.shared
    let controller = CaptureController()
    let image = try fixtureImage()
    controller.present(image, frame: CGRect(x: 0, y: 0, width: 450, height: 120),
      mode: .capture, candidates: [], show: false)
    XCTAssertEqual(controller.captureWindows.count, 1)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    for _ in 0..<100 where !controller.captureWindows.isEmpty {
      try await Task.sleep(for: .milliseconds(1))
    }
    XCTAssertTrue(controller.captureWindows.isEmpty)
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try await Task.sleep(for: .milliseconds(20))
    XCTAssertTrue(controller.captureWindows.isEmpty)
    XCTAssertFalse(controller.hasCaptureTask)
  }
}
