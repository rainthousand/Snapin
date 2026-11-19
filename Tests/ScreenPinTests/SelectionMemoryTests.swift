import XCTest

@testable import ScreenPin

final class SelectionMemoryTests: XCTestCase {
  func testRectanglePersistsAcrossInstancesWithoutImageData() throws {
    let name = "ScreenPin.SelectionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let memory = SelectionMemory(defaults: defaults)
    let rect = CGRect(x: -900, y: 120, width: 400, height: 250)
    memory.rectangle = rect
    XCTAssertEqual(SelectionMemory(defaults: defaults).rectangle, rect)
    XCTAssertLessThan(try XCTUnwrap(defaults.data(forKey: "capture.lastSelection")).count, 200)
  }
  func testInvalidOrCorruptRectangleIsIgnored() throws {
    let name = "ScreenPin.SelectionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let memory = SelectionMemory(defaults: defaults)
    memory.rectangle = CGRect(x: 0, y: 0, width: 0, height: 20)
    XCTAssertNil(memory.rectangle)
    defaults.set(Data("broken".utf8), forKey: "capture.lastSelection")
    XCTAssertNil(memory.rectangle)
  }
}
