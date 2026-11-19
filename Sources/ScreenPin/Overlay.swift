import AppKit
import OSLog
import UniformTypeIdentifiers

@MainActor
final class Overlay: NSView, NSTextFieldDelegate {
  let image: NSImage
  let cg: CGImage
  let mode: Mode
  let done: () -> Void
  private let recognize: (CGImage) -> Void
  private let usesDefaultRecognizer: Bool
  private let windowCandidates: [CGRect]
  private let onSelectionCommitted: (CGRect) -> Void
  private let onScrollCapture: (CGRect) -> Void
  private let onImageCompleted: (CGImage) -> Void
  private var selectionAspectRatio: CGFloat?
  private var exactPixelSize: CGSize?
  private(set) var hoveredWindow: CGRect?
  private var clickCandidate: CGRect?
  private var panelLookup: ((CGPoint, CGRect) -> CGRect?)?
  private var panelIndexTask: Task<Void, Never>?
  private let detectsPanels: Bool
  private(set) var closed = false
  var sel: CGRect? {
    didSet {
      // Undo or right-click can restore hover without generating another mouseMoved event.
      if (sel == nil) != (oldValue == nil) { refreshHover() }
    }
  }
  var marks: [Mark] = []
  private struct EditState: Equatable {
    var selection: CGRect?
    var marks: [Mark]
  }
  private var undoStates: [EditState] = []
  private var redoStates: [EditState] = []
  private var undoHistoryWasTruncated = false
  private static let historyLimit = 100
  private var dragBefore: EditState?
  private(set) var selectedMarks: Set<Int> = []
  // Existing single-mark edge/corner editing must never resize one member of a group.
  private(set) var selectedMark: Int? {
    get { selectedMarks.count == 1 ? selectedMarks.first : nil }
    set { selectedMarks = newValue.map { [$0] } ?? [] }
  }
  private var copiedAnnotationStyle: MarkStyle?
  private var style = MarkStyle()
  private var tool = Tool.none
  private var isContinuousShapeTool: Bool {
    [.rect, .roundedRect, .ellipse, .spotlight].contains(tool)
  }
  private var isContinuousLineTool: Bool { [.line, .arrow].contains(tool) }
  private var usesAnnotationCursor: Bool { isContinuousShapeTool || isContinuousLineTool }
  private var isColorPicking = false
  private var draft: Mark?
  private var textEditor: NSTextField?
  private var editingTextIndex: Int?
  private weak var externalToolbarHost: NSView?
  private let bar = ChromeStackView()
  private var toolbarButtons: [NSButton] = []
  private let styleBar = ChromeStackView()
  private let sensitiveButton = NSButton()
  private let sensitiveStatus = NSTextField(labelWithString: "")
  private var scanTask: Task<Void, Never>?
  private var scanDeadline: Task<Void, Never>?
  private var scanID: UUID?
  private var reviewBoxes: [CGRect] = []
  private var widthPicker = NSPopUpButton()
  private var fontPicker = NSPopUpButton()
  private let dashToggle = NSButton(checkboxWithTitle: "虚线", target: nil, action: nil)
  private let doubleArrowToggle = NSButton(checkboxWithTitle: "双向", target: nil, action: nil)
  private let widthLabel = NSTextField(labelWithString: "线宽")
  private let fontLabel = NSTextField(labelWithString: "字号")
  private var editorBuilt = false
  private var isCompleting = false
  private var copyTask: Task<Void, Never>?
  private var copyTimeoutTask: Task<Void, Never>?
  private var copyGeneration = UUID()
  private var copyStartedAt: UInt64?
  private enum CopyStage: String { case rendering, encoding, committing, completing }
  private var copyStage = CopyStage.rendering
  private var copyStageStartedAt: UInt64 = 0
  private static let copyLog = Logger(subsystem: "local.screenpin.app", category: "CopyPipeline")
  private let copyTimeoutNanoseconds: UInt64
  private let copyPerformance: PerformanceLedger
  private let renderCopy: @Sendable (CaptureRenderSnapshot) async -> CGImage?
  private let prepareCopy: @Sendable (CGImage) async -> Data?
  private let commitCopy: (Data) -> Bool
  private let recordCopy: (CGImage) -> Void
  private let reportCopyFailure: (() -> Void)?
  private let exportSession: CaptureExportSession
  private weak var exportHiddenWindow: NSWindow?
  private var drag: Drag?
  private(set) var pointer: CGPoint?
  var onPointerMoved: ((CGPoint) -> Void)?
  var onSelectionStarted: (() -> Void)?
  var shouldTakeKeyboardFocus: (() -> Bool)?
  var onSelectionMoving: ((CGPoint, CGPoint, CGRect) -> Bool)?
  var onSelectionMoveEnded: (() -> Bool)?
  var onExportActivityChanged: ((Bool) -> Void)?
  var isMagnifierVisible: Bool {
    pointer != nil && (sel == nil || drag != nil || isColorPicking) && !closed
  }
  private var tracking: NSTrackingArea?
  private var shapeCursorTracking: NSTrackingArea?
  private lazy var risingCursor = diagonalCursor(rising: true)
  private lazy var fallingCursor = diagonalCursor(rising: false)
  private enum Drag {
    case selecting(SelectionDragGesture)
    case moving(CGPoint, CGRect)
    case resizing(CGPoint, CGPoint)
    case edge(CGRect, Int, CGPoint)
    case drawing(CGPoint)
    case annotation(CGPoint, Int, Mark)
    case annotations(CGPoint, [Int: Mark])
    case annotationResize(CGPoint, Int, Mark)
    case annotationEdge(Int, Int, CGPoint, Mark)
    case annotationEndpoint(Int, Bool, CGPoint, Mark)
  }

  init(
    image: NSImage, cg: CGImage, mode: Mode, done: @escaping () -> Void,
    recognize: ((CGImage) -> Void)? = nil,
    windowCandidates: [CGRect] = [], initialSelection: CGRect? = nil, detectsPanels: Bool = false,
    externalToolbarHost: NSView? = nil,
    selectionAspectRatio: CGFloat? = nil, exactPixelSize: CGSize? = nil,
    onSelectionCommitted: @escaping (CGRect) -> Void = { _ in },
    onScrollCapture: @escaping (CGRect) -> Void = { _ in },
    onImageCompleted: @escaping (CGImage) -> Void = { _ in },
    renderCopy: @escaping @Sendable (CaptureRenderSnapshot) async -> CGImage? = { snapshot in
      try? await ImageDelivery.prepareValue { snapshot.render() }
    },
    prepareCopy: @escaping @Sendable (CGImage) async -> Data? = { await ImageClipboard.prepareTIFF($0) },
    commitCopy: @escaping (Data) -> Bool = { ImageClipboard.commitPreparedTIFF($0) },
    recordCopy: @escaping (CGImage) -> Void = { HistoryStore.shared.record(image: $0) },
    reportCopyFailure: (() -> Void)? = nil,
    exportSession: CaptureExportSession? = nil,
    copyTimeoutNanoseconds: UInt64 = 8_000_000_000,
    copyPerformance: PerformanceLedger = .shared
  ) {
    self.externalToolbarHost = externalToolbarHost
    self.image = image
    self.cg = cg
    self.mode = mode
    self.done = done
    self.usesDefaultRecognizer = recognize == nil
    self.recognize = recognize ?? { OCRFlow.shared.start($0) }
    self.windowCandidates = windowCandidates
    self.detectsPanels = detectsPanels
    self.selectionAspectRatio = selectionAspectRatio
    self.exactPixelSize = exactPixelSize
    self.onSelectionCommitted = onSelectionCommitted
    self.onScrollCapture = onScrollCapture
    self.onImageCompleted = onImageCompleted
    self.renderCopy = renderCopy
    self.copyTimeoutNanoseconds = copyTimeoutNanoseconds
    self.copyPerformance = copyPerformance
    self.prepareCopy = prepareCopy
    self.commitCopy = commitCopy
    self.recordCopy = recordCopy
    self.reportCopyFailure = reportCopyFailure
    self.exportSession = exportSession ?? CaptureExportSession()
    super.init(frame: NSRect(origin: .zero, size: image.size))
    self.exportSession.onActivityChanged = { [weak self] active in
      guard let self, !closed else { return }
      if let onExportActivityChanged {
        onExportActivityChanged(active)
      } else if active {
        // History/project editors do not have a multi-display capture controller.
        exportHiddenWindow = window?.isVisible == true ? window : nil
        exportHiddenWindow?.orderOut(nil)
      } else if let hidden = exportHiddenWindow {
        exportHiddenWindow = nil
        hidden.makeKeyAndOrderFront(nil)
        hidden.makeFirstResponder(self)
      }
    }
    wantsLayer = true
    bar.orientation = .vertical
    bar.alignment = .leading
    bar.spacing = ChromeMetrics.toolbarRowSpacing
    bar.wantsLayer = true
    // These views are positioned with explicit frames. Disabling autoresizing-mask constraints
    // prevents the initial zero-size frame from fighting the stack view's internal constraints.
    bar.translatesAutoresizingMaskIntoConstraints = false
    styleBar.translatesAutoresizingMaskIntoConstraints = false
    bar.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
    bar.isHidden = true
    styleBar.isHidden = true
    (externalToolbarHost ?? self).addSubview(bar)
    if let initialSelection {
      let clipped = initialSelection.intersection(bounds)
      if !clipped.isNull, !clipped.isEmpty, externalToolbarHost != nil || (clipped.width >= 2 && clipped.height >= 2) {
        sel = clipped
        bar.isHidden = false
        placeToolbar()
      }
    }
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  var controlFrames: [CGRect] {
    guard externalToolbarHost == nil else { return [] }
    return [bar, styleBar].filter { !$0.isHidden }.map(\.frame)
  }
  func canvasCursorRegions(in rect: CGRect) -> [CGRect] {
    controlFrames.reduce([rect]) { regions, frame in
      regions.flatMap { ChromeGeometry.subtract(frame, from: $0) }
    }
  }
  private func addCanvasCursor(_ rect: CGRect, cursor: NSCursor) {
    for region in canvasCursorRegions(in: rect) { addCursorRect(region, cursor: cursor) }
  }
  override func resetCursorRects() {
    for frame in controlFrames { addCursorRect(frame, cursor: .arrow) }
    addCanvasCursor(bounds, cursor: .crosshair)
    guard tool == .none, let selection = sel else { return }
    addCanvasCursor(selection, cursor: .openHand)
    let cursors: [NSCursor] = [
      risingCursor, fallingCursor, fallingCursor,
      risingCursor, .resizeUpDown, .resizeUpDown, .resizeLeftRight,
      .resizeLeftRight,
    ]
    for (index, region) in selectionResizeRegions(selection).enumerated() {
      addCanvasCursor(region, cursor: cursors[index])
    }
    if let selectedMark, marks.indices.contains(selectedMark),
      ![Tool.text, .number].contains(marks[selectedMark].tool)
    {
      let box = marks[selectedMark].boundingBox
      let handles = [Tool.rect, .roundedRect, .ellipse, .spotlight, .highlightArea, .redact].contains(marks[selectedMark].tool)
        ? selectionResizeRegions(box)
        : corners(box).map { CGRect(x: $0.x - 6, y: $0.y - 6, width: 12, height: 12) }
      for (index, markHandle) in handles.enumerated() {
        let regions = selectionResizeRegions(selection).reduce([markHandle]) { regions, border in
          regions.flatMap { ChromeGeometry.subtract(border, from: $0) }
        }
        for region in regions { addCanvasCursor(region, cursor: cursors[index]) }
      }
    }
  }
  private func diagonalCursor(rising: Bool) -> NSCursor {
    let icon = NSImage(size: CGSize(width: 20, height: 20), flipped: false) { _ in
      let path = NSBezierPath()
      let a = CGPoint(x: 4, y: rising ? 4 : 16)
      let b = CGPoint(x: 16, y: rising ? 16 : 4)
      path.move(to: a)
      path.line(to: b)
      path.move(to: CGPoint(x: a.x + 6, y: a.y))
      path.line(to: a)
      path.line(to: CGPoint(x: a.x, y: a.y + (rising ? 6 : -6)))
      path.move(to: CGPoint(x: b.x - 6, y: b.y))
      path.line(to: b)
      path.line(to: CGPoint(x: b.x, y: b.y + (rising ? -6 : 6)))
      NSColor.white.setStroke()
      path.lineWidth = 4
      path.stroke()
      NSColor.black.setStroke()
      path.lineWidth = 2
      path.stroke()
      return true
    }
    return NSCursor(image: icon, hotSpot: CGPoint(x: 10, y: 10))
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    if let shapeCursorTracking { removeTrackingArea(shapeCursorTracking) }
    shapeCursorTracking = nil
    let area = NSTrackingArea(
      rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    tracking = area
    addTrackingArea(area)
    // Cursor updates require a key-window tracking area; AppKit does not support
    // combining .cursorUpdate with the .activeAlways pointer tracking above.
    if usesAnnotationCursor {
      let cursorArea = NSTrackingArea(rect: bounds,
        options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
      shapeCursorTracking = cursorArea
      addTrackingArea(cursorArea)
    }
    window?.acceptsMouseMovedEvents = true
  }
  override func mouseMoved(with event: NSEvent) {
    updatePointer(with: event)
    if usesAnnotationCursor { cursorUpdate(with: event) }
  }
  override func cursorUpdate(with event: NSEvent) {
    guard usesAnnotationCursor, let selection = sel else {
      super.cursorUpdate(with: event)
      return
    }
    let p = point(event)
    if controlFrames.contains(where: { $0.contains(p) }) {
      NSCursor.arrow.set()
    } else if selectedMarks.count > 1, let index = annotationTarget(at: p), selectedMarks.contains(index) {
      NSCursor.openHand.set()
    } else if isContinuousLineTool, selection.insetBy(dx: -7, dy: -7).contains(p),
      annotationEndpointTarget(at: p) != nil {
      NSCursor.crosshair.set()
    } else if isContinuousLineTool, selection.contains(p), annotationLineTarget(at: p) != nil {
      NSCursor.openHand.set()
    } else if isContinuousShapeTool, selection.insetBy(dx: -10, dy: -10).contains(p),
      let target = annotationResizeTarget(at: p) {
      let cursors: [NSCursor] = [risingCursor, fallingCursor, fallingCursor, risingCursor,
        .resizeUpDown, .resizeUpDown, .resizeLeftRight, .resizeLeftRight]
      cursors[target.handle].set()
    } else {
      NSCursor.crosshair.set()
    }
  }
  func setPointer(_ location: CGPoint?) {
    guard pointer != location else { return }
    let oldPointer = pointer
    pointer = location
    refreshHover()
    if detectsPanels, hoveredWindow != nil, panelIndexTask == nil, panelLookup == nil, !closed {
      let image = cg, frame = bounds, windows = windowCandidates
      panelIndexTask = Task.detached(priority: .utility) { [weak self] in
        let index = PanelSelectionIndex.build(image: image, bounds: frame, windows: windows)
        guard !Task.isCancelled else { return }
        await self?.usePanelIndex(index)
      }
    }
    // Pointer motion used to invalidate the whole full-screen view. On Retina displays that made
    // every mouse event repaint millions of pixels even when no magnifier was visible. Invalidate
    // only moving chrome footprints and any changed window-hover tint. The hint moves too:
    // missing its old/new footprint leaves text fragments behind when the magnifier overlaps it.
    for rect in pointerDamageRects(from: oldPointer, to: location) {
      setNeedsDisplay(rect)
    }
  }

  private func usePanelIndex(_ index: PanelSelectionIndex) {
    panelIndexTask = nil
    guard !closed else { return }
    installPanelLookup { index.panel(at: $0, in: $1) }
  }

  func installPanelLookup(_ lookup: @escaping (CGPoint, CGRect) -> CGRect?) {
    panelLookup = lookup
    refreshHover()
  }

  private func selectionCandidate(at point: CGPoint) -> CGRect? {
    guard bounds.contains(point),
      let window = windowCandidates.first(where: { $0.contains(point) }) else { return nil }
    if let panel = panelLookup?(point, window), window.contains(panel), panel.contains(point) {
      return panel.intersection(bounds)
    }
    return window.intersection(bounds)
  }

  private func refreshHover() {
    let oldHoveredWindow = hoveredWindow
    hoveredWindow = !closed && sel == nil ? pointer.flatMap { selectionCandidate(at: $0) } : nil
    if oldHoveredWindow != hoveredWindow {
      if let oldHoveredWindow { setNeedsDisplay(oldHoveredWindow.insetBy(dx: -2, dy: -2)) }
      if let hoveredWindow { setNeedsDisplay(hoveredWindow.insetBy(dx: -2, dy: -2)) }
    }
  }

  func pointerDamageRects(from oldPointer: CGPoint?, to location: CGPoint?) -> [CGRect] {
    var regions: [CGRect] = []
    for point in [oldPointer, location].compactMap({ $0 }) {
      if let frame = pointerHintFrame(for: point) {
        // Include the label's 8pt shadow and offset, not just its solid background.
        regions.append(frame.insetBy(dx: -16, dy: -16).intersection(bounds))
      }
      if let frame = magnifierFrame(for: point) {
        regions.append(magnifierDirtyRect(frame))
      }
    }
    return regions
  }
  private func updatePointer(with event: NSEvent) {
    if let onPointerMoved, let window {
      onPointerMoved(window.convertPoint(toScreen: event.locationInWindow))
    } else {
      let location = convert(event.locationInWindow, from: nil)
      setPointer(bounds.contains(location) ? location : nil)
    }
  }
  override func mouseEntered(with event: NSEvent) {
    guard !closed else { return }
    if window?.isKeyWindow != true, shouldTakeKeyboardFocus?() ?? true {
      window?.makeKey()
      window?.makeFirstResponder(textEditor ?? self)
    }
    mouseMoved(with: event)
  }
  override func mouseExited(with event: NSEvent) {
    setPointer(nil)
  }

  override func scrollWheel(with event: NSEvent) {
    if let editor = textEditor as? InlineTextField {
      editor.handleFontScroll(event)
    } else {
      super.scrollWheel(with: event)
    }
  }

  private func drawMagnifier() {
    guard isMagnifierVisible, let pointer, let frame = magnifierFrame(for: pointer) else { return }
    drawMagnifier(in: frame, pointer: pointer)
  }

  private var pointerHint: String {
    switch mode {
    case .scroll: return "框选滚动内容区域 · 避开固定导航栏 · 松开开始长截图"
    case .ocr: return "拖动选择文字 · Esc 取消"
    default: return "单击选取 · 拖动框选 · 拖动时按住空格平移 · Esc 取消"
    }
  }

  func pointerHintFrame(for point: CGPoint) -> CGRect? {
    guard (sel == nil || sel?.isNull == true), !closed else { return nil }
    return SelectionChrome.labelFrame(pointerHint,
      at: CGPoint(x: point.x + 24, y: point.y + 24), within: bounds)
  }

  private func magnifierFrame(for pointer: CGPoint) -> CGRect? {
    guard (sel == nil || drag != nil || isColorPicking) && !closed else { return nil }
    let size: CGFloat = 100
    var x = pointer.x + 24
    var y = pointer.y - size - 30
    if x + size > bounds.maxX { x = pointer.x - size - 24 }
    if y < bounds.minY { y = pointer.y + 24 }
    return CGRect(
      x: max(0, min(x, bounds.width - size)), y: max(0, min(y, bounds.height - size)), width: size,
      height: size)
  }

  private func magnifierDirtyRect(_ frame: CGRect) -> CGRect {
    // The color readout can sit immediately above or below the magnifier. Invalidate both
    // possible footprints so moving the pointer never leaves a stale HEX card behind.
    isColorPicking ? frame.insetBy(dx: -4, dy: -40).intersection(bounds)
      : frame.insetBy(dx: -3, dy: -3).intersection(bounds)
  }

  private func drawMagnifier(in frame: CGRect, pointer: CGPoint) {
    let scale = CGFloat(cg.width) / bounds.width
    let region = CGRect(
      x: pointer.x - 11 / scale, y: pointer.y - 11 / scale, width: 22 / scale, height: 22 / scale)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12).addClip()
    NSColor.black.setFill()
    frame.fill()
    NSGraphicsContext.current?.imageInterpolation = .none
    image.draw(in: frame, from: region, operation: .sourceOver, fraction: 1)
    NSColor.white.withAlphaComponent(0.9).setStroke()
    let cross = NSBezierPath()
    cross.move(to: CGPoint(x: frame.midX, y: frame.midY - 7))
    cross.line(to: CGPoint(x: frame.midX, y: frame.midY + 7))
    cross.move(to: CGPoint(x: frame.midX - 7, y: frame.midY))
    cross.line(to: CGPoint(x: frame.midX + 7, y: frame.midY))
    let crossShadow = NSShadow()
    crossShadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
    crossShadow.shadowBlurRadius = 2
    crossShadow.shadowOffset = .zero
    crossShadow.set()
    cross.lineWidth = 1
    cross.stroke()
    NSGraphicsContext.restoreGraphicsState()
    SelectionChrome.outline(frame, radius: 12)
    if isColorPicking, let sample = ScreenColorSampler.sample(cg, at: pointer, in: bounds) {
      drawColorReadout(sample, below: frame)
    }
  }

  private func drawColorReadout(_ sample: PickedColor, below magnifier: CGRect) {
    let width: CGFloat = 100
    let height: CGFloat = 27
    var origin = CGPoint(x: magnifier.minX, y: magnifier.minY - height - 6)
    if origin.y < bounds.minY { origin.y = magnifier.maxY + 6 }
    let frame = CGRect(origin: origin, size: CGSize(width: width, height: height))
    NSGraphicsContext.saveGraphicsState()
    let background = NSBezierPath(roundedRect: frame, xRadius: 8, yRadius: 8)
    NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
    background.fill()
    let swatch = CGRect(x: frame.minX + 7, y: frame.minY + 6, width: 15, height: 15)
    sample.color.setFill()
    NSBezierPath(roundedRect: swatch, xRadius: 4, yRadius: 4).fill()
    NSColor.separatorColor.setStroke()
    NSBezierPath(roundedRect: swatch, xRadius: 4, yRadius: 4).stroke()
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
      .foregroundColor: NSColor.labelColor,
    ]
    (sample.hex as NSString).draw(
      in: CGRect(x: frame.minX + 28, y: frame.minY + 6, width: 66, height: 15),
      withAttributes: attributes)
    NSGraphicsContext.restoreGraphicsState()
    SelectionChrome.outline(frame, radius: 8)
  }

  override func draw(_ dirtyRect: NSRect) {
    defer { drawMagnifier() }
    image.draw(in: bounds)
    guard let selection = sel, !selection.isNull else {
      if let hoveredWindow, !hoveredWindow.isNull {
        drawSelectionTint(hoveredWindow)
        drawSelectionBorder(hoveredWindow)
      }
      if let pointer {
        SelectionChrome.label(pointerHint,
          at: CGPoint(x: pointer.x + 24, y: pointer.y + 24), within: bounds)
      }
      return
    }
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: selection).addClip()
    image.draw(in: bounds)
    for mark in marks where mark.tool == .mosaic { drawMosaicPreview(mark) }
    if let draft, draft.tool == .mosaic { drawMosaicPreview(draft) }
    for mark in marks where mark.tool == .blur { drawBlurPreview(mark) }
    if let draft, draft.tool == .blur { drawBlurPreview(draft) }
    drawSelectionTint(selection)
    CaptureRenderer.drawSpotlights(marks + (draft.map { [$0] } ?? []), within: selection)
    for (index, mark) in marks.enumerated()
    where index != editingTextIndex && ![Tool.mosaic, .blur, .spotlight, .redact].contains(mark.tool) {
      CaptureRenderer.draw(mark)
    }
    if let draft, draft.tool != .mosaic && draft.tool != .blur { CaptureRenderer.draw(draft) }
    for mark in marks where mark.tool == .redact { CaptureRenderer.draw(mark) }
    if selectedMarks.count > 1, let group = AnnotationSelection.bounds(of: selectedMarks, in: marks) {
      // One quiet group outline, no white strokes or resize anchors. It is drawn only on the
      // canvas, never by CaptureRenderer, so neither exports nor OCR include selection state.
      let outline = NSBezierPath(rect: group.insetBy(dx: -3, dy: -3))
      NSColor.secondaryLabelColor.withAlphaComponent(0.65).setStroke()
      outline.lineWidth = 1
      outline.setLineDash([4, 3], count: 2, phase: 0)
      outline.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    // Selection is interaction state only: show the original annotation without an extra
    // white outline or corner dots. Invisible edge/corner targets and resize cursors remain.
    drawSelectionBorder(selection)
    // Continuous edge/corner hit regions remain interactive without visible resize dots.
    let pixelWidth = Int((selection.width * CGFloat(cg.width) / bounds.width).rounded())
    let pixelHeight = Int((selection.height * CGFloat(cg.height) / bounds.height).rounded())
    SelectionChrome.label("\(pixelWidth) × \(pixelHeight)",
      at: CGPoint(x: selection.minX, y: selection.maxY + 8), within: bounds)
  }

  private func drawSelectionBorder(_ selection: CGRect) {
    SelectionChrome.outline(selection)
  }
  private func drawSelectionTint(_ selection: CGRect) {
    // UI-only neutral wash; the renderer and OCR continue using the original CGImage.
    NSColor.black.withAlphaComponent(0.14).setFill()
    selection.intersection(bounds).fill()
  }

  /// A lightweight live preview: only the marked rectangle is downsampled, so dragging a
  /// mosaic never recomposites the full screenshot. Final export still uses source pixels.
  private func drawMosaicPreview(_ mark: Mark) {
    guard let selection = sel else { return }
    let rect = CGRect(
      x: min(mark.a.x, mark.b.x), y: min(mark.a.y, mark.b.y),
      width: abs(mark.b.x - mark.a.x), height: abs(mark.b.y - mark.a.y)
    ).intersection(selection)
    guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return }
    let blockSize: CGFloat = 12
    let scaleX = CGFloat(cg.width) / max(bounds.width, 1)
    let scaleY = CGFloat(cg.height) / max(bounds.height, 1)
    // CGImage cropping uses a top-left origin, while annotation points use AppKit's bottom-left origin.
    let sourceRect = CGRect(x: rect.minX * scaleX,
      y: (bounds.height - rect.maxY) * scaleY,
      width: rect.width * scaleX, height: rect.height * scaleY).integral
    guard let source = cg.cropping(to: sourceRect) else { return }
    let reducedWidth = max(1, Int(ceil(rect.width / blockSize)))
    let reducedHeight = max(1, Int(ceil(rect.height / blockSize)))
    guard let bitmap = CGContext(data: nil, width: reducedWidth, height: reducedHeight,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
    bitmap.interpolationQuality = .low
    bitmap.draw(source, in: CGRect(x: 0, y: 0, width: reducedWidth, height: reducedHeight))
    guard let reducedCG = bitmap.makeImage() else { return }
    let reduced = NSImage(cgImage: reducedCG, size: rect.size)
    NSGraphicsContext.current?.imageInterpolation = .none
    reduced.draw(in: rect, from: CGRect(origin: .zero, size: rect.size),
      operation: .copy, fraction: 1)
  }

  /// Blur is a source-aware image effect, so drawing only its selection handles made the tool
  /// appear broken until export. Render the affected source rectangle while dragging and after
  /// commit, using the same radius as the final renderer.
  private func drawBlurPreview(_ mark: Mark) {
    guard let selection = sel else { return }
    let rect = CGRect(
      x: min(mark.a.x, mark.b.x), y: min(mark.a.y, mark.b.y),
      width: abs(mark.b.x - mark.a.x), height: abs(mark.b.y - mark.a.y)
    ).intersection(selection)
    guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return }
    let scaleX = CGFloat(cg.width) / max(bounds.width, 1)
    let scaleY = CGFloat(cg.height) / max(bounds.height, 1)
    let sourceRect = CGRect(
      x: rect.minX * scaleX, y: (bounds.height - rect.maxY) * scaleY,
      width: rect.width * scaleX, height: rect.height * scaleY
    ).integral
    guard let source = cg.cropping(to: sourceRect),
      let blurredCG = CaptureRenderer.blurred(
        source, radius: max(5, 7 * max(scaleX, scaleY)))
    else { return }
    NSImage(cgImage: blurredCG, size: rect.size).draw(
      in: rect, from: CGRect(origin: .zero, size: rect.size), operation: .copy, fraction: 1)
  }

  private func point(_ event: NSEvent) -> CGPoint {
    let p = convert(event.locationInWindow, from: nil)
    return CGPoint(
      x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
  }
  private func corners(_ rect: CGRect) -> [CGPoint] {
    [
      CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
      CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
    ]
  }
  // Shared by hit testing and cursor feedback: 10 points on either side of every border.
  // Reserve the corners for two-axis resizing; the remaining strips resize one axis only.
  func selectionResizeRegions(_ rect: CGRect) -> [CGRect] {
    let reach: CGFloat = 10
    // Preserve a movable center even for tiny crops. The generous outer target stays
    // unchanged; only the part inside the selection shrinks with its dimensions.
    let insetX = min(reach, rect.width / 4), insetY = min(reach, rect.height / 4)
    let horizontal = max(0, rect.width - insetX * 2)
    let vertical = max(0, rect.height - insetY * 2)
    return corners(rect).enumerated().map { index, corner in
      CGRect(x: corner.x - (index.isMultiple(of: 2) ? reach : insetX),
        y: corner.y - (index < 2 ? reach : insetY),
        width: reach + insetX, height: reach + insetY)
    } + [
      CGRect(x: rect.minX + insetX, y: rect.minY - reach, width: horizontal, height: reach + insetY),
      CGRect(x: rect.minX + insetX, y: rect.maxY - insetY, width: horizontal, height: reach + insetY),
      CGRect(x: rect.minX - reach, y: rect.minY + insetY, width: reach + insetX, height: vertical),
      CGRect(x: rect.maxX - insetX, y: rect.minY + insetY, width: reach + insetX, height: vertical),
    ]
  }

  func selectionResizeHandle(at point: CGPoint, selection: CGRect) -> Int? {
    selectionResizeRegions(selection).firstIndex { !$0.isEmpty && $0.contains(point) }
  }

  /// Drawing stays active. Only the narrow edge/corner targets edit old shapes;
  /// their interiors stay free for drawing nested annotations. Prefer the closest
  /// edge, using paint order to break ties, rather than the last selected mark.
  func annotationResizeTarget(at point: CGPoint) -> (index: Int, handle: Int)? {
    var best: (index: Int, handle: Int, distance: CGFloat)?
    for index in marks.indices.reversed() {
      let mark = marks[index]
      guard [.rect, .roundedRect, .ellipse, .spotlight, .highlightArea, .redact].contains(mark.tool),
        let handle = selectionResizeHandle(at: point, selection: mark.boundingBox) else { continue }
      let box = mark.boundingBox
      let distance: CGFloat
      if handle < 4 {
        let corner = corners(box)[handle]
        distance = hypot(point.x - corner.x, point.y - corner.y)
      } else {
        switch handle {
        case 4: distance = abs(point.y - box.minY)
        case 5: distance = abs(point.y - box.maxY)
        case 6: distance = abs(point.x - box.minX)
        default: distance = abs(point.x - box.maxX)
        }
      }
      if best == nil || distance < best!.distance - 0.01 { best = (index, handle, distance) }
    }
    return best.map { ($0.index, $0.handle) }
  }

  /// Endpoints are immediately editable, including older unselected arrows. Resolve the
  /// nearest visible endpoint first so overlapping targets do not unexpectedly jump.
  private func annotationEndpointTarget(at point: CGPoint) -> (index: Int, start: Bool)? {
    var best: (index: Int, start: Bool, distance: CGFloat)?
    for index in marks.indices.reversed() where [.line, .arrow].contains(marks[index].tool) {
      for (start, endpoint) in [(true, marks[index].a), (false, marks[index].b)] {
        let distance = hypot(endpoint.x - point.x, endpoint.y - point.y)
        if distance <= 7, best == nil || distance < best!.distance - 0.01 {
          best = (index, start, distance)
        }
      }
    }
    return best.map { ($0.index, $0.start) }
  }

  private func annotationLineTarget(at point: CGPoint) -> Int? {
    marks.indices.reversed().first { [.line, .arrow].contains(marks[$0].tool) && marks[$0].hitTest(point) }
  }

  private func annotationTarget(at point: CGPoint) -> Int? {
    marks.indices.reversed().first { marks[$0].hitTest(point) }
  }

  /// Move the crop and annotations together, including undone marks awaiting redo.
  func moveSelection(dx: CGFloat, dy: CGFloat) {
    guard let selection = sel else { return }
    cancelPendingCopy()
    let x = min(max(selection.minX + dx, bounds.minX), bounds.maxX - selection.width)
    let y = min(max(selection.minY + dy, bounds.minY), bounds.maxY - selection.height)
    let delta = CGPoint(x: x - selection.minX, y: y - selection.minY)
    sel = selection.offsetBy(dx: delta.x, dy: delta.y)
    marks = marks.map { $0.translated(dx: delta.x, dy: delta.y) }
    // Preserve pending redo when callers reposition the crop after undoing a mark.
    redoStates = redoStates.map {
      EditState(
        selection: $0.selection?.offsetBy(dx: delta.x, dy: delta.y),
        marks: $0.marks.map { $0.translated(dx: delta.x, dy: delta.y) })
    }
    placeToolbar()
    needsDisplay = true
  }

  /// Move an existing crop between the independent full-screen surfaces used for each display.
  /// The drag continues to arrive at its originating window, so the controller calls this on
  /// whichever overlay currently owns the visible selection.
  func moveSelection(to target: Overlay, screenRect: CGRect) {
    guard let selection = sel, let sourceFrame = window?.frame, let targetFrame = target.window?.frame
    else { return }
    cancelPendingCopy()
    target.cancelPendingCopy()
    let desired = target.fittedLocalSelection(
      screenRect.offsetBy(dx: -targetFrame.minX, dy: -targetFrame.minY))
    if target === self {
      moveSelection(dx: desired.minX - selection.minX, dy: desired.minY - selection.minY)
      return
    }

    let oldScreenOrigin = CGPoint(
      x: sourceFrame.minX + selection.minX, y: sourceFrame.minY + selection.minY)
    let newScreenOrigin = CGPoint(
      x: targetFrame.minX + desired.minX, y: targetFrame.minY + desired.minY)
    let localDX = newScreenOrigin.x - oldScreenOrigin.x + sourceFrame.minX - targetFrame.minX
    let localDY = newScreenOrigin.y - oldScreenOrigin.y + sourceFrame.minY - targetFrame.minY

    HoverHelp.dismissAll()
    target.sel = desired
    target.marks = marks.map { $0.translated(dx: localDX, dy: localDY) }
    target.selectedMarks = selectedMarks
    target.style = style
    target.tool = tool
    target.updateTrackingAreas()
    // Screen pixels and coordinate bounds changed. Old undo snapshots belong to the source
    // image, so carrying them over could restore a crop against the wrong display.
    target.undoStates.removeAll()
    target.redoStates.removeAll()
    target.undoHistoryWasTruncated = false
    target.dragBefore = EditState(selection: desired, marks: target.marks)
    target.draft = nil
    target.textEditor?.removeFromSuperview()
    target.textEditor = nil
    target.editingTextIndex = nil
    target.bar.isHidden = false
    target.updateStyleBar()
    target.placeToolbar()
    target.window?.invalidateCursorRects(for: target)
    target.needsDisplay = true

    sel = nil
    marks.removeAll()
    undoStates.removeAll()
    redoStates.removeAll()
    undoHistoryWasTruncated = false
    selectedMark = nil
    draft = nil
    dragBefore = nil
    bar.isHidden = true
    styleBar.isHidden = true
    setPointer(nil)
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  private func fittedLocalSelection(_ rect: CGRect) -> CGRect {
    let width = min(rect.width, bounds.width)
    let height = min(rect.height, bounds.height)
    return CGRect(
      x: min(max(rect.minX, bounds.minX), bounds.maxX - width),
      y: min(max(rect.minY, bounds.minY), bounds.maxY - height),
      width: width, height: height)
  }

  func completeForwardedSelectionMove() {
    guard let selection = sel else { return }
    let current = EditState(selection: selection, marks: marks)
    if let dragBefore, dragBefore != current {
      appendUndoState(dragBefore)
      redoStates.removeAll()
    }
    dragBefore = nil
    bar.isHidden = false
    updateStyleBar()
    placeToolbar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
    onSelectionCommitted(selection)
  }

  func nudge(keyCode: UInt16, fast: Bool, resize: Bool) {
    guard let selection = sel, (123...126).contains(keyCode) else { return }
    let pixels: CGFloat = fast ? 10 : 1
    let stepX = pixels * bounds.width / CGFloat(cg.width)
    let stepY = pixels * bounds.height / CGFloat(cg.height)
    let dx: CGFloat = keyCode == 123 ? -stepX : keyCode == 124 ? stepX : 0
    let dy: CGFloat = keyCode == 125 ? -stepY : keyCode == 126 ? stepY : 0
    let selected = AnnotationSelection.validIndices(selectedMarks, in: marks)
    if !selected.isEmpty, !resize {
      let delta = AnnotationSelection.translation(CGPoint(x: dx, y: dy), for: selectedMarks,
        in: marks, within: selection)
      guard delta != .zero else { return }
      checkpoint()
      for index in selected { marks[index] = marks[index].translated(dx: delta.x, dy: delta.y) }
      window?.invalidateCursorRects(for: self)
      needsDisplay = true
      return
    }
    if resize {
      let next = CGRect(
        x: selection.minX, y: selection.minY,
        width: min(bounds.maxX - selection.minX, max(2, selection.width + dx)),
        height: min(bounds.maxY - selection.minY, max(2, selection.height + dy)))
      guard next != selection else { return }
      checkpoint()
      sel = next
      placeToolbar()
      needsDisplay = true
    } else {
      let x = min(max(selection.minX + dx, bounds.minX), bounds.maxX - selection.width)
      let y = min(max(selection.minY + dy, bounds.minY), bounds.maxY - selection.height)
      guard x != selection.minX || y != selection.minY else { return }
      checkpoint()
      moveSelection(dx: dx, dy: dy)
    }
  }

  /// Applies an exact output size without resampling. Values are image pixels, not display points.
  @discardableResult
  func setExactSelectionSize(_ pixels: CGSize) -> Bool {
    let anchor = sel?.origin ?? pointer ?? CGPoint(x: bounds.midX, y: bounds.midY)
    guard let next = SelectionConstraint.exactRectangle(
      pixels: pixels, anchoredAt: anchor,
      imagePixels: CGSize(width: cg.width, height: cg.height), within: bounds)
    else { return false }
    checkpoint()
    exactPixelSize = pixels
    selectionAspectRatio = pixels.width / pixels.height
    sel = next
    bar.isHidden = false
    placeToolbar()
    needsDisplay = true
    onSelectionCommitted(next)
    return true
  }

  func setSelectionAspectRatio(_ ratio: CGFloat?) {
    cancelPendingCopy()
    exactPixelSize = nil
    selectionAspectRatio = ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
  }

  /// A new selection on another display takes ownership without ending this capture session.
  func resetSelectionForPeer() {
    cancelPendingCopy()
    HoverHelp.dismissAll()
    textEditor?.removeFromSuperview()
    textEditor = nil
    editingTextIndex = nil
    sel = nil
    marks.removeAll()
    undoStates.removeAll()
    redoStates.removeAll()
    undoHistoryWasTruncated = false
    selectedMark = nil
    draft = nil
    drag = nil
    dragBefore = nil
    bar.isHidden = true
    styleBar.isHidden = true
    selectTool(.none)
    setPointer(nil)
  }

  override func rightMouseDown(with event: NSEvent) {
    guard !closed else { return }
    cancelPendingCopy()
    let location = point(event)
    if prepareAnnotationContext(at: location) {
      HoverHelp.dismissAll()
      NSMenu.popUpContextMenu(annotationMenu(), with: event, for: self)
      return
    }
    if textEditor != nil {
      textEditor?.removeFromSuperview()
      textEditor = nil
    } else if sel != nil {
      HoverHelp.dismissAll()
      sel = nil
      marks.removeAll()
      undoStates.removeAll()
      redoStates.removeAll()
      undoHistoryWasTruncated = false
      selectedMark = nil
      draft = nil
      drag = nil
      bar.isHidden = true
      styleBar.isHidden = true
      selectTool(.none)
    } else {
      finish()
    }
    needsDisplay = true
  }

  override func mouseDown(with event: NSEvent) {
    guard !closed, scanID == nil else { return }
    cancelPendingCopy()
    onSelectionStarted?()
    commitText()
    window?.makeFirstResponder(self)
    let p = point(event)
    updatePointer(with: event)
    // Commit the target visible at mouse-down, even if indexing finishes during the click.
    clickCandidate = sel == nil ? hoveredWindow : selectionCandidate(at: p)
    if tool == .mosaic, removeReviewedRedaction(at: p) { return }
    if isColorPicking, let selection = sel, selection.contains(p) {
      copyColor(at: p)
      return
    }
    dragBefore = EditState(selection: sel, marks: marks)
    guard let selection = sel else {
      drag = .selecting(SelectionDragGesture(start: p))
      sel = CGRect(origin: p, size: .zero)
      return
    }
    if !isColorPicking, selection.contains(p), event.modifierFlags.contains(.shift),
      let index = annotationTarget(at: p) {
      selectAnnotation(at: p, extending: true)
      // Shift is a selection gesture, not a hidden resize or a new shape. The next normal
      // drag moves the group; Shift-drag in empty space still draws constrained shapes.
      drag = nil
      dragBefore = nil
      if selectedMarks.contains(index) { style = marks[index].style }
      return
    }
    if !isColorPicking, selectedMarks.count > 1, selection.contains(p),
      let index = annotationTarget(at: p), selectedMarks.contains(index) {
      let originals = Dictionary(uniqueKeysWithValues:
        AnnotationSelection.validIndices(selectedMarks, in: marks).map { ($0, marks[$0]) })
      drag = .annotations(p, originals)
      needsDisplay = true
      return
    }
    // Existing shape borders retain their full target when they touch the crop.
    // Only new drawing requires an interior point; resizing never restarts the crop.
    if isContinuousShapeTool, selection.insetBy(dx: -10, dy: -10).contains(p),
      let target = annotationResizeTarget(at: p) {
      selectedMark = target.index
      style = marks[target.index].style
      drag = .annotationEdge(target.index, target.handle, p, marks[target.index])
      updateStyleBar()
      needsDisplay = true
      return
    }
    if isContinuousLineTool, selection.insetBy(dx: -7, dy: -7).contains(p) {
      if let target = annotationEndpointTarget(at: p) {
        selectedMark = target.index
        style = marks[target.index].style
        drag = .annotationEndpoint(target.index, target.start, p, marks[target.index])
      } else if selection.contains(p), let index = annotationLineTarget(at: p) {
        selectedMark = index
        style = marks[index].style
        drag = .annotation(p, index, marks[index])
      }
      if drag != nil {
        updateStyleBar()
        needsDisplay = true
        return
      }
    }
    if tool == .none {
      // The crop border wins over marks that touch it. Interior clicks still move annotations
      // or the selection; drawing tools keep their existing behavior.
      if let handle = selectionResizeHandle(at: p, selection: selection) {
        selectedMark = nil
        if handle < 4 {
          let corner = corners(selection)[handle]
          drag = .resizing(CGPoint(x: selection.minX + selection.maxX - corner.x,
            y: selection.minY + selection.maxY - corner.y),
            CGPoint(x: corner.x - p.x, y: corner.y - p.y))
        } else {
          drag = .edge(selection, handle - 4, p)
        }
        needsDisplay = true
        return
      }
      if let target = annotationEndpointTarget(at: p), selection.contains(p) {
        selectedMark = target.index
        style = marks[target.index].style
        updateStyleBar()
        drag = .annotationEndpoint(target.index, target.start, p, marks[target.index])
      } else if let index = selectedMark, marks.indices.contains(index),
        [Tool.rect, .roundedRect, .ellipse, .spotlight, .highlightArea, .redact].contains(marks[index].tool),
        let handle = selectionResizeHandle(at: p, selection: marks[index].boundingBox)
      {
        drag = .annotationEdge(index, handle, p, marks[index])
      } else if let index = selectedMark, marks.indices.contains(index),
        ![Tool.text, .number].contains(marks[index].tool),
        let corner = corners(marks[index].boundingBox).first(where: {
          hypot($0.x - p.x, $0.y - p.y) <= 7
        })
      {
        let box = marks[index].boundingBox
        drag = .annotationResize(
          CGPoint(x: box.minX + box.maxX - corner.x, y: box.minY + box.maxY - corner.y), index,
          marks[index])
      } else if let index = marks.indices.reversed().first(where: { marks[$0].hitTest(p) }),
        selection.contains(p)
      {
        selectedMark = index
        style = marks[index].style
        updateStyleBar()
        if event.clickCount == 2, marks[index].tool == .text {
          beginText(at: marks[index].a, editing: index)
        } else {
          drag = .annotation(p, index, marks[index])
        }
      } else if selection.contains(p) {
        selectedMark = nil
        drag = .moving(p, selection)
      } else {
        HoverHelp.dismissAll()
        selectedMark = nil
        marks.removeAll()
        redoStates.removeAll()
        bar.isHidden = true
        drag = .selecting(SelectionDragGesture(start: p))
        sel = CGRect(origin: p, size: .zero)
      }
    } else if selection.contains(p) {
      if tool == .text {
        if event.clickCount == 2,
          let index = marks.indices.reversed().first(where: { marks[$0].tool == .text && marks[$0].hitTest(p) }) {
          selectedMark = index
          style = marks[index].style
          beginText(at: marks[index].a, editing: index)
          updateStyleBar()
        } else {
          selectedMark = nil
          beginText(at: p)
        }
      } else if tool == .number {
        checkpoint()
        let next = (marks.filter { $0.tool == .number }.compactMap { Int($0.text) }.max() ?? 0) + 1
        marks.append(Mark(tool: .number, a: p, b: p, text: String(next), style: style))
      } else {
        selectedMark = nil
        drag = .drawing(p)
        draft = Mark(
          tool: tool, a: p, b: p, style: style,
          points: [.pen, .highlighter].contains(tool) ? [p] : [])
      }
    }
    needsDisplay = true
  }

  override func mouseDragged(with event: NSEvent) {
    guard !closed else { return }
    if drag != nil { cancelPendingCopy() }
    let p = point(event)
    updatePointer(with: event)
    switch drag {
    case .selecting(var gesture):
      let ratio = event.modifierFlags.contains(.shift) ? 1 : selectionAspectRatio
      sel = gesture.update(at: p, within: bounds, aspectRatio: ratio)
      drag = .selecting(gesture)
      exactPixelSize = nil
    case .resizing(let anchor, let offset):
      let ratio = event.modifierFlags.contains(.shift) ? 1 : selectionAspectRatio
      let endpoint = CGPoint(x: p.x + offset.x, y: p.y + offset.y)
      sel = SelectionConstraint.rectangle(from: anchor, to: endpoint, within: bounds, aspectRatio: ratio)
      exactPixelSize = nil
    case .edge(let original, let edge, let start):
      exactPixelSize = nil
      // Use pointer displacement, not pointer position: grabbing the expanded hit
      // band must not snap the border up to ten points on the first drag event.
      let dx = p.x - start.x, dy = p.y - start.y
      switch edge {
      case 0:
        let y = min(max(bounds.minY, original.minY + dy), original.maxY - 2)
        sel = CGRect(x: original.minX, y: y, width: original.width, height: original.maxY - y)
      case 1:
        sel = CGRect(
          x: original.minX, y: original.minY, width: original.width,
          height: max(2, min(bounds.maxY, original.maxY + dy) - original.minY))
      case 2:
        let x = min(max(bounds.minX, original.minX + dx), original.maxX - 2)
        sel = CGRect(x: x, y: original.minY, width: original.maxX - x, height: original.height)
      default:
        sel = CGRect(
          x: original.minX, y: original.minY,
          width: max(2, min(bounds.maxX, original.maxX + dx) - original.minX),
          height: original.height)
      }
    case .moving(let anchor, let origin):
      if let window, let onSelectionMoving {
        let cursorScreen = window.convertPoint(toScreen: event.locationInWindow)
        let anchorScreen = window.convertPoint(toScreen: convert(anchor, to: nil))
        let originScreen = origin.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        if onSelectionMoving(cursorScreen, anchorScreen, originScreen) { break }
      }
      let x = min(max(origin.minX + p.x - anchor.x, bounds.minX), bounds.maxX - origin.width)
      let y = min(max(origin.minY + p.y - anchor.y, bounds.minY), bounds.maxY - origin.height)
      if let selection = sel { moveSelection(dx: x - selection.minX, dy: y - selection.minY) }
    case .drawing(let anchor):
      if tool == .pen || tool == .highlighter {
        if let last = draft?.points.last, hypot(p.x - last.x, p.y - last.y) >= 0.5 {
          draft?.points.append(p)
        }
        draft?.b = p
      } else {
        var end = p
        if event.modifierFlags.contains(.shift),
          tool == .rect || tool == .roundedRect || tool == .ellipse
        {
          let rect = SelectionGeometry.constrainedRectangle(
            from: anchor, to: p, within: bounds, square: true)
          end = CGPoint(
            x: p.x >= anchor.x ? rect.maxX : rect.minX, y: p.y >= anchor.y ? rect.maxY : rect.minY)
        }
        draft = Mark(tool: tool, a: anchor, b: end, style: style)
      }
    case .annotation(let anchor, let index, let original):
      if marks.indices.contains(index) {
        marks[index] = original.translated(dx: p.x - anchor.x, dy: p.y - anchor.y)
      }
    case .annotations(let anchor, let originals):
      var snapshot = marks
      for (index, original) in originals where snapshot.indices.contains(index) { snapshot[index] = original }
      let delta = AnnotationSelection.translation(CGPoint(x: p.x - anchor.x, y: p.y - anchor.y),
        for: Set(originals.keys), in: snapshot, within: sel ?? bounds)
      for (index, original) in originals where marks.indices.contains(index) {
        marks[index] = original.translated(dx: delta.x, dy: delta.y)
      }
    case .annotationEdge(let index, let handle, let start, let original):
      guard marks.indices.contains(index) else { break }
      let box = original.boundingBox
      let limit = sel ?? bounds
      let dx = p.x - start.x, dy = p.y - start.y
      if handle < 4, event.modifierFlags.contains(.shift) {
        let corner = corners(box)[handle]
        let anchor = CGPoint(x: box.minX + box.maxX - corner.x, y: box.minY + box.maxY - corner.y)
        let resized = SelectionGeometry.constrainedRectangle(from: anchor,
          to: CGPoint(x: corner.x + dx, y: corner.y + dy), within: limit, square: true)
        if resized.width >= 2, resized.height >= 2 { marks[index] = original.resized(to: resized) }
        break
      }
      var left = box.minX, right = box.maxX, bottom = box.minY, top = box.maxY
      if [0, 2, 6].contains(handle) { left = min(right - 2, max(limit.minX, left + dx)) }
      if [1, 3, 7].contains(handle) { right = max(left + 2, min(limit.maxX, right + dx)) }
      if [0, 1, 4].contains(handle) { bottom = min(top - 2, max(limit.minY, bottom + dy)) }
      if [2, 3, 5].contains(handle) { top = max(bottom + 2, min(limit.maxY, top + dy)) }
      marks[index] = original.resized(to: CGRect(x: left, y: bottom, width: right - left, height: top - bottom))
    case .annotationResize(let anchor, let index, let original):
      if marks.indices.contains(index) {
        let box = SelectionGeometry.constrainedRectangle(
          from: anchor, to: p, within: sel ?? bounds, square: event.modifierFlags.contains(.shift))
        if !box.isNull, box.width >= 2, box.height >= 2 { marks[index] = original.resized(to: box) }
      }
    case .annotationEndpoint(let index, let start, let grab, var original):
      if marks.indices.contains(index) {
        let endpoint = start ? original.a : original.b
        let limit = sel ?? bounds
        let moved = CGPoint(x: min(limit.maxX, max(limit.minX, endpoint.x + p.x - grab.x)),
          y: min(limit.maxY, max(limit.minY, endpoint.y + p.y - grab.y)))
        if start { original.a = moved } else { original.b = moved }
        marks[index] = original
      }
    case nil: break
    }
    placeToolbar()
    needsDisplay = true
  }

  override func mouseUp(with event: NSEvent) {
    guard !closed else { return }
    let activeDrag = drag
    if drag != nil { mouseDragged(with: event) }
    if case .moving = activeDrag, onSelectionMoveEnded?() == true {
      drag = nil
      dragBefore = nil
      return
    }
    if case .selecting(let gesture) = drag, !gesture.hasDragged {
      sel = clickCandidate
    }
    let wasDrawing: Bool
    if case .drawing = drag { wasDrawing = true } else { wasDrawing = false }
    drag = nil
    if wasDrawing, let draft {
      self.draft = nil
      // A click alone is not a new shape. Keep continuous tools active so the
      // next drag can either resize any old border or draw another annotation.
      let validShape: Bool
      if isContinuousShapeTool {
        validShape = draft.boundingBox.width >= 2 && draft.boundingBox.height >= 2
      } else if isContinuousLineTool {
        validShape = hypot(draft.b.x - draft.a.x, draft.b.y - draft.a.y) >= 2
      } else {
        validShape = true
      }
      if validShape {
        marks.append(draft)
        if [Tool.rect, .roundedRect, .ellipse, .line, .arrow, .spotlight].contains(draft.tool) {
          selectedMark = marks.count - 1
          window?.invalidateCursorRects(for: self)
        }
      }
    }
    if activeDrag != nil, let dragBefore, dragBefore != EditState(selection: sel, marks: marks) {
      appendUndoState(dragBefore)
      redoStates.removeAll()
    }
    dragBefore = nil
    guard let selection = sel, selection.width >= 2, selection.height >= 2 else {
      sel = nil
      needsDisplay = true
      return
    }
    onSelectionCommitted(selection)
    if mode == .scroll {
      finish()
      onScrollCapture(selection)
    } else if mode == .ocr {
      performOCR()
    } else {
      bar.isHidden = false
      updateStyleBar()
      needsDisplay = true
    }
  }

  private func buildToolbar() {
    let configuredPin = AppPreferences.shared.shortcutBindings[.pastePin]?.displayName
    let entries = [
      ("选择/编辑", "none", "cursorarrow"), ("矩形", "rect", "rectangle"),
      ("圆角矩形", "roundedRect", "rectangle.roundedtop"), ("椭圆", "ellipse", "circle"),
      ("直线", "line", "line.diagonal"), ("箭头", "arrow", "arrow.up.right"),
      ("画笔", "pen", "pencil.tip"), ("高亮笔", "highlighter", "highlighter"),
      ("文字", "text", "textformat"), ("编号", "number", "1.circle"),
      ("聚光灯", "spotlight", "light.beacon.max"),
      ("马赛克", "mosaic", "square.grid.3x3.fill"), ("模糊", "blur", "drop.halffull"),
      ("取色", "picker", "eyedropper"),
      ("删除选中标注", "delete", "trash"), ("撤销", "undo", "arrow.uturn.backward"),
      ("重做", "redo", "arrow.uturn.forward"),
      ("复制", "copy", "doc.on.doc"), ("贴图", "pin", "pin"), ("识别文字", "ocr", "text.viewfinder"),
      ("保存", "save", "square.and.arrow.down"),
      ("保存可编辑项目", "project", "doc.badge.gearshape"), ("取消", "cancel", "xmark"),
    ]
    var row = NSStackView()
    var rowWidth: CGFloat = 0
    for (index, entry) in entries.enumerated() {
      let (title, id, symbol) = entry
      // Keep editing tools on the first row and one-shot commands on the second.
      // Semantic IDs keep the visual grouping stable when tools are reordered.
      let startsCommandRow = id == "delete"
      let groupBreak = id == "copy" || id == "project"
      let extra: CGFloat = groupBreak ? 17 : 0
      let buttonWidth: CGFloat = id == "copy" ? 64 : 32
      if index == 0 || startsCommandRow
        || rowWidth + buttonWidth + ChromeMetrics.toolbarSpacing + extra > (externalToolbarHost?.bounds.width ?? bounds.width) - 32
      {
        row = NSStackView()
        row.orientation = .horizontal
        row.spacing = ChromeMetrics.toolbarSpacing
        bar.addArrangedSubview(row)
        rowWidth = 0
      } else if groupBreak {
        let separator = NSBox()
        separator.boxType = .separator
        separator.widthAnchor.constraint(equalToConstant: 1).isActive = true
        separator.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let spacer = NSView(frame: CGRect(x: 0, y: 0, width: 9, height: 24))
        spacer.widthAnchor.constraint(equalToConstant: 9).isActive = true
        spacer.heightAnchor.constraint(equalToConstant: 24).isActive = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        spacer.addSubview(separator)
        NSLayoutConstraint.activate([
          separator.centerXAnchor.constraint(equalTo: spacer.centerXAnchor),
          separator.centerYAnchor.constraint(equalTo: spacer.centerYAnchor),
        ])
        row.addArrangedSubview(spacer)
        rowWidth += 13
      }
      let button = ChromeButton(title: title, target: self, action: #selector(tap(_:)))
      // Editing tools stay selected until another tool is chosen. Commands such as undo and
      // redo are one-shot actions and must return to their resting appearance after mouse-up.
      button.setButtonType(Tool(rawValue: id) == nil && id != "picker" ? .momentaryPushIn : .pushOnPushOff)
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
      button.imagePosition = id == "copy" ? .imageLeading : .imageOnly
      button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
      button.isBordered = false
      button.contentTintColor = .labelColor
      button.state = id == "none" ? .on : .off
      button.widthAnchor.constraint(equalToConstant: buttonWidth).isActive = true
      button.heightAnchor.constraint(equalToConstant: 32).isActive = true
      button.identifier = NSUserInterfaceItemIdentifier(id)
      button.bezelStyle = .rounded
      if let help = ToolHelpCatalog.help(for: id, pinShortcut: configuredPin) {
        // Use one fast, non-activating help card instead of stacking AppKit's delayed tooltip.
        button.toolTip = nil
        button.registerHoverHelp(help.toolTip)
        button.setAccessibilityLabel(help.title)
        button.setAccessibilityHelp(help.accessibilityHelp)
      } else {
        button.setAccessibilityLabel(title)
      }
      row.addArrangedSubview(button)
      rowWidth += rowWidth == 0 ? buttonWidth : buttonWidth + ChromeMetrics.toolbarSpacing
      toolbarButtons.append(button)
    }
  }
  private func ensureEditorBuilt() {
    guard !editorBuilt else { return }
    editorBuilt = true
    buildToolbar()
    buildStyleBar()
  }
  private func selectTool(_ newTool: Tool) {
    cancelPendingCopy()
    reviewBoxes.removeAll()
    sensitiveStatus.stringValue = ""
    if sel != nil { ensureEditorBuilt() }
    tool = newTool
    updateTrackingAreas()
    isColorPicking = false
    selectedMark = nil
    for button in toolbarButtons {
      button.contentTintColor = .labelColor
      button.state = button.identifier?.rawValue == newTool.rawValue ? .on : .off
      button.needsDisplay = true
    }
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }
  private func buildStyleBar() {
    styleBar.orientation = .horizontal
    styleBar.spacing = ChromeMetrics.styleSpacing
    styleBar.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
    styleBar.wantsLayer = true
    let palette: [(String, NSColor)] = [
      ("红", .systemRed), ("橙", .systemOrange), ("黄", .systemYellow), ("绿", .systemGreen),
      ("蓝", .systemBlue), ("紫", .systemPurple), ("白", .white), ("黑", .black),
    ]
    for (name, color) in palette {
      let swatch = NSImage(size: CGSize(width: 16, height: 16), flipped: false) { rect in
        color.setFill()
        let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
        circle.fill()
        NSColor.gray.withAlphaComponent(0.6).setStroke()
        circle.lineWidth = 0.5
        circle.stroke()
        return true
      }
      swatch.isTemplate = false
      let button = ChromeButton(image: swatch, target: self, action: #selector(changeColor(_:)))
      button.isBordered = false
      button.identifier = NSUserInterfaceItemIdentifier(name)
      button.setButtonType(.momentaryPushIn)
      button.bezelStyle = .recessed
      button.toolTip = name + "色"
      button.setAccessibilityLabel(name + "色")
      button.widthAnchor.constraint(equalToConstant: 22).isActive = true
      button.heightAnchor.constraint(equalToConstant: 28).isActive = true
      styleBar.addArrangedSubview(button)
    }
    styleBar.addArrangedSubview(widthLabel)
    widthPicker.addItems(withTitles: ["1", "2", "3", "5", "8", "12"])
    widthPicker.target = self
    widthPicker.action = #selector(changeWidth)
    widthPicker.setAccessibilityLabel("标注线宽")
    styleBar.addArrangedSubview(widthPicker)
    styleBar.addArrangedSubview(fontLabel)
    fontPicker.addItems(withTitles: ChromeMetrics.annotationFontSizes.map { String(Int($0)) })
    fontPicker.target = self
    fontPicker.action = #selector(changeFont)
    fontPicker.setAccessibilityLabel("标注字号")
    styleBar.addArrangedSubview(fontPicker)
    dashToggle.target = self
    dashToggle.action = #selector(changeDash)
    dashToggle.setAccessibilityLabel("虚线样式")
    styleBar.addArrangedSubview(dashToggle)
    doubleArrowToggle.target = self
    doubleArrowToggle.action = #selector(changeDoubleArrow)
    doubleArrowToggle.setAccessibilityLabel("双向箭头")
    styleBar.addArrangedSubview(doubleArrowToggle)
    for label in styleBar.arrangedSubviews.compactMap({ $0 as? NSTextField }) {
      label.font = .systemFont(ofSize: 11, weight: .medium)
      label.textColor = .secondaryLabelColor
    }
    sensitiveButton.title = "识别并遮盖"
    sensitiveButton.target = self
    sensitiveButton.action = #selector(startSensitiveScan)
    sensitiveButton.bezelStyle = .rounded
    sensitiveButton.controlSize = .small
    sensitiveButton.identifier = NSUserInterfaceItemIdentifier("sensitiveRedaction")
    sensitiveButton.toolTip = "在选区内识别手机号和邮箱"
    sensitiveButton.setAccessibilityLabel("识别并遮盖手机号和邮箱")
    sensitiveButton.isHidden = true
    styleBar.addArrangedSubview(sensitiveButton)
    sensitiveStatus.font = .systemFont(ofSize: 11)
    sensitiveStatus.textColor = .secondaryLabelColor
    sensitiveStatus.isHidden = true
    styleBar.addArrangedSubview(sensitiveStatus)
    styleBar.isHidden = true
    (externalToolbarHost ?? self).addSubview(styleBar)
  }
  private func updateStyleBar() {
    if sel != nil { ensureEditorBuilt() }
    let selectedTools = AnnotationSelection.validIndices(selectedMarks, in: marks).map { marks[$0].tool }
    let active = selectedTools.isEmpty ? [tool] : selectedTools
    let showSensitive = tool == .mosaic && selectedTools.isEmpty
    styleBar.isHidden = bar.isHidden || (!showSensitive && active.allSatisfy { [.none, .mosaic, .blur, .spotlight, .redact].contains($0) })
    for case let swatch as ChromeButton in styleBar.arrangedSubviews {
      swatch.isHidden = showSensitive
    }
    sensitiveButton.isHidden = !showSensitive
    sensitiveStatus.isHidden = !showSensitive || sensitiveStatus.stringValue.isEmpty
    widthPicker.isEnabled = active.contains { ![.text, .number, .none, .mosaic, .blur, .spotlight].contains($0) }
    fontPicker.isEnabled = active.contains { $0 == .text || $0 == .number }
    widthPicker.isHidden = !widthPicker.isEnabled
    widthLabel.isHidden = widthPicker.isHidden
    fontPicker.isHidden = !fontPicker.isEnabled
    fontLabel.isHidden = fontPicker.isHidden
    dashToggle.isHidden = !active.contains { [Tool.rect, .roundedRect, .ellipse, .line, .arrow, .pen].contains($0) }
    doubleArrowToggle.isHidden = !active.contains(.arrow)
    dashToggle.state = style.dashed ? .on : .off
    doubleArrowToggle.state = style.doubleArrow ? .on : .off
    widthPicker.selectItem(withTitle: String(Int(style.lineWidth)))
    fontPicker.selectItem(withTitle: String(Int(style.fontSize)))
    placeToolbar()
  }

  @objc private func startSensitiveScan() {
    scanSensitive(using: SensitiveRedaction.detect)
  }

  func scanSensitive(using detect: @escaping @Sendable (CaptureRenderSnapshot) async throws -> [CGRect]) {
    guard !closed, scanID == nil, !isCompleting, !exportSession.isPending, let selection = sel else { return }
    commitText()
    let token = UUID()
    scanID = token
    let original = marks
    let snapshot = CaptureRenderSnapshot(source: cg, selection: selection, bounds: bounds, marks: marks)
    sensitiveButton.title = "识别中…"
    sensitiveButton.isEnabled = false
    sensitiveStatus.isHidden = true
    placeToolbar()
    scanDeadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(12)) } catch { return }
      guard let self, scanID == token else { return }
      cancelSensitiveScan()
      showScanStatus("超时，请缩小选区重试")
    }
    scanTask = Task { [weak self] in
      let result: Result<[CGRect], Error>
      do { result = .success(try await detect(snapshot)) } catch { result = .failure(error) }
      guard let self, !closed, scanID == token else { return }
      cancelSensitiveScan()
      guard sel == selection, marks == original else { return }
      switch result {
      case .success(let boxes) where !boxes.isEmpty && boxes.count <= ImportedContentLimits.maximumMarks - marks.count:
        checkpoint()
        reviewBoxes = boxes
        marks.append(contentsOf: boxes.map {
          Mark(tool: .redact, a: $0.origin, b: CGPoint(x: $0.maxX, y: $0.maxY), style: MarkStyle(color: .black))
        })
        selectedMark = nil
        needsDisplay = true
        showScanStatus("点按可移除误选")
      case .success(let boxes) where boxes.isEmpty:
        showScanStatus("未识别到手机号或邮箱")
      case .success, .failure(is SensitiveRedaction.ScanLimit):
        showScanStatus("匹配项过多，请缩小选区")
      case .failure:
        showScanStatus("识别失败，请重试")
      }
    }
  }

  private func showScanStatus(_ message: String) {
    sensitiveStatus.stringValue = message
    updateStyleBar()
    NSAccessibility.post(element: sensitiveStatus, notification: .valueChanged)
  }

  private func cancelSensitiveScan() {
    guard scanID != nil else { return }
    scanID = nil
    scanDeadline?.cancel()
    scanDeadline = nil
    scanTask?.cancel()
    scanTask = nil
    sensitiveButton.title = "识别并遮盖"
    sensitiveButton.isEnabled = true
    if !closed { placeToolbar() }
  }

  @discardableResult
  func removeReviewedRedaction(at point: CGPoint) -> Bool {
    guard let index = marks.lastIndex(where: {
      $0.tool == .redact && $0.boundingBox.contains(point) && reviewBoxes.contains($0.boundingBox)
    }) else { return false }
    checkpoint()
    marks.remove(at: index)
    selectedMark = nil
    needsDisplay = true
    return true
  }
  @objc private func changeColor(_ button: NSButton) {
    let colors: [String: NSColor] = [
      "红": .systemRed, "橙": .systemOrange, "黄": .systemYellow, "绿": .systemGreen, "蓝": .systemBlue,
      "紫": .systemPurple, "白": .white, "黑": .black,
    ]
    if let color = colors[button.identifier?.rawValue ?? ""] {
      changeSelectedStyle { $0.color = color }
    }
  }
  @objc private func changeWidth() {
    let value = CGFloat(Double(widthPicker.titleOfSelectedItem ?? "3") ?? 3)
    changeSelectedStyle { $0.lineWidth = value }
  }
  @objc private func changeFont() {
    let value = CGFloat(Double(fontPicker.titleOfSelectedItem ?? "18") ?? 18)
    changeSelectedStyle { $0.fontSize = value }
  }
  @objc private func changeDash() {
    let value = dashToggle.state == .on
    changeSelectedStyle { $0.dashed = value }
  }
  @objc private func changeDoubleArrow() {
    let value = doubleArrowToggle.state == .on
    changeSelectedStyle { $0.doubleArrow = value }
  }
  func selectAnnotation(at point: CGPoint, extending: Bool = false) {
    let index = annotationTarget(at: point)
    if extending, let index {
      if selectedMarks.contains(index) { selectedMarks.remove(index) } else { selectedMarks.insert(index) }
    } else if !extending {
      selectedMark = index
    }
    if let first = AnnotationSelection.validIndices(selectedMarks, in: marks).first { style = marks[first].style }
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }
  /// A toolbar color change should not also flatten different line widths or font sizes.
  private func changeSelectedStyle(_ change: (inout MarkStyle) -> Void) {
    cancelPendingCopy()
    change(&style)
    var changed = marks
    for index in AnnotationSelection.validIndices(selectedMarks, in: marks) { change(&changed[index].style) }
    if changed != marks {
      checkpoint()
      marks = changed
    }
    refreshTextEditorAppearance()
    updateStyleBar()
    needsDisplay = true
  }
  func applySelectedStyle(_ newStyle: MarkStyle) {
    cancelPendingCopy()
    style = newStyle
    let selected = AnnotationSelection.validIndices(selectedMarks, in: marks)
    if selected.contains(where: { marks[$0].style != newStyle }) {
      checkpoint()
      for index in selected { marks[index].style = newStyle }
    }
    refreshTextEditorAppearance()
    updateStyleBar()
    needsDisplay = true
  }
  func deleteSelectedMark() {
    let selected = AnnotationSelection.validIndices(selectedMarks, in: marks)
    guard !selected.isEmpty else { return }
    checkpoint()
    for index in selected.reversed() { marks.remove(at: index) }
    self.selectedMark = nil
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  override func selectAll(_ sender: Any?) {
    // Keep AppKit's field editor in charge while typing, even for menu-dispatched actions.
    if let editor = textEditor?.currentEditor() { editor.selectAll(sender); return }
    guard !closed, sel != nil else { return }
    selectedMarks = Set(marks.indices)
    if let first = marks.first { style = first.style }
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  func duplicateSelectedMarks() {
    guard !closed, textEditor == nil, let selection = sel else { return }
    let selected = AnnotationSelection.validIndices(selectedMarks, in: marks)
    guard !selected.isEmpty,
      marks.count <= ImportedContentLimits.maximumMarks - selected.count else { return }
    let existingPoints = marks.reduce(0) { $0 + $1.points.count }
    let copiedPoints = selected.reduce(0) { $0 + marks[$1].points.count }
    guard existingPoints <= ImportedContentLimits.maximumTotalPoints - copiedPoints else { return }
    let delta = AnnotationSelection.translation(CGPoint(x: 12, y: -12), for: selectedMarks,
      in: marks, within: selection)
    let copies = selected.map { marks[$0].translated(dx: delta.x, dy: delta.y) }
    checkpoint()
    let first = marks.count
    marks.append(contentsOf: copies)
    selectedMarks = Set(first..<marks.count)
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  func arrangeSelectedMarks(_ action: AnnotationSelection.Arrangement) {
    guard !closed, textEditor == nil else { return }
    let result = AnnotationSelection.arranged(marks, selected: selectedMarks, using: action)
    guard result != marks else { return }
    checkpoint()
    marks = result
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  func copySelectedStyle() {
    let selected = AnnotationSelection.validIndices(selectedMarks, in: marks)
    guard selected.count == 1, let first = selected.first else { return }
    // Private to this capture: copying a style must not overwrite the user's image clipboard.
    copiedAnnotationStyle = marks[first].style
  }

  func pasteSelectedStyle() {
    guard let copiedAnnotationStyle else { return }
    applySelectedStyle(copiedAnnotationStyle)
  }

  /// Right-clicking the quiet group outline or its empty interior keeps the group selected.
  /// Canvas blank-space cancellation remains separate from annotation context actions.
  @discardableResult
  func prepareAnnotationContext(at point: CGPoint) -> Bool {
    guard !closed, textEditor == nil, let selection = sel, selection.contains(point) else { return false }
    let hit = annotationTarget(at: point)
    let insideGroup = selectedMarks.count > 1
      && (AnnotationSelection.bounds(of: selectedMarks, in: marks)?.insetBy(dx: -3, dy: -3).contains(point) ?? false)
    guard hit != nil || insideGroup else { return false }
    if let hit, !selectedMarks.contains(hit) { selectedMark = hit }
    if let first = AnnotationSelection.validIndices(selectedMarks, in: marks).first { style = marks[first].style }
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
    return true
  }

  func annotationMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let count = AnnotationSelection.validIndices(selectedMarks, in: marks).count
    func item(_ title: String, id: String, key: String = "", enabled: Bool = true) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: #selector(annotationMenuAction(_:)), keyEquivalent: key)
      item.target = self
      item.representedObject = id
      item.isEnabled = enabled
      return item
    }
    menu.addItem(item("复制所选", id: "duplicate", key: "d", enabled: count > 0))
    menu.addItem(item("删除所选", id: "delete", enabled: count > 0))
    menu.addItem(.separator())
    menu.addItem(item("复制样式", id: "copyStyle", enabled: count == 1))
    menu.addItem(item("粘贴样式", id: "pasteStyle", enabled: count > 0 && copiedAnnotationStyle != nil))
    let align = NSMenuItem(title: "对齐与分布", action: nil, keyEquivalent: "")
    let submenu = NSMenu()
    submenu.autoenablesItems = false
    for action in AnnotationSelection.Arrangement.allCases {
      submenu.addItem(item(action.title, id: action.rawValue, enabled: count >= action.minimumCount))
    }
    align.submenu = submenu
    align.isEnabled = count >= 2
    menu.addItem(align)
    return menu
  }

  @objc private func annotationMenuAction(_ sender: NSMenuItem) {
    switch sender.representedObject as? String {
    case "duplicate": duplicateSelectedMarks()
    case "delete": deleteSelectedMark()
    case "copyStyle": copySelectedStyle()
    case "pasteStyle": pasteSelectedStyle()
    case let value?:
      if let action = AnnotationSelection.Arrangement(rawValue: value) { arrangeSelectedMarks(action) }
    case nil: break
    }
  }
  private func placeToolbar() {
    guard let selection = sel else { return }
    ensureEditorBuilt()
    let size = bar.fittingSize
    let styleSize = styleBar.fittingSize
    let styleHeight = styleBar.isHidden ? 0 : styleSize.height + ChromeMetrics.toolbarSpacing
    let groupSize = CGSize(width: max(size.width, styleBar.isHidden ? 0 : styleSize.width),
      height: size.height + styleHeight)
    let available = externalToolbarHost?.bounds ?? bounds
    let group: CGRect
    if externalToolbarHost != nil {
      group = CGRect(x: max(0, (available.width - groupSize.width) / 2),
        y: max(0, (available.height - groupSize.height) / 2), width: groupSize.width, height: groupSize.height)
    } else {
      group = ChromeGeometry.toolbarFrame(size: groupSize, selection: selection, bounds: bounds)
    }
    bar.frame = CGRect(x: group.minX, y: group.maxY - size.height, width: size.width, height: size.height)
    styleBar.frame = CGRect(
      x: max(0, min(group.minX, available.maxX - styleSize.width)),
      y: max(0, group.minY), width: styleSize.width,
      height: styleSize.height)
    window?.invalidateCursorRects(for: self)
  }
  @objc private func tap(_ button: NSButton) {
    commitText()
    window?.makeFirstResponder(self)
    let id = button.identifier?.rawValue ?? ""
    if let newTool = Tool(rawValue: id) {
      selectTool(newTool)
      return
    }
    if id == "picker" {
      selectColorPicker()
      return
    }
    defer {
      button.state = .off
      button.needsDisplay = true
    }
    switch id {
    case "undo": undoMark()
    case "redo": redoMark()
    case "delete": deleteSelectedMark()
    case "copy": copyImage()
    case "pin": pin()
    case "ocr": performOCR()
    case "save": save()
    case "project": saveProject()
    case "cancel": finish()
    default: break
    }
  }

  private func selectColorPicker() {
    cancelPendingCopy()
    tool = .none
    updateTrackingAreas()
    isColorPicking = true
    selectedMark = nil
    for button in toolbarButtons {
      button.state = button.identifier?.rawValue == "picker" ? .on : .off
      button.needsDisplay = true
    }
    updateStyleBar()
    window?.invalidateCursorRects(for: self)
    needsDisplay = true
  }

  private func copyColor(at point: CGPoint) {
    guard let sample = ScreenColorSampler.sample(cg, at: point, in: bounds) else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(sample.hex, forType: .string)
    Feedback.show("已复制 \(sample.hex)")
    needsDisplay = true
  }

  private func beginText(at point: CGPoint, editing index: Int? = nil) {
    guard let selection = sel else { return }
    cancelPendingCopy()
    let height = textLineHeight + ChromeMetrics.textVerticalPadding * 2
    let editor = InlineTextField(
      frame: CGRect(
        x: max(selection.minX, point.x - ChromeMetrics.textHorizontalPadding),
        y: max(selection.minY, min(
          point.y - ChromeMetrics.textVerticalPadding, selection.maxY - height)), width: 72,
        height: height))
    editor.isBezeled = false
    editor.isBordered = false
    editor.drawsBackground = false
    editor.backgroundColor = .clear
    editor.focusRingType = .none
    editor.alignment = .left
    editor.maximumNumberOfLines = 1
    editor.cell?.usesSingleLineMode = true
    editor.cell?.isScrollable = true
    editor.cell?.lineBreakMode = .byClipping
    editor.delegate = self
    editor.target = self
    editor.action = #selector(textCommitted)
    editor.onFontSizeStep = { [weak self] steps in self?.stepTextFont(by: steps) }
    editor.setAccessibilityLabel("截图文字")
    textEditor = editor
    editingTextIndex = index
    if let index { editor.stringValue = marks[index].text }
    addSubview(editor)
    refreshTextEditorAppearance()
    window?.makeFirstResponder(editor)
    // NSTextField edits through the window's shared NSTextView. Refresh again after focus
    // so the active caret and its typing attributes match the chosen annotation style.
    (editor.currentEditor() as? NSTextView)?.allowsUndo = true
    refreshTextEditorAppearance()
  }

  private var textLineHeight: CGFloat {
    let font = NSFont.systemFont(ofSize: style.fontSize, weight: .semibold)
    return ceil(font.ascender - font.descender + font.leading)
  }

  private func refreshTextEditorAppearance() {
    guard let editor = textEditor, let selection = sel else { return }
    let font = NSFont.systemFont(ofSize: style.fontSize, weight: .semibold)
    editor.font = font
    editor.textColor = style.color
    editor.placeholderString = nil
    if let fieldEditor = editor.currentEditor() as? NSTextView {
      let attributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: style.color,
      ]
      if !fieldEditor.string.isEmpty {
        fieldEditor.textStorage?.addAttributes(
          attributes, range: NSRange(location: 0, length: fieldEditor.string.utf16.count))
      }
      var typingAttributes = fieldEditor.typingAttributes
      typingAttributes.merge(attributes) { _, chosen in chosen }
      fieldEditor.typingAttributes = typingAttributes
      fieldEditor.font = font
      fieldEditor.textColor = style.color
    }
    let measuredText = editor.stringValue.isEmpty ? "M" : editor.stringValue
    let measuredWidth = ceil((measuredText as NSString).size(withAttributes: [.font: font]).width)
      + ChromeMetrics.textHorizontalPadding * 2
    let maxWidth = max(28, selection.maxX - editor.frame.minX)
    editor.frame.size = CGSize(
      width: min(maxWidth, max(44, measuredWidth)),
      height: textLineHeight + ChromeMetrics.textVerticalPadding * 2)
    // Clamp to the crop without losing the insertion anchor: enlarging text near an
    // edge, then shrinking it, should return the caret to its original position.
    let preferredY = (editor as? InlineTextField)?.preferredOrigin.y ?? editor.frame.minY
    editor.frame.origin.y = max(selection.minY, min(preferredY, selection.maxY - editor.frame.height))
    editor.needsDisplay = true
  }

  func controlTextDidChange(_ notification: Notification) {
    cancelPendingCopy()
    refreshTextEditorAppearance()
  }

  private func stepTextFont(by steps: Int) {
    guard steps != 0 else { return }
    let sizes = ChromeMetrics.annotationFontSizes
    for _ in 0..<abs(steps) {
      if steps > 0, let larger = sizes.first(where: { $0 > style.fontSize }) {
        style.fontSize = larger
      } else if steps < 0, let smaller = sizes.last(where: { $0 < style.fontSize }) {
        style.fontSize = smaller
      }
    }
    applySelectedStyle(style)
    if let textEditor { window?.makeFirstResponder(textEditor) }
  }
  @objc private func textCommitted() {
    commitText()
    window?.makeFirstResponder(self)
  }
  private func commitText() {
    guard let editor = textEditor else { return }
    if let index = editingTextIndex, marks.indices.contains(index) {
      if editor.stringValue != marks[index].text {
        checkpoint()
        if editor.stringValue.isEmpty {
          marks.remove(at: index)
          selectedMark = nil
        } else {
          marks[index].text = editor.stringValue
        }
      }
    } else if !editor.stringValue.isEmpty {
      checkpoint()
      marks.append(
        Mark(
          tool: .text,
          a: (editor as? InlineTextField)?.annotationOrigin ?? editor.frame.origin,
          b: (editor as? InlineTextField)?.annotationOrigin ?? editor.frame.origin,
          text: editor.stringValue,
          style: style))
    }
    editor.removeFromSuperview()
    textEditor = nil
    editingTextIndex = nil
    needsDisplay = true
  }
  func undoMark() {
    cancelPendingCopy()
    if undoStates.isEmpty, !undoHistoryWasTruncated, !marks.isEmpty {
      // Also support externally supplied marks (fixtures/imported annotations).
      var prior = marks
      prior.removeLast()
      appendUndoState(EditState(selection: sel, marks: prior))
    }
    guard let previous = undoStates.popLast() else { return }
    redoStates.append(EditState(selection: sel, marks: marks))
    sel = previous.selection
    marks = previous.marks
    selectedMark = nil
    bar.isHidden = sel == nil
    updateStyleBar()
    needsDisplay = true
  }
  func redoMark() {
    cancelPendingCopy()
    guard let next = redoStates.popLast() else { return }
    appendUndoState(EditState(selection: sel, marks: marks))
    sel = next.selection
    marks = next.marks
    selectedMark = nil
    bar.isHidden = sel == nil
    updateStyleBar()
    needsDisplay = true
  }
  private func checkpoint() {
    // Keyboard nudge, exact crop size, delete and toolbar style actions do not necessarily
    // pass through the canvas's mouseDown. Never finish copying their earlier snapshot.
    cancelPendingCopy()
    appendUndoState(EditState(selection: sel, marks: marks))
    redoStates.removeAll()
  }

  /// All edits, including completed pointer gestures and redo, share the same memory budget.
  /// Keep redo invalidation at the call site: an unchanged/cancelled drag is not a new edit.
  private func appendUndoState(_ state: EditState) {
    undoStates.append(state)
    if undoStates.count > Self.historyLimit {
      undoStates.removeFirst(undoStates.count - Self.historyLimit)
      // At a truncated boundary, synthesizing an "imported mark" undo would delete content
      // instead of restoring an actual snapshot. Stop here, while keeping genuine redo intact.
      undoHistoryWasTruncated = true
    }
  }

  func rendered() -> CGImage? {
    commitText()
    guard let sel else { return nil }
    return CaptureRenderer.render(source: cg, selection: sel, bounds: bounds, marks: marks)
  }
  private func deliverySnapshot() -> CaptureRenderSnapshot? {
    commitText()
    guard let selection = sel else { return nil }
    return CaptureRenderSnapshot(source: cg, selection: selection, bounds: bounds, marks: marks)
  }
  func output() -> NSImage? {
    guard let rendered = rendered(), let sel else { return nil }
    return NSImage(cgImage: rendered, size: sel.size)
  }
  func finish() {
    guard !closed else { return }
    closed = true
    panelIndexTask?.cancel()
    cancelPendingCopy()
    HoverHelp.dismissAll()
    done()
  }
  /// Controller-driven cancellation must invalidate peer views as well as hide them.
  func invalidateCapture() {
    closed = true
    panelIndexTask?.cancel()
    cancelPendingCopy()
    HoverHelp.dismissAll()
  }
  func copyImage() {
    guard !closed, scanID == nil, !isCompleting, !exportSession.isPending else { return }
    let startedAt = DispatchTime.now().uptimeNanoseconds
    // Only freeze editor state on the main actor. Cropping, effects, text rendering and TIFF
    // encoding run off the UI thread; no view or mutable editor state crosses that boundary.
    guard let snapshot = deliverySnapshot() else { return }
    let selection = snapshot.selection
    isCompleting = true
    copyStartedAt = startedAt
    copyStage = .rendering
    copyStageStartedAt = startedAt
    let token = UUID()
    copyGeneration = token
    let render = renderCopy
    let prepare = prepareCopy
    Self.copyLog.info("Copy started stage=rendering")
    copyTimeoutTask = Task { [weak self, copyTimeoutNanoseconds] in
      do { try await Task.sleep(nanoseconds: copyTimeoutNanoseconds) } catch { return }
      guard let self, !closed, copyGeneration == token, isCompleting else { return }
      // A native encoder/filter may ignore cancellation. Unlock the editor without accepting
      // its eventual result; ImageDelivery still counts that native job against its limit.
      finishCopyTiming(.timeout)
      copyGeneration = UUID()
      copyTask?.cancel()
      copyTask = nil
      isCompleting = false
      showCopyFailure(timedOut: true)
    }
    copyTask = Task { [weak self] in
      let result = await render(snapshot)
      guard let rendered = result else {
        guard let self, !Task.isCancelled, !closed, copyGeneration == token else { return }
        failCopy()
        return
      }
      do {
        guard let self, !Task.isCancelled, !closed, copyGeneration == token else { return }
        advanceCopyStage(to: .encoding)
      }
      let data = await prepare(rendered)
      guard let self, !Task.isCancelled, !closed, copyGeneration == token else { return }
      copyTask = nil
      guard let data else { failCopy(); return }
      advanceCopyStage(to: .committing)
      let committed = commitCopy(data)
      // Even synchronous OS calls or completion hooks can reenter AppKit. A cancellation or
      // replacement selection during commit must not close or publish effects for that new UI.
      guard !Task.isCancelled, !closed, copyGeneration == token else { return }
      guard committed else { failCopy(); return }
      // All effects remain on the main actor, after the cancellation/generation check.
      advanceCopyStage(to: .completing)
      onImageCompleted(rendered)
      guard !closed, copyGeneration == token else { return }
      recordCopy(rendered)
      guard !closed, copyGeneration == token else { return }
      onSelectionCommitted(selection)
      guard !closed, copyGeneration == token else { return }
      rememberCapture(rendered, snapshot: snapshot)
      finishCopyTiming(.success)
      finish()
    }
  }
  private func failCopy() {
    finishCopyTiming(.failure)
    copyTask = nil
    isCompleting = false
    showCopyFailure()
  }
  private func showCopyFailure(timedOut: Bool = false) {
    if let reportCopyFailure { reportCopyFailure() }
    else {
      FeedbackNotice.shared.show(timedOut ? "复制耗时过长，选区已保留，请重试"
        : "复制失败，选区已保留，请重试", above: window)
    }
  }
  private func advanceCopyStage(to stage: CopyStage) {
    let now = DispatchTime.now().uptimeNanoseconds
    let elapsed = Double(now - copyStageStartedAt) / 1_000_000
    Self.copyLog.info("Copy stage=\(self.copyStage.rawValue, privacy: .public) milliseconds=\(elapsed) next=\(stage.rawValue, privacy: .public)")
    copyStage = stage
    copyStageStartedAt = now
  }
  private func finishCopyTiming(_ outcome: DiagnosticOutcome) {
    guard let startedAt = copyStartedAt else { return }
    copyStartedAt = nil
    copyTimeoutTask?.cancel()
    copyTimeoutTask = nil
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
    // Fixed stage names and timing only. Never log pixels, annotations, clipboard contents,
    // window titles, paths or free-form error payloads.
    if outcome == .failure || outcome == .timeout || elapsed > 250 {
      Self.copyLog.notice("Copy finished outcome=\(outcome.rawValue, privacy: .public) stage=\(self.copyStage.rawValue, privacy: .public) milliseconds=\(elapsed)")
    } else {
      Self.copyLog.info("Copy finished outcome=\(outcome.rawValue, privacy: .public) stage=\(self.copyStage.rawValue, privacy: .public) milliseconds=\(elapsed)")
    }
    copyPerformance.record(.copy, startedAt: startedAt, outcome: outcome,
      code: outcome == .success ? nil : outcome == .timeout ? .operationTimeout
        : outcome == .cancelled ? .cancelled : .copyFailed)
  }
  private func cancelPendingCopy() {
    cancelSensitiveScan()
    exportSession.cancel()
    copyGeneration = UUID()
    copyTask?.cancel()
    copyTask = nil
    isCompleting = false
    finishCopyTiming(.cancelled)
  }
  /// Command-C is normally consumed by the application's standard Edit menu before `keyDown`.
  /// Participating in AppKit's responder chain keeps canvas copy and text-field copy unambiguous.
  @objc func copy(_ sender: Any?) { copyImage() }
  private func rememberCapture(_ rendered: CGImage, snapshot: CaptureRenderSnapshot) {
    guard mode == .capture else { return }
    // Reentrant AppKit callbacks or a slow encoder can change the canvas after
    // dispatch. Reopening must reflect the exact pixels and covers delivered.
    RecentCapture.shared.remember(rendered: rendered, source: snapshot.source,
      selection: snapshot.selection, bounds: snapshot.bounds, marks: snapshot.marks.map(\.mark))
  }
  func pin() {
    guard !closed, scanID == nil, !exportSession.isPending, let snapshot = deliverySnapshot(),
      let rendered = snapshot.render() else { return }
    let selection = snapshot.selection
    let origin = window?.convertPoint(toScreen: convert(selection.origin, to: nil)) ?? NSEvent.mouseLocation
    let output = NSImage(cgImage: rendered, size: selection.size)
    onImageCompleted(rendered)
    rememberCapture(rendered, snapshot: snapshot)
    HistoryStore.shared.record(image: rendered)
    onSelectionCommitted(selection)
    finish()
    Pin.show(output, size: selection.size, origin: origin)
  }
  func performOCR() {
    guard !closed, scanID == nil, !exportSession.isPending, let rendered = rendered() else { return }
    onImageCompleted(rendered)
    let historyID = HistoryStore.shared.record(image: rendered, kind: .ocr)
    if let sel { onSelectionCommitted(sel) }
    // Critical ordering: close the screenSaver-level window BEFORE any OCR/UI.
    finish()
    if usesDefaultRecognizer {
      OCRFlow.shared.start(rendered, historyEntryID: historyID)
    } else {
      // Keep injected recognizers deterministic in tests and integrations.
      recognize(rendered)
    }
  }
  func save() {
    guard !closed, scanID == nil, !isCompleting, !exportSession.isPending,
      let snapshot = deliverySnapshot(), let rendered = snapshot.render() else { return }
    exportSession.begin(.png(rendered), completed: { [weak self] in
      guard let self, !closed else { return }
      onImageCompleted(rendered)
      HistoryStore.shared.record(image: rendered)
      rememberCapture(rendered, snapshot: snapshot)
      onSelectionCommitted(snapshot.selection)
      finish()
    }, failed: { Feedback.show("保存失败，选区已保留，请重试") })
  }
  func saveProject() {
    guard !closed, scanID == nil, !isCompleting, !exportSession.isPending else { return }
    commitText()
    guard let selection = sel else { return }
    let manifest = ScreenPinProjectManifest(
      canvasWidth: bounds.width, canvasHeight: bounds.height,
      selection: RectSnapshot(selection), marks: marks.map(MarkSnapshot.init))
    exportSession.begin(.project(cg, manifest), completed: { [weak self] in
      guard let self, !closed else { return }
      onSelectionCommitted(selection)
      finish()
    }, failed: { Feedback.show("项目保存失败，编辑内容已保留，请重试") })
  }
  override func cancelOperation(_ sender: Any?) { finish() }
  override func keyDown(with event: NSEvent) {
    guard !closed else { return }
    let key = event.charactersIgnoringModifiers?.lowercased()
    if (123...126).contains(event.keyCode) {
      nudge(
        keyCode: event.keyCode, fast: event.modifierFlags.contains(.shift),
        resize: event.modifierFlags.contains(.option))
      return
    }
    if event.modifierFlags.contains(.command) {
      switch key {
      case "z": event.modifierFlags.contains(.shift) ? redoMark() : undoMark()
      case "s": save()
      case "o": performOCR()
      case "c": copyImage()
      case "a": selectAll(nil)
      case "d": duplicateSelectedMarks()
      default: super.keyDown(with: event)
      }
    } else {
      let tools: [String: Tool] = [
        "v": .none, "r": .rect, "e": .ellipse, "a": .arrow, "p": .pen, "n": .number, "t": .text,
        "b": .mosaic, "u": .blur, "l": .line, "h": .highlighter, "s": .spotlight,
      ]
      if let key, let selected = tools[key] {
        selectTool(selected)
        return
      }
      if key == "i" {
        selectColorPicker()
        return
      }
      switch event.keyCode {
      case 53: finish()
      case 36, 76: copyImage()
      case 49:
        guard textEditor == nil, !event.isARepeat else { return }
        if case .selecting(var gesture) = drag {
          gesture.isPanning = true
          drag = .selecting(gesture)
        } else if drag == nil {
          pin()
        }
      case 51, 117: deleteSelectedMark()
      default: super.keyDown(with: event)
      }
    }
  }

  override func keyUp(with event: NSEvent) {
    if event.keyCode == 49, case .selecting(var gesture) = drag, gesture.isPanning {
      gesture.isPanning = false
      drag = .selecting(gesture)
      return
    }
    super.keyUp(with: event)
  }
}
