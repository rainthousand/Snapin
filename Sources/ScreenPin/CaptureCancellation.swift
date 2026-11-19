import AppKit
import Carbon.HIToolbox
import os

/// Reserves Escape only while capture work is active, including when the source
/// browser owns focus. Carbon hot keys do not request keyboard-monitoring access.
@MainActor
final class CaptureCancellation {
  static let shared = CaptureCancellation()
  private static let signature: OSType = 0x5350_4553
  private var callbacks: [UUID: () -> Void] = [:]
  private var hotKey: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var localMonitor: Any?
  private let usesSystemEvents: Bool
  private(set) var registrationStatus: OSStatus?
  var isActive: Bool { !callbacks.isEmpty }

  init(usesSystemEvents: Bool = true) { self.usesSystemEvents = usesSystemEvents }

  func begin(_ cancel: @escaping () -> Void) -> UUID {
    let id = UUID()
    callbacks[id] = cancel
    if callbacks.count == 1, usesSystemEvents { install() }
    return id
  }

  func end(_ id: UUID?) {
    guard let id else { return }
    callbacks.removeValue(forKey: id)
    if callbacks.isEmpty { uninstall() }
  }

  @discardableResult
  func cancelAll() -> Bool {
    guard isActive else { return false }
    let pending = Array(callbacks.values)
    callbacks.removeAll()
    uninstall()
    pending.forEach { $0() }
    return true
  }

  private func install() {
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard event.keyCode == 53 else { return event }
      let consumed = MainActor.assumeIsolated { self?.cancelAll() == true }
      return consumed ? nil : event
    }
    var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
      eventKind: UInt32(kEventHotKeyPressed))
    let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
      guard let event, let context else { return OSStatus(eventNotHandledErr) }
      var id = EventHotKeyID()
      guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
        id.signature == 0x5350_4553 else { return OSStatus(eventNotHandledErr) }
      MainActor.assumeIsolated {
        let owner = Unmanaged<CaptureCancellation>.fromOpaque(context).takeUnretainedValue()
        owner.cancelAll()
      }
      return noErr
    }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    guard status == noErr else {
      registrationStatus = status
      Logger(subsystem: "local.screenpin.app", category: "CaptureCancellation").error(
        "Escape handler registration failed: \(status); local Escape remains available")
      return
    }
    let registered = RegisterEventHotKey(UInt32(kVK_Escape), 0,
      EventHotKeyID(signature: Self.signature, id: 1), GetApplicationEventTarget(), 0, &hotKey)
    registrationStatus = registered
    if registered != noErr {
      Logger(subsystem: "local.screenpin.app", category: "CaptureCancellation").error(
        "Global Escape registration failed: \(registered); local Escape remains available")
    }
  }

  private func uninstall() {
    if let hotKey { UnregisterEventHotKey(hotKey) }
    hotKey = nil
    if let handler { RemoveEventHandler(handler) }
    handler = nil
    if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    localMonitor = nil
  }
}
