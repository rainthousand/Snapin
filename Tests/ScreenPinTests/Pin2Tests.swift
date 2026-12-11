import AppKit
import XCTest

@testable import ScreenPin

final class Pin2Tests: XCTestCase {
  @MainActor
  func testArrowKeysMoveSelectedPinsByOneOrTenPoints() throws {
    _ = NSApplication.shared
    let image = NSImage(size: CGSize(width: 80, height: 60))
    Pin.show(image, size: image.size, origin: CGPoint(x: 120, y: 120))
    let panel = try XCTUnwrap(NSApplication.shared.windows.first {
      ($0.contentView as? PinView)?.image === image
    } as? PinPanel)
    defer { panel.close() }
    let view = try XCTUnwrap(panel.contentView as? PinView)
    let start = panel.frame.origin
    view.keyDown(with: try key(code: 124))
    XCTAssertEqual(panel.frame.minX, start.x + 1, accuracy: 0.01)
    view.keyDown(with: try key(code: 126, flags: .shift))
    XCTAssertEqual(panel.frame.minY, start.y + 10, accuracy: 0.01)
  }

  @MainActor
  func testRotationSwapsPinDimensionsAndFlipKeepsDimensions() throws {
    _ = NSApplication.shared
    let context = try XCTUnwrap(CGContext(data: nil, width: 90, height: 40,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let cg = try XCTUnwrap(context.makeImage())
    let view = PinView(image: NSImage(cgImage: cg, size: CGSize(width: 90, height: 40)))
    let panel = PinPanel(contentRect: view.bounds, styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.contentView = view
    view.rotateRight()
    XCTAssertEqual(panel.frame.size.width, 40, accuracy: 0.01)
    XCTAssertEqual(panel.frame.size.height, 90, accuracy: 0.01)
    view.flipHorizontal()
    XCTAssertEqual(panel.frame.size.width, 40, accuracy: 0.01)
    XCTAssertEqual(panel.frame.size.height, 90, accuracy: 0.01)
  }

  @MainActor
  func testCommandSelectionAndGroupingMovesPinsTogether() throws {
    _ = NSApplication.shared
    let a = NSImage(size: CGSize(width: 70, height: 50))
    let b = NSImage(size: CGSize(width: 70, height: 50))
    Pin.show(a, size: a.size, origin: CGPoint(x: 100, y: 100))
    Pin.show(b, size: b.size, origin: CGPoint(x: 240, y: 100))
    let panels = [a, b].compactMap { image in NSApplication.shared.windows.first {
      ($0.contentView as? PinView)?.image === image
    } as? PinPanel }
    defer { panels.forEach { $0.close() } }
    XCTAssertEqual(panels.count, 2)
    Pin.select(window: panels[0], extending: false)
    Pin.select(window: panels[1], extending: true)
    Pin.groupSelected(including: panels[0])
    let group = (panels[0].contentView as? PinView)?.groupID
    XCTAssertNotNil(group)
    XCTAssertEqual((panels[1].contentView as? PinView)?.groupID, group)
    let origins = panels.map(\.frame.origin)
    Pin.moveSelected(or: panels[0], by: CGPoint(x: 10, y: -4))
    XCTAssertEqual(panels[0].frame.minX, origins[0].x + 10, accuracy: 0.01)
    XCTAssertEqual(panels[1].frame.minY, origins[1].y - 4, accuracy: 0.01)
  }

  @MainActor
  func testTextAndColorDropImport() {
    let colorBoard = NSPasteboard(name: .init("Pin2Color.\(UUID())"))
    colorBoard.clearContents(); colorBoard.setString("#336699", forType: .string)
    let colorImages = PinImport.images(from: colorBoard)
    XCTAssertEqual(colorImages.count, 1)
    XCTAssertEqual(colorImages[0].size, CGSize(width: 240, height: 160))

    let textBoard = NSPasteboard(name: .init("Pin2Text.\(UUID())"))
    textBoard.clearContents(); textBoard.setString("A useful pinned note", forType: .string)
    XCTAssertEqual(PinImport.images(from: textBoard).count, 1)
  }

  @MainActor
  func testRecoveryIsOptInAndSaveDoesNotEncodeOnMainActor() throws {
    let suite = "Pin2Recovery.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recovery = PinRecovery(defaults: defaults, root: root)
    XCTAssertFalse(recovery.isEnabled)
    recovery.isEnabled = true
    let context = try XCTUnwrap(CGContext(data: nil, width: 1800, height: 1800,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let start = CFAbsoluteTimeGetCurrent()
    recovery.save([.init(id: UUID(), image: image, logicalSize: CGSize(width: 900, height: 900),
      frame: CGRect(x: 1, y: 2, width: 300, height: 200),
      alpha: 0.8, floating: true, allSpaces: true, groupID: nil)])
    XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - start, 0.08,
      "PNG encoding and disk I/O must not run on the main actor")
  }

  @MainActor
  func testRapidDisableEnableKeepsNewestRecoveryAndFinalDisableRemovesIt() async throws {
    let suite = "Pin2RecoveryOrdering.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recovery = PinRecovery(defaults: defaults, root: root)
    let input = try recoveryInput()
    for _ in 0..<20 {
      recovery.isEnabled = false
      recovery.removeAll()
      recovery.isEnabled = true
      recovery.save([input])
    }
    let saved = expectation(description: "last enable is preserved")
    recovery.restore { records in
      XCTAssertEqual(records.count, 1)
      XCTAssertEqual(records.first?.frame, input.frame)
      saved.fulfill()
    }
    await fulfillment(of: [saved], timeout: 5)
    XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("pins.json").path))
    recovery.save([input])
    recovery.isEnabled = false
    recovery.removeAll()
    let removed = expectation(description: "last disable wins")
    recovery.restore { records in
      XCTAssertTrue(records.isEmpty)
      removed.fulfill()
    }
    await fulfillment(of: [removed], timeout: 5)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
  }

  @MainActor
  func testRetinaRecoveryKeepsFiveTimesZoomAndLegacyRecordsKeepTheirPixelBaseline() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try recoveryInput()
    let input = PinRecovery.Input(id: original.id, image: original.image,
      logicalSize: CGSize(width: 4, height: 4), frame: CGRect(x: 20, y: 30, width: 20, height: 20),
      alpha: 1, floating: true, allSpaces: true, groupID: nil)
    let recovery = PinRecovery(root: root)
    PinRecovery.write([input], to: root)

    let saved = await withCheckedContinuation { continuation in
      recovery.restore { continuation.resume(returning: $0) }
    }
    let pin = try XCTUnwrap(saved.first)
    XCTAssertEqual(pin.frame, input.frame)
    XCTAssertEqual(pin.image.size, input.logicalSize)
    XCTAssertEqual(pin.frame.width / pin.image.size.width, 5)
    XCTAssertEqual(pin.image.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width, 8)

    let manifest = root.appendingPathComponent("pins.json")
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [[String: Any]])
    legacy[0].removeValue(forKey: "logicalSize")
    try JSONSerialization.data(withJSONObject: legacy).write(to: manifest, options: .atomic)
    let restored = await withCheckedContinuation { continuation in
      recovery.restore { continuation.resume(returning: $0) }
    }
    let legacyPin = try XCTUnwrap(restored.first)
    XCTAssertEqual(legacyPin.frame, input.frame)
    XCTAssertEqual(legacyPin.image.size, CGSize(width: 8, height: 8))
  }

  @MainActor
  func testRecoveryCreatesPrivateDirectoryAndFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = try recoveryInput()

    PinRecovery.write([input], to: root)

    XCTAssertEqual(try permissions(of: root), 0o700)
    XCTAssertEqual(try permissions(of: root.appendingPathComponent("\(input.id.uuidString).png")), 0o600)
    XCTAssertEqual(try permissions(of: root.appendingPathComponent("pins.json")), 0o600)
  }

  @MainActor
  func testRecoveryReappliesPrivatePermissionsAfterAtomicOverwrite() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = try recoveryInput()
    PinRecovery.write([input], to: root)
    let imageURL = root.appendingPathComponent("\(input.id.uuidString).png")
    let manifestURL = root.appendingPathComponent("pins.json")
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o777)],
      ofItemAtPath: root.path)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o666)],
      ofItemAtPath: imageURL.path)
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o666)],
      ofItemAtPath: manifestURL.path)

    PinRecovery.write([input], to: root)

    XCTAssertEqual(try permissions(of: root), 0o700)
    XCTAssertEqual(try permissions(of: imageURL), 0o600)
    XCTAssertEqual(try permissions(of: manifestURL), 0o600)
  }

  private func recoveryInput() throws -> PinRecovery.Input {
    let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    return PinRecovery.Input(id: UUID(), image: try XCTUnwrap(context.makeImage()),
      logicalSize: CGSize(width: 8, height: 8),
      frame: CGRect(x: 1, y: 2, width: 8, height: 8), alpha: 0.8,
      floating: true, allSpaces: true, groupID: nil)
  }

  private func permissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
  }

  private func key(code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
      timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
      isARepeat: false, keyCode: code))
  }
}
