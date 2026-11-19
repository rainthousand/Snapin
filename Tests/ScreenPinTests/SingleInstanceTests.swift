import XCTest
@testable import ScreenPin

final class SingleInstanceTests: XCTestCase {
  func testInstalledApplicationWinsRegardlessOfLaunchOrder() {
    let instances = [
      ScreenPinInstance(processIdentifier: 10, bundlePath: "/Volumes/Snapin/Snapin.app"),
      ScreenPinInstance(processIdentifier: 20, bundlePath: "/Applications/Snapin.app"),
    ]

    XCTAssertEqual(SingleInstancePolicy.winner(in: instances), 20)
  }

  func testRenamedInstallationWinsOverLegacyScreenPinRegardlessOfAge() {
    let instances = [
      ScreenPinInstance(processIdentifier: 10, bundlePath: "/Applications/ScreenPin.app"),
      ScreenPinInstance(processIdentifier: 30, bundlePath: "/Applications/Snapin.app"),
    ]

    XCTAssertEqual(SingleInstancePolicy.winner(in: instances), 30)
  }

  func testOldestProcessWinsWhenNeitherIsInstalledCopy() {
    let instances = [
      ScreenPinInstance(processIdentifier: 42, bundlePath: "/tmp/new/ScreenPin.app"),
      ScreenPinInstance(processIdentifier: 18, bundlePath: "/tmp/old/ScreenPin.app"),
    ]

    XCTAssertEqual(SingleInstancePolicy.winner(in: instances), 18)
  }

  func testNoInstancesHasNoWinner() {
    XCTAssertNil(SingleInstancePolicy.winner(in: []))
  }
}
