import AppKit

/// Shared metrics for compact toolbar help. Kept separate from the window code so
/// placement behavior can be regression-tested without displaying a window.
enum HoverHelpLayout {
  static let delay: TimeInterval = 0.5
  /// Capture windows intentionally live at `.screenSaver` so they cover every app.
  /// Help must be one level higher or it is rendered correctly but remains hidden
  /// behind the capture overlay.
  static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
  static let gap: CGFloat = 8
  static let screenInset: CGFloat = 8
  static let horizontalPadding: CGFloat = 10
  static let verticalPadding: CGFloat = 7
  static let maximumTextWidth: CGFloat = 240

  static func panelFrame(anchor: CGRect, contentSize: CGSize, visibleFrame: CGRect) -> CGRect {
    let size = CGSize(
      width: min(contentSize.width + horizontalPadding * 2, maximumTextWidth + horizontalPadding * 2),
      height: contentSize.height + verticalPadding * 2)
    let available = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
    var origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - gap)
    if origin.y < available.minY {
      origin.y = anchor.maxY + gap
    }
    origin.x = min(max(origin.x, available.minX), max(available.minX, available.maxX - size.width))
    origin.y = min(max(origin.y, available.minY), max(available.minY, available.maxY - size.height))
    return CGRect(origin: origin, size: size)
  }
}

/// A tooltip window that never participates in focus, keyboard navigation, or hit testing.
@MainActor
final class HoverHelpPanel: NSPanel {
  private let label = NSTextField(labelWithString: "")

  init() {
    super.init(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    level = HoverHelpLayout.windowLevel
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    animationBehavior = .none

    let effect = NSVisualEffectView()
    effect.material = .popover
    effect.blendingMode = .behindWindow
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = ChromeMetrics.controlRadius
    effect.layer?.cornerCurve = .continuous
    effect.layer?.masksToBounds = true
    effect.layer?.borderWidth = 0.5
    effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor

    label.font = .systemFont(ofSize: 12, weight: .medium)
    label.textColor = .labelColor
    label.alignment = .center
    // Hover help is intentionally a compact function label. Rich guidance and
    // shortcuts remain available through each button's accessibility help.
    label.maximumNumberOfLines = 1
    label.lineBreakMode = .byTruncatingTail
    label.translatesAutoresizingMaskIntoConstraints = false
    effect.addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: HoverHelpLayout.horizontalPadding),
      label.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -HoverHelpLayout.horizontalPadding),
      label.topAnchor.constraint(equalTo: effect.topAnchor, constant: HoverHelpLayout.verticalPadding),
      label.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -HoverHelpLayout.verticalPadding),
      label.widthAnchor.constraint(lessThanOrEqualToConstant: HoverHelpLayout.maximumTextWidth),
    ])
    contentView = effect
  }

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  func present(text: String, anchor: CGRect, visibleFrame: CGRect) {
    label.stringValue = text
    let measured = label.sizeThatFits(NSSize(width: HoverHelpLayout.maximumTextWidth, height: 80))
    let frame = HoverHelpLayout.panelFrame(anchor: anchor, contentSize: measured, visibleFrame: visibleFrame)
    setFrame(frame, display: true)
    guard DesktopNoticePresentationPolicy.allowsDesktopPresentation else {
      orderOut(nil)
      return
    }
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    alphaValue = reduceMotion ? 1 : 0
    orderFrontRegardless()
    guard !reduceMotion else { return }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0.10
      context.timingFunction = CAMediaTimingFunction(name: .easeOut)
      animator().alphaValue = 1
    }
  }
}

@MainActor
final class HoverHelpRegistration: NSObject {
  weak var button: NSButton?
  var explanation: String
  private weak var center: HoverHelpCenter?
  private var trackingArea: NSTrackingArea?
  private var timer: Timer?
  private let hoverCheck: ((NSButton) -> Bool)?

  init(
    button: NSButton, explanation: String, center: HoverHelpCenter,
    hoverCheck: ((NSButton) -> Bool)? = nil
  ) {
    self.button = button
    self.explanation = explanation
    self.center = center
    self.hoverCheck = hoverCheck
    super.init()
    if let chromeButton = button as? ChromeButton {
      // ChromeButton already owns the tracking area that drives its hover highlight.
      // A second overlapping owner is not reliably delivered by AppKit in the
      // full-screen capture panel, so use the proven hover path for help as well.
      chromeButton.onHoverChange = { [weak self] hovering in
        self?.hoverChanged(hovering)
      }
    } else {
      let area = NSTrackingArea(
        rect: .zero,
        options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
        owner: self,
        userInfo: nil)
      trackingArea = area
      button.addTrackingArea(area)
    }
  }

  func invalidate() {
    cancelPendingShow()
    if let trackingArea, let button {
      button.removeTrackingArea(trackingArea)
    }
    (button as? ChromeButton)?.onHoverChange = nil
    center?.dismiss(ifOwnedBy: self)
  }

  @objc func mouseEntered(with event: NSEvent) {
    hoverChanged(true)
  }

  func scheduleShow() {
    cancelPendingShow()
    let timer = Timer(timeInterval: HoverHelpLayout.delay, target: self,
      selector: #selector(showIfStillHovered), userInfo: nil, repeats: false)
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  @objc func mouseExited(with event: NSEvent) {
    hoverChanged(false)
  }

  private func hoverChanged(_ hovering: Bool) {
    if hovering {
      scheduleShow()
    } else {
      cancelPendingShow()
      center?.dismiss(ifOwnedBy: self)
    }
  }

  @objc private func showIfStillHovered() {
    timer = nil
    guard let button, let window = button.window,
      button.isEnabled, !button.isHiddenOrHasHiddenAncestor
    else { return }
    let isHovered: Bool
    if let hoverCheck {
      isHovered = hoverCheck(button)
    } else {
      let location = button.convert(window.mouseLocationOutsideOfEventStream, from: nil)
      isHovered = button.bounds.contains(location)
    }
    guard isHovered else { return }
    center?.present(self, text: explanation, button: button)
  }

  func cancelPendingShow() {
    timer?.invalidate()
    timer = nil
  }
}

/// One shared help surface keeps toolbar hover feedback inexpensive and prevents stacked tips.
@MainActor
final class HoverHelpCenter {
  static let shared = HoverHelpCenter()

  private let registrations = NSMapTable<NSButton, HoverHelpRegistration>(
    keyOptions: .weakMemory, valueOptions: .strongMemory)
  private let panel = HoverHelpPanel()
  private weak var visibleOwner: HoverHelpRegistration?
  private var eventMonitor: Any?

  func register(_ button: NSButton, explanation: String?) {
    if let existing = registrations.object(forKey: button) {
      guard let explanation, !explanation.isEmpty else {
        existing.invalidate()
        registrations.removeObject(forKey: button)
        return
      }
      existing.explanation = explanation
      return
    }
    guard let explanation, !explanation.isEmpty else { return }
    registrations.setObject(
      HoverHelpRegistration(button: button, explanation: explanation, center: self),
      forKey: button)
  }

  func present(_ owner: HoverHelpRegistration, text: String, button: NSButton) {
    dismiss()
    guard let window = button.window else { return }
    let anchorInWindow = button.convert(button.bounds, to: nil)
    let anchor = window.convertToScreen(anchorInWindow)
    let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchor.insetBy(dx: -400, dy: -300)
    visibleOwner = owner
    panel.present(text: text, anchor: anchor, visibleFrame: visibleFrame)
    eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) {
      [weak self] event in
      self?.dismiss()
      return event
    }
  }

  func dismiss(ifOwnedBy owner: HoverHelpRegistration) {
    guard visibleOwner === owner else { return }
    dismiss()
  }

  /// Cancels delayed tips as well as the currently visible one. Overlay lifecycle
  /// transitions do not reliably produce `mouseExited` events.
  func dismissAll() {
    if let enumerator = registrations.objectEnumerator() {
      while let registration = enumerator.nextObject() as? HoverHelpRegistration {
        registration.cancelPendingShow()
      }
    }
    dismiss()
  }

  /// Logical presentation state stays observable in unit tests, independently of desktop ordering.
  var isPresenting: Bool { visibleOwner != nil }

  private func dismiss() {
    visibleOwner = nil
    panel.orderOut(nil)
    if let eventMonitor {
      NSEvent.removeMonitor(eventMonitor)
      self.eventMonitor = nil
    }
  }
}

extension NSButton {
  /// Registers concise, user-facing help that appears after a short hover delay.
  /// Pass `nil` to remove an existing registration.
  @MainActor
  func registerHoverHelp(_ explanation: String?) {
    HoverHelpCenter.shared.register(self, explanation: explanation)
  }
}

/// Lifecycle hook for capture surfaces that hide or replace their toolbar.
@MainActor
enum HoverHelp {
  static func dismissAll() {
    HoverHelpCenter.shared.dismissAll()
  }
}
