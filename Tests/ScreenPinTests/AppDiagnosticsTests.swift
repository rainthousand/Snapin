import Foundation
import XCTest
@testable import ScreenPin

final class AppDiagnosticsTests: XCTestCase {
  func testHelperDiagnosticsOnlyExportAllowlistedMetadata() throws {
    let input = Data("""
      {"broker":"ready","appVersion":"1.0.1","helperVersion":"1.0.1","toolsetVersion":"2",
       "windowTitle":"SECRET WINDOW","token":"SECRET TOKEN","ocrText":"SECRET OCR",
       "image":"SECRET IMAGE","errorMessage":"SECRET EXCEPTION"}
      """.utf8)
    let connection = DiagnosticConnection.from(input)
    let output = String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
    XCTAssertEqual(connection.state, .ready)
    XCTAssertEqual(connection.appVersion, "1.0.1")
    XCTAssertFalse(output.contains("SECRET"))
    XCTAssertFalse(output.contains("token"))
  }

  func testUntrustedVersionStringsAreNotExported() {
    XCTAssertNil(DiagnosticMetadata.version("secret-token-or-hostname"))
    XCTAssertNil(DiagnosticMetadata.version(String(repeating: "1", count: 33)))
    XCTAssertNil(DiagnosticMetadata.version("1.0.1\ncredential"))
    XCTAssertEqual(DiagnosticMetadata.version("1.0.1"), "1.0.1")
    let connection = DiagnosticConnection.from(Data("""
      {"broker":"ready","helperVersion":"secret-token"}
      """.utf8))
    XCTAssertNil(connection.helperVersion)
  }

  func testInvalidHelperOutputHasFixedUnavailableState() throws {
    let connection = DiagnosticConnection.from(Data("SECRET FAILURE OR NON-JSON".utf8))
    XCTAssertEqual(connection.state, .unavailable)
    XCTAssertNil(connection.appVersion)
    XCTAssertFalse(String(decoding: try JSONEncoder().encode(connection), as: UTF8.self)
      .contains("SECRET"))
  }

  func testDiagnosticStatesAreFixedAndPermissionIsNotReportedAsReady() {
    XCTAssertEqual(DiagnosticConnection.from(Data("""
      {"broker":"ready","error":{"code":"PERMISSION_REQUIRED","message":"SECRET"}}
      """.utf8)).state, .permissionRequired)
    XCTAssertEqual(DiagnosticConnection.from(Data("""
      {"broker":"ready","diagnostics":["SECRET RAW HELPER MESSAGE"]}
      """.utf8)).state, .incompatible)
    XCTAssertEqual(DiagnosticConnection.from(Data("""
      {"broker":"ready","appVersion":"1.0.3","helperVersion":"1.0.2"}
      """.utf8)).state, .incompatible)
  }

  @MainActor func testReportExportsOnlyBoundedRecentRequestMetadata() throws {
    let activity = MCPConnectionActivity()
    activity.record(client: .init(name: "SECRET NAME", version: "1.0.3", processIdentifier: 12345,
      transport: .installedHelperRelay, toolsetVersion: "3"),
      payload: .listCaptureTargets(.init()), uptime: 100)
    let environment = DiagnosticEnvironment(appVersion: "1.0.3", build: "67", osVersion: "26.3.1",
      architecture: "arm64", displayCount: 1, displayScales: [2], screenPermission: true, agentEnabled: true)
    let report = AppDiagnosticReport(environment: environment, connection: .from(Data("{}".utf8)),
      performance: [], recentOperations: [], recentClientRequest: activity.snapshot(uptime: 101))
    let output = String(decoding: try report.encoded(), as: UTF8.self)
    XCTAssertTrue(output.contains("recentClientRequest"))
    XCTAssertTrue(output.contains("relay"))
    for secret in ["SECRET", "12345", "processIdentifier", "uptime", "token", "path", "title"] {
      XCTAssertFalse(output.contains(secret), secret)
    }
  }

  func testAtomicReportHasPrivatePermissionsAndNoTemporaryFiles() throws {
    try withDirectory { root in
      let destination = root.appendingPathComponent("report.json")
      let bytes = Data("{\"schemaVersion\":1}".utf8)
      try DiagnosticExportWriter.write(bytes, to: destination)
      XCTAssertEqual(try Data(contentsOf: destination), bytes)
      XCTAssertEqual(try mode(destination), 0o600)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["report.json"])
    }
  }

  func testOverwritePublishesPrivateNewInodeWithoutModifyingHardlinkedOriginal() throws {
    try withDirectory { root in
      let destination = root.appendingPathComponent("report.json")
      let original = root.appendingPathComponent("original.json")
      let old = Data("old".utf8)
      try old.write(to: original)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: original.path)
      try FileManager.default.linkItem(at: original, to: destination)
      try DiagnosticExportWriter.write(Data("new".utf8), to: destination)
      XCTAssertEqual(try Data(contentsOf: original), old)
      XCTAssertEqual(try Data(contentsOf: destination), Data("new".utf8))
      XCTAssertEqual(try mode(destination), 0o600)
      XCTAssertEqual(try mode(original), 0o644)
    }
  }

  func testRejectsDestinationSymlinkWithoutTouchingTarget() throws {
    try withDirectory { root in
      let target = root.appendingPathComponent("target.json")
      let link = root.appendingPathComponent("report.json")
      try Data("untouched".utf8).write(to: target)
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
      XCTAssertThrowsError(try DiagnosticExportWriter.write(Data("new".utf8), to: link)) {
        XCTAssertEqual($0 as? DiagnosticExportError, .unsafeDestination)
      }
      XCTAssertEqual(try Data(contentsOf: target), Data("untouched".utf8))
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }
  }

  func testRejectsSymlinkAncestorAndDirectoryDestination() throws {
    try withDirectory { root in
      let folder = root.appendingPathComponent("folder", isDirectory: true)
      let link = root.appendingPathComponent("alias", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
      XCTAssertThrowsError(try DiagnosticExportWriter.write(Data("new".utf8),
        to: link.appendingPathComponent("report.json")))
      XCTAssertThrowsError(try DiagnosticExportWriter.write(Data("new".utf8), to: folder))
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
  }

  func testOversizedReportAndNonFileURLCannotCreateOutput() throws {
    try withDirectory { root in
      let output = root.appendingPathComponent("report.json")
      XCTAssertThrowsError(try DiagnosticExportWriter.write(
        Data(count: DiagnosticExportWriter.maximumBytes + 1), to: output)) {
        XCTAssertEqual($0 as? DiagnosticExportError, .reportTooLarge)
      }
      XCTAssertThrowsError(try DiagnosticExportWriter.write(Data(),
        to: try XCTUnwrap(URL(string: "https://example.invalid/report.json"))))
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
  }

  func testMacSystemTemporaryAliasAndPhysicalPathBothPublishPrivateReport() throws {
    try withDirectory { root in
      // Foundation may preserve /var, so exercise the verified system alias explicitly and
      // separately exercise the physical form. Neither route permits arbitrary aliases.
      let physical = root.path.hasPrefix("/var/") ? "/private" + root.path : root.path
      let alias = physical.hasPrefix("/private/var/") ? String(physical.dropFirst(8)) : root.path
      let physicalURL = URL(fileURLWithPath: physical).appendingPathComponent("physical.json")
      let aliasURL = URL(fileURLWithPath: alias).appendingPathComponent("alias.json")
      try DiagnosticExportWriter.write(Data("physical".utf8), to: physicalURL)
      try DiagnosticExportWriter.write(Data("alias".utf8), to: aliasURL)
      XCTAssertEqual(try mode(physicalURL), 0o600)
      XCTAssertEqual(try mode(aliasURL), 0o600)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
    }
  }

  private func withDirectory(_ body: (URL) throws -> Void) throws {
    // /var on macOS is itself a symlink; resolve the test fixture root explicitly. The export
    // writer intentionally does not resolve a user-selected alias behind their back.
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("AppDiagnosticsTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
  }

  private func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
  }
}
