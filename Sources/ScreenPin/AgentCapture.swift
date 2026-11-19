import AppKit
@preconcurrency import ScreenCaptureKit

/// Read-only capture primitives used by the in-app Agent broker. Opaque target tokens expire and
/// are bound to the target's owner and geometry, so callers cannot retain raw WindowServer IDs.
@MainActor
enum AgentCapture {
  static let targetTTL: TimeInterval = 30

  struct Window: Sendable {
    let token: String
    let id: CGWindowID
    let processID: pid_t
    let application: String?
    let bundleIdentifier: String?
    let title: String?
    let frame: CGRect
    let scale: CGFloat
    let isFrontmost: Bool
  }

  struct Display: Sendable {
    let token: String
    let id: CGDirectDisplayID
    let name: String?
    let frame: CGRect
    let scale: CGFloat
    let isCurrent: Bool
  }

  struct Targets: Sendable {
    let windows: [Window]
    let displays: [Display]
    let expiresAt: Date
  }

  enum Request: Sendable {
    case frontmost
    case window(token: String)
    case display(token: String)
    case currentDisplay
    case allDisplays
    case region(frame: CGRect, displayToken: String)
  }

  struct Result: @unchecked Sendable {
    let image: CGImage
    let application: String?
    let bundleIdentifier: String?
    let window: String?
    let display: String?
    let frame: CGRect
    let scale: CGFloat
  }

  private struct WindowGrant {
    let id: CGWindowID
    let processID: pid_t
    let frame: CGRect
    let expiresAt: Date
  }

  private struct DisplayGrant {
    let id: CGDirectDisplayID
    let frame: CGRect
    let scale: CGFloat
    let expiresAt: Date
  }

  private static var windowGrants: [String: WindowGrant] = [:]
  private static var displayGrants: [String: DisplayGrant] = [:]

  static func listTargets(now: Date = Date()) async throws -> Targets {
    try await targetSnapshot(now: now).targets
  }

  private struct TargetSnapshot {
    let targets: Targets
    let content: SCShareableContent
  }

  private static func targetSnapshot(now: Date) async throws -> TargetSnapshot {
    try Task.checkCancellation()
    let content = try await ScreenCaptureService.content()
    try Task.checkCancellation()
    prune(now: now)
    if windowGrants.count + displayGrants.count > 2_048 {
      windowGrants.removeAll(keepingCapacity: true)
      displayGrants.removeAll(keepingCapacity: true)
    }
    let expiresAt = now.addingTimeInterval(targetTTL)
    let mouse = NSEvent.mouseLocation
    let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let geometries = DesktopCapture.displays()
    let screensByID = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
      (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        .map { ($0.uint32Value, screen) }
    })
    var displays: [Display] = []
    for geometry in geometries {
      let token = UUID().uuidString.lowercased()
      displayGrants[token] = DisplayGrant(id: geometry.id, frame: geometry.frame,
        scale: geometry.scale, expiresAt: expiresAt)
      displays.append(Display(token: token, id: geometry.id,
        name: screensByID[geometry.id]?.localizedName, frame: geometry.frame, scale: geometry.scale,
        isCurrent: geometry.frame.contains(mouse)))
    }

    let ownPID = ProcessInfo.processInfo.processIdentifier
    let ownPinIDs = Set(NSApp.windows.compactMap { window -> CGWindowID? in
      guard window is PinPanel else { return nil }
      return DesktopCapture.validWindowID(window.windowNumber)
    })
    let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
    var windows: [Window] = []
    for item in content.windows {
      guard let application = item.owningApplication,
        (application.processID != ownPID || ownPinIDs.contains(item.windowID)),
        item.frame.width >= 40, item.frame.height >= 40,
        item.windowLayer == 0
      else { continue }
      let frame = appKitFrame(item.frame, primaryTop: primaryTop)
      let token = UUID().uuidString.lowercased()
      windowGrants[token] = WindowGrant(id: item.windowID, processID: application.processID,
        frame: frame, expiresAt: expiresAt)
      let scale = scaleForWindow(frame, displays: geometries)
      windows.append(Window(token: token, id: item.windowID, processID: application.processID,
        application: application.applicationName, bundleIdentifier: application.bundleIdentifier,
        title: item.title, frame: frame, scale: scale,
        isFrontmost: application.processID == frontmostPID))
    }
    // SCShareableContent does not promise z-order. WindowServer supplies front-to-back order.
    let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID) as? [[String: Any]] ?? []
    let ranks = Dictionary(ordered.enumerated().compactMap { index, item in
      (item[kCGWindowNumber as String] as? NSNumber).map { ($0.uint32Value, index) }
    }, uniquingKeysWith: min)
    windows.sort {
      if $0.isFrontmost != $1.isFrontmost { return $0.isFrontmost }
      return (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max)
    }
    return TargetSnapshot(targets: Targets(windows: windows, displays: displays,
      expiresAt: expiresAt), content: content)
  }

  static func capture(
    _ request: Request, includeCursor: Bool = false, now: Date = Date()
  ) async throws -> Result {
    try Task.checkCancellation()
    prune(now: now)
    switch request {
    case .frontmost:
      let snapshot = try await targetSnapshot(now: now)
      guard let window = snapshot.targets.windows.first(where: \.isFrontmost) else {
        throw AgentCaptureError.targetNotFound
      }
      return try await captureWindow(window.id, expectedPID: window.processID,
        expectedFrame: window.frame, includeCursor: includeCursor, content: snapshot.content)
    case .window(let token):
      guard let grant = windowGrants[token], grant.expiresAt > now else {
        throw AgentCaptureError.expiredTarget
      }
      return try await captureWindow(grant.id, expectedPID: grant.processID,
        expectedFrame: grant.frame, includeCursor: includeCursor)
    case .display(let token):
      guard let grant = displayGrants[token], grant.expiresAt > now else {
        throw AgentCaptureError.expiredTarget
      }
      return try await captureDisplay(id: grant.id, expectedFrame: grant.frame,
        expectedScale: grant.scale,
        includeCursor: includeCursor)
    case .currentDisplay:
      let snapshot = try await DesktopCapture.capture(includeCursor: includeCursor)
      let geometry = DesktopCapture.displays().first(where: { $0.frame == snapshot.frame })
      return Result(image: snapshot.image, application: nil, bundleIdentifier: nil, window: nil,
        display: displayName(for: geometry?.id), frame: snapshot.frame,
        scale: geometry?.scale ?? inferredScale(snapshot.image, frame: snapshot.frame))
    case .allDisplays:
      let snapshot = try await DesktopCapture.capture(allDisplays: true, includeCursor: includeCursor)
      return Result(image: snapshot.image, application: nil, bundleIdentifier: nil, window: nil,
        display: "All Displays", frame: snapshot.frame,
        scale: inferredScale(snapshot.image, frame: snapshot.frame))
    case .region(let requested, let token):
      guard let grant = displayGrants[token], grant.expiresAt > now else {
        throw AgentCaptureError.expiredTarget
      }
      let displays = DesktopCapture.displays()
      guard let current = displays.first(where: { $0.id == grant.id }),
        approximatelyEqual(current.frame, grant.frame), abs(current.scale - grant.scale) < 0.001
      else { throw AgentCaptureError.targetChanged }
      let canvas = DesktopGeometry.union(displays)
      guard requested.width > 0, requested.height > 0, canvas.contains(requested),
        current.frame.intersects(requested),
        requested.width * requested.height <= 40_000_000
      else { throw AgentCaptureError.invalidRegion }
      let spansDisplays = displays.filter { $0.frame.intersects(requested) }.count > 1
      let snapshot = try await DesktopCapture.capture(allDisplays: spansDisplays,
        target: spansDisplays ? nil : grant.id, includeCursor: includeCursor)
      guard let pixels = SelectionGeometry.pixels(for: requested, in: snapshot.frame,
        imageSize: CGSize(width: snapshot.image.width, height: snapshot.image.height)),
        let cropped = snapshot.image.cropping(to: pixels)
      else {
        throw AgentCaptureError.invalidRegion
      }
      return Result(image: cropped, application: nil, bundleIdentifier: nil, window: nil,
        display: displayName(for: grant.id), frame: requested,
        scale: inferredScale(cropped, frame: requested))
    }
  }

  /// Resolve moving defaults once. A stable-wait request must not silently follow focus or
  /// the pointer into another window/display while comparing frames.
  static func fixedRequest(_ request: Request) async throws -> Request {
    switch request {
    case .frontmost:
      let targets = try await listTargets()
      guard let target = targets.windows.first(where: \.isFrontmost) else {
        throw AgentCaptureError.targetNotFound
      }
      return .window(token: target.token)
    case .currentDisplay:
      let targets = try await listTargets()
      guard let target = targets.displays.first(where: \.isCurrent) else {
        throw AgentCaptureError.targetNotFound
      }
      return .display(token: target.token)
    default: return request
    }
  }

  private static func captureDisplay(
    id: CGDirectDisplayID, expectedFrame: CGRect, expectedScale: CGFloat? = nil,
    includeCursor: Bool
  ) async throws -> Result {
    guard let geometry = DesktopCapture.displays().first(where: { $0.id == id }),
      approximatelyEqual(geometry.frame, expectedFrame),
      expectedScale.map({ abs($0 - geometry.scale) < 0.001 }) ?? true
    else { throw AgentCaptureError.targetChanged }
    let snapshot = try await DesktopCapture.capture(target: id, includeCursor: includeCursor)
    return Result(image: snapshot.image, application: nil, bundleIdentifier: nil, window: nil,
      display: displayName(for: id), frame: snapshot.frame, scale: geometry.scale)
  }

  private static func captureWindow(
    _ id: CGWindowID, expectedPID: pid_t, expectedFrame: CGRect, includeCursor: Bool,
    content suppliedContent: SCShareableContent? = nil
  ) async throws -> Result {
    try Task.checkCancellation()
    let displays = DesktopCapture.displays()
    let content: SCShareableContent
    if let suppliedContent { content = suppliedContent }
    else { content = try await ScreenCaptureService.content() }
    guard let window = content.windows.first(where: { $0.windowID == id }),
      window.owningApplication?.processID == expectedPID
    else { throw AgentCaptureError.targetNotFound }
    let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
    let frame = appKitFrame(window.frame, primaryTop: primaryTop)
    guard approximatelyEqual(frame, expectedFrame) else { throw AgentCaptureError.targetChanged }
    let scale = scaleForWindow(frame, displays: displays)
    try validateWindowImageBudget(frame: frame, scale: scale)
    try validateLiveWindow(id, expectedPID: expectedPID, expectedFrame: expectedFrame,
      primaryTop: primaryTop)
    let image: CGImage
    if #available(macOS 14.0, *) {
      let filter = SCContentFilter(desktopIndependentWindow: window)
      let configuration = SCStreamConfiguration()
      configuration.width = max(1, Int(ceil(frame.width * scale)))
      configuration.height = max(1, Int(ceil(frame.height * scale)))
      configuration.showsCursor = includeCursor
      configuration.capturesAudio = false
      image = try await ScreenCaptureService.image(filter: filter, configuration: configuration)
    } else {
      guard let captured = CGWindowListCreateImage(
        .null, .optionIncludingWindow, id, [.boundsIgnoreFraming, .bestResolution])
      else { throw AgentCaptureError.captureFailed }
      image = captured
    }
    try Task.checkCancellation()
    try DesktopGeometry.validateUnchanged(displays, DesktopCapture.displays())
    // Do not attach stale geometry to an image if the window was closed, moved or reassigned
    // while macOS produced it. The caller can relist; never fall back to another window/screen.
    try validateLiveWindow(id, expectedPID: expectedPID, expectedFrame: expectedFrame,
      primaryTop: primaryTop)
    guard image.width > 0, image.height > 0 else { throw AgentCaptureError.captureFailed }
    return Result(image: image, application: window.owningApplication?.applicationName,
      bundleIdentifier: window.owningApplication?.bundleIdentifier, window: window.title,
      display: nil, frame: frame, scale: inferredScale(image, frame: frame))
  }

  private static func validateLiveWindow(_ id: CGWindowID, expectedPID: pid_t,
    expectedFrame: CGRect, primaryTop: CGFloat) throws
  {
    let records = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] ?? []
    guard let record = records.first(where: {
      ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
    }), let owner = (record[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
      let rawFrame = record[kCGWindowBounds as String] as? NSDictionary,
      let quartzFrame = CGRect(dictionaryRepresentation: rawFrame)
    else { throw AgentCaptureError.targetNotFound }
    try validateWindowIdentity(expectedPID: expectedPID, currentPID: owner,
      expectedFrame: expectedFrame, currentFrame: appKitFrame(quartzFrame, primaryTop: primaryTop),
      isOnScreen: (record[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
  }

  static func validateWindowIdentity(expectedPID: pid_t, currentPID: pid_t,
    expectedFrame: CGRect, currentFrame: CGRect, isOnScreen: Bool) throws
  {
    guard expectedPID == currentPID, isOnScreen else { throw AgentCaptureError.targetNotFound }
    guard approximatelyEqual(expectedFrame, currentFrame) else { throw AgentCaptureError.targetChanged }
  }

  static func validateWindowImageBudget(frame: CGRect, scale: CGFloat) throws {
    guard frame.minX.isFinite, frame.minY.isFinite, frame.width.isFinite, frame.height.isFinite,
      frame.width > 0, frame.height > 0, scale.isFinite, scale > 0,
      ceil(frame.width * scale) * ceil(frame.height * scale) <= 40_000_000
    else { throw AgentCaptureError.captureFailed }
  }

  private static func prune(now: Date) {
    windowGrants = windowGrants.filter { $0.value.expiresAt > now }
    displayGrants = displayGrants.filter { $0.value.expiresAt > now }
  }

  static func appKitFrame(_ quartz: CGRect, primaryTop: CGFloat) -> CGRect {
    CGRect(x: quartz.minX, y: primaryTop - quartz.maxY,
      width: quartz.width, height: quartz.height)
  }

  static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    abs(lhs.minX - rhs.minX) < 1 && abs(lhs.minY - rhs.minY) < 1
      && abs(lhs.width - rhs.width) < 1 && abs(lhs.height - rhs.height) < 1
  }

  private static func inferredScale(_ image: CGImage, frame: CGRect) -> CGFloat {
    guard frame.width > 0 else { return 1 }
    return CGFloat(image.width) / frame.width
  }

  private static func scaleForWindow(_ frame: CGRect, displays: [DisplayGeometry]) -> CGFloat {
    displays.filter { $0.frame.intersects(frame) }.max {
      let lhs = $0.frame.intersection(frame)
      let rhs = $1.frame.intersection(frame)
      return lhs.width * lhs.height < rhs.width * rhs.height
    }?.scale ?? 1
  }

  private static func displayName(for id: CGDirectDisplayID?) -> String? {
    guard let id else { return nil }
    return NSScreen.screens.first(where: {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
    })?.localizedName
  }
}

enum AgentCaptureError: Error, LocalizedError {
  case targetNotFound
  case expiredTarget
  case targetChanged
  case invalidRegion
  case captureFailed

  var errorDescription: String? {
    switch self {
    case .targetNotFound: "The requested capture target is no longer available."
    case .expiredTarget: "The capture target token expired; list targets again."
    case .targetChanged: "The capture target changed; list targets again."
    case .invalidRegion: "The requested region is outside its display."
    case .captureFailed: "macOS did not return a window image."
    }
  }
}
