import AppKit

/// Single in-memory human capture, independent of both clipboard ownership and history settings.
/// Only the selected region can be reopened. OCR selections never enter this cache.
@MainActor
final class RecentCapture {
  static let shared = RecentCapture()

  struct Entry {
    let id = UUID()
    let rendered: CGImage
    let original: CGImage
    let manifest: ScreenPinProjectManifest

    var size: CGSize { CGSize(width: manifest.canvasWidth, height: manifest.canvasHeight) }
  }

  private var entry: Entry?
  private let lifetime: Duration
  private let clock = ContinuousClock()
  private var deadline: ContinuousClock.Instant?
  private var expiry: Task<Void, Never>?

  init(lifetime: Duration = .seconds(600)) { self.lifetime = lifetime }

  var latest: Entry? {
    guard let deadline, clock.now < deadline else { clear(); return nil }
    return entry
  }

  func rememberFlat(_ image: CGImage) {
    remember(rendered: image, source: image, selection: CGRect(x: 0, y: 0, width: image.width,
      height: image.height), bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height),
      marks: [])
  }

  func remember(rendered: CGImage, source: CGImage, selection: CGRect, bounds: CGRect, marks: [Mark]) {
    let selected = selection.intersection(bounds)
    guard !selected.isEmpty, !selected.isNull else { return }
    var original = rendered
    var annotations = [MarkSnapshot]()
    // Preserve editable vectors without keeping pixels outside the selection accessible.
    // Explicit privacy covers are burned into recalled pixels; reopening cannot remove one.
    let visible = marks.filter { mark in
      if mark.tool == .spotlight { return true }  // The dimming extends beyond its hole.
      let stroke = [.text, .number].contains(mark.tool) ? 0 : max(1, mark.style.lineWidth)
      return selected.intersects(mark.boundingBox.insetBy(dx: -stroke, dy: -stroke))
    }
    let requiresFlattening = visible.contains { mark in
      mark.tool == .redact || (mark.tool == .text && !selected.contains(mark.boundingBox))
    }
    if !visible.isEmpty, !requiresFlattening,
      let pixels = SelectionGeometry.pixels(for: selected, in: bounds,
        imageSize: CGSize(width: source.width, height: source.height)),
      let crop = source.cropping(to: pixels) {
      original = crop
      annotations = visible.map { MarkSnapshot($0.translated(dx: -selected.minX, dy: -selected.minY)) }
    }
    let manifest = ScreenPinProjectManifest(canvasWidth: selected.width, canvasHeight: selected.height,
      selection: RectSnapshot(CGRect(origin: .zero, size: selected.size)), marks: annotations)
    entry = Entry(rendered: rendered, original: original, manifest: manifest)
    expiry?.cancel()
    let until = clock.now.advanced(by: lifetime)
    deadline = until
    expiry = Task { [weak self, clock] in
      do { try await clock.sleep(until: until) } catch { return }
      if self?.deadline == until { self?.clear() }
    }
  }

  func clear() {
    expiry?.cancel()
    expiry = nil
    deadline = nil
    entry = nil
  }
}
