import AppKit
import Foundation
import ImageIO

/// Shared upper bounds for untrusted images and editable project documents.
/// These limits deliberately live at the import boundary so malformed files fail
/// before bitmap decoding or annotation rendering can consume excessive resources.
enum ImportedContentLimits {
  static let maximumFileBytes: Int64 = 256 * 1_024 * 1_024
  static let maximumManifestBytes: Int64 = 2 * 1_024 * 1_024
  static let maximumPixelDimension: Int64 = 100_000
  static let maximumPixelCount: Int64 = 100_000_000
  static let maximumMarks = 2_000
  static let maximumPointsPerMark = 20_000
  static let maximumTotalPoints = 100_000
  static let maximumTextCharacters = 100_000
  static let maximumGeometryMagnitude = 1_000_000.0

  static func acceptsImage(data: Data) -> Bool {
    guard Int64(data.count) <= maximumFileBytes,
      let source = CGImageSourceCreateWithData(data as CFData, nil)
    else { return false }
    return accepts(source: source)
  }

  static func acceptsImage(at url: URL) -> Bool {
    guard acceptsRegularFile(at: url, maximumBytes: maximumFileBytes),
      let source = CGImageSourceCreateWithURL(url as CFURL, nil)
    else { return false }
    return accepts(source: source)
  }

  static func acceptsImage(_ image: NSImage) -> Bool {
    guard finitePositive(image.size.width), finitePositive(image.size.height),
      image.size.width <= Double(maximumPixelDimension),
      image.size.height <= Double(maximumPixelDimension),
      image.size.width * image.size.height <= Double(maximumPixelCount)
    else { return false }
    let bitmapReps = image.representations.compactMap { $0 as? NSBitmapImageRep }
    return bitmapReps.isEmpty || bitmapReps.allSatisfy {
      accepts(width: Int64($0.pixelsWide), height: Int64($0.pixelsHigh))
    }
  }

  static func acceptsManifest(_ manifest: ScreenPinProjectManifest) -> Bool {
    guard manifest.version > 0, manifest.version <= ScreenPinProjectManifest.currentVersion,
      finitePositive(manifest.canvasWidth), finitePositive(manifest.canvasHeight),
      manifest.canvasWidth <= maximumGeometryMagnitude,
      manifest.canvasHeight <= maximumGeometryMagnitude,
      manifest.marks.count <= maximumMarks,
      accepts(rect: manifest.selection, canvasWidth: manifest.canvasWidth,
        canvasHeight: manifest.canvasHeight)
    else { return false }
    var totalPoints = 0
    for mark in manifest.marks {
      guard mark.points.count <= maximumPointsPerMark else { return false }
      totalPoints += mark.points.count
      guard totalPoints <= maximumTotalPoints,
        mark.text.count <= maximumTextCharacters,
        accepts(point: mark.a), accepts(point: mark.b),
        mark.points.allSatisfy(accepts(point:)),
        accepts(color: mark.color),
        finite(mark.lineWidth), mark.lineWidth >= 0, mark.lineWidth <= 1_000,
        finite(mark.fontSize), mark.fontSize >= 1, mark.fontSize <= 2_000,
        finite(mark.cornerRadius), mark.cornerRadius >= 0,
        mark.cornerRadius <= maximumGeometryMagnitude
      else { return false }
    }
    return true
  }

  static func acceptsRegularFile(at url: URL, maximumBytes: Int64) -> Bool {
    guard let values = try? url.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ]), values.isRegularFile == true, values.isSymbolicLink != true,
      let size = values.fileSize, size >= 0, Int64(size) <= maximumBytes
    else { return false }
    return true
  }

  private static func accepts(source: CGImageSource) -> Bool {
    guard CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
        as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.int64Value,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.int64Value
    else { return false }
    return accepts(width: width, height: height)
  }

  private static func accepts(width: Int64, height: Int64) -> Bool {
    guard width > 0, height > 0, width <= maximumPixelDimension,
      height <= maximumPixelDimension
    else { return false }
    return width <= maximumPixelCount / height
  }

  private static func accepts(point: PointSnapshot) -> Bool {
    finite(point.x) && finite(point.y)
      && abs(point.x) <= maximumGeometryMagnitude && abs(point.y) <= maximumGeometryMagnitude
  }

  private static func accepts(rect: RectSnapshot, canvasWidth: Double,
    canvasHeight: Double) -> Bool {
    guard finite(rect.x), finite(rect.y), finite(rect.width), finite(rect.height),
      rect.x >= 0, rect.y >= 0, rect.width >= 0, rect.height >= 0,
      rect.x <= canvasWidth, rect.y <= canvasHeight,
      rect.width <= canvasWidth - rect.x, rect.height <= canvasHeight - rect.y
    else { return false }
    return true
  }

  private static func accepts(color: ColorSnapshot) -> Bool {
    [color.red, color.green, color.blue, color.alpha].allSatisfy {
      finite($0) && (0...1).contains($0)
    }
  }

  private static func finite(_ value: Double) -> Bool { value.isFinite }
  private static func finitePositive(_ value: Double) -> Bool { value.isFinite && value > 0 }
}

/// A portable, recoverable edit document. The `.screenpin` package keeps the original
/// pixels separate from lightweight JSON, so reopening never bakes annotations twice.
struct ScreenPinProjectManifest: Codable, Sendable, Equatable {
  static let currentVersion = 1
  var version = currentVersion
  var createdAt = Date()
  var canvasWidth: Double
  var canvasHeight: Double
  var selection: RectSnapshot
  var marks: [MarkSnapshot]
}

struct PointSnapshot: Codable, Sendable, Equatable {
  var x: Double
  var y: Double
  init(_ point: CGPoint) { x = point.x; y = point.y }
  var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

struct RectSnapshot: Codable, Sendable, Equatable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double
  init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
  var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct ColorSnapshot: Codable, Sendable, Equatable {
  var red: Double
  var green: Double
  var blue: Double
  var alpha: Double
  @MainActor init(_ color: NSColor) {
    let rgb = color.usingColorSpace(.sRGB) ?? .systemRed
    red = rgb.redComponent; green = rgb.greenComponent
    blue = rgb.blueComponent; alpha = rgb.alphaComponent
  }
  @MainActor var color: NSColor {
    renderingColor
  }
  /// A new concrete color, independent of a window's appearance and safe to create
  /// within the bitmap-rendering worker that owns its drawing state.
  nonisolated var renderingColor: NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
  }
}

struct MarkSnapshot: Codable, Sendable, Equatable {
  var tool: Tool
  var a: PointSnapshot
  var b: PointSnapshot
  var text: String
  var color: ColorSnapshot
  var lineWidth: Double
  var fontSize: Double
  var dashed: Bool
  var doubleArrow: Bool
  var cornerRadius: Double
  var points: [PointSnapshot]

  @MainActor init(_ mark: Mark) {
    tool = mark.tool; a = PointSnapshot(mark.a); b = PointSnapshot(mark.b); text = mark.text
    color = ColorSnapshot(mark.style.color); lineWidth = mark.style.lineWidth
    fontSize = mark.style.fontSize; dashed = mark.style.dashed
    doubleArrow = mark.style.doubleArrow; cornerRadius = mark.style.cornerRadius
    points = mark.points.map(PointSnapshot.init)
  }

  @MainActor var mark: Mark {
    renderingMark
  }

  /// Rebuild the annotation on the current rendering thread. Only its numeric/string
  /// snapshot crosses actors; the live editor's NSColor and Mark never leave the UI.
  nonisolated var renderingMark: Mark {
    Mark(
      tool: tool, a: a.cgPoint, b: b.cgPoint, text: text,
      style: MarkStyle(
        color: color.renderingColor, lineWidth: lineWidth, fontSize: fontSize, dashed: dashed,
        doubleArrow: doubleArrow, cornerRadius: cornerRadius),
      points: points.map(\.cgPoint))
  }
}

struct ScreenPinProjectPackage: Sendable, Equatable {
  var manifest: ScreenPinProjectManifest
  var originalPNG: Data
}

enum ScreenPinProjectArchive {
  static let manifestName = "project.json"
  static let imageName = "original.png"

  static func write(_ package: ScreenPinProjectPackage, to url: URL) throws {
    let wrapper = FileWrapper(directoryWithFileWrappers: [
      manifestName: FileWrapper(regularFileWithContents: try JSONEncoder().encode(package.manifest)),
      imageName: FileWrapper(regularFileWithContents: package.originalPNG),
    ])
    try wrapper.write(to: url, options: .atomic, originalContentsURL: nil)
  }

  static func read(from url: URL) throws -> ScreenPinProjectPackage {
    let rootValues = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let manifestURL = url.appendingPathComponent(manifestName, isDirectory: false)
    let imageURL = url.appendingPathComponent(imageName, isDirectory: false)
    guard ImportedContentLimits.acceptsRegularFile(
      at: manifestURL, maximumBytes: ImportedContentLimits.maximumManifestBytes),
      ImportedContentLimits.acceptsImage(at: imageURL)
    else { throw CocoaError(.fileReadCorruptFile) }
    let manifestData = try Data(contentsOf: manifestURL, options: [.mappedIfSafe])
    let manifest = try JSONDecoder().decode(ScreenPinProjectManifest.self, from: manifestData)
    guard ImportedContentLimits.acceptsManifest(manifest) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let imageData = try Data(contentsOf: imageURL, options: [.mappedIfSafe])
    return ScreenPinProjectPackage(manifest: manifest, originalPNG: imageData)
  }
}
