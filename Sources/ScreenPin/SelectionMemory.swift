import Foundation

struct SelectionMemory {
  let defaults: UserDefaults
  var rectangle: CGRect? {
    get {
      guard let data = defaults.data(forKey: "capture.lastSelection"),
        let rect = try? JSONDecoder().decode(CGRect.self, from: data), Self.valid(rect)
      else { return nil }
      return rect
    }
    nonmutating set {
      guard let newValue, Self.valid(newValue), let data = try? JSONEncoder().encode(newValue)
      else {
        defaults.removeObject(forKey: "capture.lastSelection")
        return
      }
      defaults.set(data, forKey: "capture.lastSelection")
    }
  }
  private static func valid(_ rect: CGRect) -> Bool {
    [rect.minX, rect.minY, rect.width, rect.height].allSatisfy {
      $0.isFinite && abs($0) < 1_000_000
    }
      && rect.width >= 2 && rect.height >= 2
  }
}
