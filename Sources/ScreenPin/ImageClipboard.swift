import AppKit
import OSLog

/// Writes exactly one concrete image item to the pasteboard. Passing `NSImage` directly asks
/// AppKit to publish several lazy representations; some clipboard managers record those provider
/// updates as duplicate clips. A single TIFF item remains lossless and is understood by standard
/// macOS paste targets while producing one pasteboard generation.
@MainActor
enum ImageClipboard {
  private static let log = Logger(subsystem: "local.screenpin.app", category: "ClipboardCommit")
  /// Encodes pixels only: no AppKit views, pasteboard access, history or notifications. The
  /// detached worker is explicitly cancelled with its caller and cannot commit a late result.
  nonisolated static func prepareTIFF(_ image: CGImage) async -> Data? {
    try? await ImageDelivery.prepare { try ImageWorkbenchProcessor.encodeClipboardImage(image) }
  }

  /// Exactly one concrete item and pasteboard generation; preparation has already finished.
  static func commitPreparedTIFF(_ data: Data, to pasteboard: NSPasteboard = .general) -> Bool {
    commitPreparedImage(data, type: .tiff, to: pasteboard)
  }

  static func commitPreparedPNG(_ data: Data, to pasteboard: NSPasteboard = .general) -> Bool {
    commitPreparedImage(data, type: .png, to: pasteboard)
  }

  private static func commitPreparedImage(_ data: Data, type: NSPasteboard.PasteboardType,
    to pasteboard: NSPasteboard) -> Bool {
    guard !data.isEmpty else { return false }
    let started = DispatchTime.now().uptimeNanoseconds
    log.info("Clipboard commit started")
    pasteboard.clearContents()
    let cleared = DispatchTime.now().uptimeNanoseconds
    log.info("Clipboard cleared milliseconds=\(Double(cleared - started) / 1_000_000)")
    let success = pasteboard.setData(data, forType: type)
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
    // Record metadata only; never inspect or log the previous clipboard, encoded bytes or types
    // advertised by other apps. This also separates OS pasteboard delays from image preparation.
    if !success || elapsed > 100 {
      log.notice("Clipboard commit finished success=\(success) milliseconds=\(elapsed)")
    } else {
      log.info("Clipboard commit finished success=\(success) milliseconds=\(elapsed)")
    }
    return success
  }

  static func write(_ image: CGImage, to pasteboard: NSPasteboard = .general) -> Bool {
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let success = writeImage(image, to: pasteboard)
    PerformanceLedger.shared.record(.copy, startedAt: startedAt, outcome: success ? .success : .failure,
      code: success ? nil : .copyFailed)
    return success
  }

  private static func writeImage(_ image: CGImage, to pasteboard: NSPasteboard) -> Bool {
    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .tiff, properties: [:]) else { return false }
    pasteboard.clearContents()
    return pasteboard.setData(data, forType: .tiff)
  }

  static func write(_ image: NSImage, to pasteboard: NSPasteboard = .general) -> Bool {
    let startedAt = DispatchTime.now().uptimeNanoseconds
    var success = false
    defer { PerformanceLedger.shared.record(.copy, startedAt: startedAt, outcome: success ? .success : .failure,
      code: success ? nil : .copyFailed) }
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
    success = writeImage(cg, to: pasteboard)
    return success
  }
}
