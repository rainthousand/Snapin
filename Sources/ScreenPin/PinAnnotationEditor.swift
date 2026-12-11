import AppKit

/// The base is the visible image at the first pin edit, including any flattened
/// redactions. Only strokes drawn on the pin are retained as editable vectors.
struct PinAnnotationDocument {
  let base: CGImage
  var marks: [Mark]
}

struct PinAnnotationResult {
  let image: NSImage
  let document: PinAnnotationDocument
}

private final class PinAnnotationPalette: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

@MainActor
final class PinAnnotationEditor: NSView {
  private let baseImage: NSImage
  private let originalMarks: [Mark]
  private var document: PinAnnotationDocument
  private var completion: ((PinAnnotationResult?) -> Void)?
  private var tool: Tool
  private var selected: Int?
  private var undoStack: [[Mark]] = []
  private var redoStack: [[Mark]] = []
  private var palette: NSPanel?
  private var toolButtons: [Tool: NSButton] = [:]
  private var renderTask: Task<Void, Never>?

  private struct Sides: OptionSet {
    let rawValue: Int
    static let left = Sides(rawValue: 1), right = Sides(rawValue: 2)
    static let bottom = Sides(rawValue: 4), top = Sides(rawValue: 8)
  }
  private enum Action {
    case create, resize(Sides), move, endpoint(start: Bool)
  }
  private struct Gesture {
    let start: CGPoint
    let before: [Mark]
    let index: Int
    let action: Action
  }
  private var gesture: Gesture?

  init?(image: NSImage, document: PinAnnotationDocument?, tool: Tool,
        completion: @escaping (PinAnnotationResult?) -> Void) {
    guard tool == .rect || tool == .arrow, image.size.width > 0, image.size.height > 0,
      let base = document?.base ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { return nil }
    self.document = document ?? PinAnnotationDocument(base: base, marks: [])
    self.originalMarks = document?.marks ?? []
    self.baseImage = NSImage(cgImage: base, size: image.size)
    self.completion = completion
    self.tool = tool
    super.init(frame: CGRect(origin: .zero, size: image.size))
    setAccessibilityLabel("贴图标注")
  }
  required init?(coder: NSCoder) { nil }
  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

  func attach(to pin: NSView) {
    guard let parent = pin.window else { return }
    frame = pin.bounds
    bounds = CGRect(origin: .zero, size: baseImage.size)
    pin.addSubview(self, positioned: .above, relativeTo: nil)
    parent.makeFirstResponder(self)
    if parent.isVisible { showPalette(attachedTo: parent) }
  }

  func selectTool(_ value: Tool) {
    guard value == .rect || value == .arrow, renderTask == nil else { return }
    tool = value
    for (kind, button) in toolButtons { button.state = kind == value ? .on : .off }
  }

  private func showPalette(attachedTo parent: NSWindow) {
    let row = NSStackView()
    row.orientation = .horizontal
    row.spacing = 3
    row.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
    for (icon, name, action, kind) in [
      ("rectangle", "矩形 (R)", #selector(useRectangle), Tool.rect),
      ("arrow.up.right", "箭头 (A)", #selector(useArrow), Tool.arrow),
      ("xmark", "取消 (Esc)", #selector(cancel), Tool.none),
      ("checkmark", "完成 (Return)", #selector(apply), Tool.none)
    ] {
      let button = NSButton(image: NSImage(systemSymbolName: icon, accessibilityDescription: name)!,
        target: self, action: action)
      button.bezelStyle = .texturedRounded
      button.imagePosition = .imageOnly
      button.toolTip = name
      button.setAccessibilityLabel(name)
      if kind != .none {
        button.setButtonType(.pushOnPushOff)
        toolButtons[kind] = button
      }
      row.addArrangedSubview(button)
    }
    selectTool(tool)
    let size = row.fittingSize
    let area = parent.screen?.visibleFrame ?? parent.frame
    let visible = parent.frame.intersection(area)
    let origin = CGPoint(x: min(max(area.minX, visible.midX - size.width / 2), area.maxX - size.width),
      y: visible.minY >= area.minY + size.height + 6 ? visible.minY - size.height - 6 :
        min(area.maxY - size.height, visible.maxY + 6))
    let panel = PinAnnotationPalette(contentRect: CGRect(origin: origin, size: size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    let background = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
    background.material = .popover
    background.state = .active
    background.wantsLayer = true
    background.layer?.cornerRadius = 9
    background.layer?.masksToBounds = true
    row.frame = background.bounds
    background.addSubview(row)
    panel.contentView = background
    palette = panel
    parent.addChildWindow(panel, ordered: .above)
  }
  @objc private func useRectangle() { selectTool(.rect) }
  @objc private func useArrow() { selectTool(.arrow) }

  override func draw(_ dirtyRect: NSRect) {
    baseImage.draw(in: bounds)
    for mark in document.marks { CaptureRenderer.draw(mark) }
  }

  private func point(_ event: NSEvent) -> CGPoint {
    let p = convert(event.locationInWindow, from: nil)
    return CGPoint(x: min(max(bounds.minX, p.x), bounds.maxX),
      y: min(max(bounds.minY, p.y), bounds.maxY))
  }
  private var pointsPerScreenPoint: CGFloat { bounds.width / max(1, frame.width) }

  private func target(at p: CGPoint) -> (Int, Action)? {
    let reach = 7 * pointsPerScreenPoint
    for (i, mark) in document.marks.enumerated().reversed() {
      if mark.tool == .arrow {
        let a = hypot(p.x - mark.a.x, p.y - mark.a.y), b = hypot(p.x - mark.b.x, p.y - mark.b.y)
        if min(a, b) <= reach { return (i, .endpoint(start: a < b)) }
        if mark.hitTest(p, tolerance: reach) { return (i, .move) }
      } else {
        let box = mark.boundingBox
        guard box.insetBy(dx: -reach, dy: -reach).contains(p) else { continue }
        var sides: Sides = []
        let left = abs(p.x - box.minX), right = abs(p.x - box.maxX)
        let bottom = abs(p.y - box.minY), top = abs(p.y - box.maxY)
        if min(left, right) <= reach { sides.insert(left <= right ? .left : .right) }
        if min(bottom, top) <= reach { sides.insert(bottom <= top ? .bottom : .top) }
        if !sides.isEmpty { return (i, .resize(sides)) }
      }
    }
    return nil
  }
  override func mouseDown(with event: NSEvent) {
    guard renderTask == nil else { return }
    window?.makeFirstResponder(self)
    let p = point(event)
    let (index, action) = target(at: p) ?? (document.marks.count, .create)
    gesture = Gesture(start: p, before: document.marks, index: index, action: action)
    selected = index
  }
  override func mouseDragged(with event: NSEvent) {
    guard let g = gesture else { return }
    let p = point(event)
    let dx = p.x - g.start.x, dy = p.y - g.start.y
    switch g.action {
    case .create:
      let mark = Mark(tool: tool, a: g.start, b: p)
      let minimum = 2 * pointsPerScreenPoint
      let valid = tool == .arrow ? hypot(dx, dy) >= minimum : min(abs(dx), abs(dy)) >= minimum
      document.marks = valid ? g.before + [mark] : g.before
    case .move:
      let delta = AnnotationSelection.translation(CGPoint(x: dx, y: dy), for: [g.index],
        in: g.before, within: bounds)
      document.marks[g.index] = g.before[g.index].translated(dx: delta.x, dy: delta.y)
    case .endpoint(let start):
      var m = g.before[g.index]
      let anchor = start ? m.a : m.b
      let end = CGPoint(x: min(max(0, anchor.x + dx), bounds.maxX),
        y: min(max(0, anchor.y + dy), bounds.maxY))
      if start { m.a = end } else { m.b = end }
      document.marks[g.index] = m
    case .resize(let sides):
      let original = g.before[g.index], box = original.boundingBox
      let minX = sides.contains(.left) ? min(max(0, box.minX + dx), box.maxX - min(1, box.width)) : box.minX
      let maxX = sides.contains(.right) ? max(min(bounds.maxX, box.maxX + dx), box.minX + min(1, box.width)) : box.maxX
      let minY = sides.contains(.bottom) ? min(max(0, box.minY + dy), box.maxY - min(1, box.height)) : box.minY
      let maxY = sides.contains(.top) ? max(min(bounds.maxY, box.maxY + dy), box.minY + min(1, box.height)) : box.maxY
      document.marks[g.index] = original.resized(to: CGRect(x: minX, y: minY,
        width: maxX - minX, height: maxY - minY))
    }
    needsDisplay = true
  }
  override func mouseUp(with event: NSEvent) {
    guard let gesture else { return }
    mouseDragged(with: event)
    self.gesture = nil
    if gesture.before != document.marks { checkpoint(gesture.before) }
  }
  private func checkpoint(_ previous: [Mark]) {
    undoStack.append(previous)
    if undoStack.count > 100 { undoStack.removeFirst() }
    redoStack.removeAll()
  }
  @objc func undo() {
    guard renderTask == nil, gesture == nil, let previous = undoStack.popLast() else { return }
    redoStack.append(document.marks)
    document.marks = previous
    selected = nil
    needsDisplay = true
  }
  @objc func redo() {
    guard renderTask == nil, gesture == nil, let next = redoStack.popLast() else { return }
    undoStack.append(document.marks)
    document.marks = next
    selected = nil
    needsDisplay = true
  }
  override func keyDown(with event: NSEvent) {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if modifiers == [.command] && event.charactersIgnoringModifiers?.lowercased() == "z" { undo(); return }
    if modifiers == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "z" { redo(); return }
    guard modifiers.isDisjoint(with: [.command, .control, .option]) else { return }
    switch event.keyCode {
    case 53: cancel()
    case 36, 76: apply()
    case 51, 117:
      if renderTask == nil, gesture == nil, let selected, document.marks.indices.contains(selected) {
        checkpoint(document.marks)
        document.marks.remove(at: selected)
        self.selected = nil
        needsDisplay = true
      }
    default:
      switch event.charactersIgnoringModifiers?.lowercased() {
      case "r": selectTool(.rect)
      case "a": selectTool(.arrow)
      default: break
      }
    }
  }
  override func cancelOperation(_ sender: Any?) { cancel() }
  // Keep active edit gestures local: an unhandled scroll must not zoom the pin beneath this canvas.
  override func scrollWheel(with event: NSEvent) {}
  override func magnify(with event: NSEvent) {}
  override func rightMouseDown(with event: NSEvent) {}

  @objc func apply() {
    guard completion != nil, let parent = window, renderTask == nil, gesture == nil else { return }
    // Keep the existing pixels and their Live Text analysis when nothing changed.
    guard document.marks != originalMarks else { cancel(); return }
    let snapshot = CaptureRenderSnapshot(source: document.base, selection: bounds, bounds: bounds,
      marks: document.marks)
    renderTask = Task { [weak self, weak parent] in
      do {
        let pixels = try await ImageDelivery.prepareValue {
          guard let result = snapshot.render() else { throw ImageDeliveryError.encodingFailed }
          return result
        }
        guard let self, let parent, window === parent, !Task.isCancelled else { return }
        let result = PinAnnotationResult(image: NSImage(cgImage: pixels, size: baseImage.size), document: document)
        let notify = completion
        dismiss()
        notify?(result)
      } catch {
        guard let self, !Task.isCancelled, window != nil else { return }
        renderTask = nil
        Feedback.show("标注暂未应用，请重试")
      }
    }
  }
  @objc func cancel() {
    let notify = completion
    dismiss()
    notify?(nil)
  }
  func dismiss() {
    completion = nil
    renderTask?.cancel()
    renderTask = nil
    if let palette {
      palette.parent?.removeChildWindow(palette)
      palette.orderOut(nil)
      palette.close()
      self.palette = nil
    }
    removeFromSuperview()
  }
}
