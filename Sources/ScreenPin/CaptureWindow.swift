import AppKit
import OSLog

/// Borderless NSWindow rejects key status by default. The selection surface
/// must explicitly accept it, otherwise Escape/Enter and focus routing fail.
@MainActor
final class CaptureWindow: NSWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    // The real first responder while an NSTextField is being edited is AppKit's shared
    // NSTextView field editor. Keep text editing ahead of the capture surface's own Command-C
    // and Command-Z shortcuts, then fall back to the normal responder chain outside editing.
    if let editor = firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable,
      routeTextEditingShortcut(event, to: editor)
    {
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  init(screenFrame: NSRect, overlay: NSView) {
    super.init(
      contentRect: screenFrame, styleMask: .borderless,
      backing: .buffered, defer: false)
    title = "Snapin 截图"
    isReleasedWhenClosed = false
    backgroundColor = .black
    isOpaque = true
    hasShadow = false
    level = .screenSaver
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    overlay.frame = NSRect(origin: .zero, size: screenFrame.size)
    overlay.autoresizingMask = [.width, .height]
    contentView = overlay
    setFrame(screenFrame, display: false)
  }

  func present() {
    NSApp.activate(ignoringOtherApps: true)
    // Activation can be asynchronous for accessory/menu-bar applications.
    // Explicit ordering makes the surface visible even before it completes.
    orderFrontRegardless()
    makeKeyAndOrderFront(nil)
    if let contentView { makeFirstResponder(contentView) }
    let logger = Logger(subsystem: "local.screenpin.app", category: "CaptureWindow")
    logger.info(
      "Capture surface presented: visible=\(self.isVisible) key=\(self.isKeyWindow) width=\(self.frame.width) height=\(self.frame.height)"
    )
  }

  private func routeTextEditingShortcut(_ event: NSEvent, to editor: NSTextView) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard modifiers == [.command] || modifiers == [.command, .shift],
      let key = event.charactersIgnoringModifiers?.lowercased()
    else { return false }
    switch (key, modifiers.contains(.shift)) {
    case ("a", false): editor.selectAll(nil)
    case ("c", false): editor.copy(nil)
    case ("x", false):
      editor.breakUndoCoalescing()
      editor.cut(nil)
    case ("v", false):
      editor.breakUndoCoalescing()
      editor.paste(nil)
    case ("z", false): editor.undoManager?.undo()
    case ("z", true): editor.undoManager?.redo()
    default: return false
    }
    return true
  }
}
