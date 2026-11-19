import AppKit

struct PinManagementItem: Equatable {
  let id: UUID
  let number: Int
  let size: CGSize
  let isVisible: Bool
  let isCurrent: Bool

  var title: String {
    let width = Int(max(0, min(1_000_000, size.width.isFinite ? size.width : 0)).rounded())
    let height = Int(max(0, min(1_000_000, size.height.isFinite ? size.height : 0)).rounded())
    return "贴图 \(number) · \(width) × \(height)" + (isVisible ? "" : " · 已隐藏")
  }
}

/// A small native menu, not another management window. The target list is rebuilt on opening
/// so closed pins cannot remain actionable and opening the menu never copies image data.
@MainActor
final class PinManagement: NSObject, NSMenuDelegate {
  private static let shared = PinManagement()
  static let menuIdentifier = NSUserInterfaceItemIdentifier("SnapinLocatePins")

  static func attach(to menu: NSMenu) {
    guard !menu.items.contains(where: { $0.identifier == menuIdentifier }) else { return }
    let item = NSMenuItem(title: "定位贴图", action: nil, keyEquivalent: "")
    item.identifier = menuIdentifier
    let submenu = NSMenu(title: "定位贴图")
    submenu.delegate = shared
    item.submenu = submenu
    menu.insertItem(item, at: 0)
    menu.insertItem(.separator(), at: 1)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    populate(menu, items: Pin.managementItems)
  }

  func populate(_ menu: NSMenu, items: [PinManagementItem]) {
    menu.removeAllItems()
    guard !items.isEmpty else {
      let empty = NSMenuItem(title: "暂无贴图", action: nil, keyEquivalent: "")
      empty.isEnabled = false
      menu.addItem(empty)
      return
    }
    for pin in items {
      let item = NSMenuItem(title: pin.title, action: #selector(locate(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = pin.id
      item.state = pin.isCurrent ? .on : .off
      item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: nil)
      menu.addItem(item)
    }
  }

  @objc private func locate(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? UUID else { return }
    _ = Pin.locate(id)
  }
}
