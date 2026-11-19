import AppKit
import Foundation
import XCTest
@testable import ScreenPin

/// Opt-in, generated fixtures only. Never captures a screen or touches the clipboard/history.
/// The CLI starts one process per fixture so the first request does not inherit another fixture's
/// warm-up. "First request" is process-cold, not a claim that the OS model cache was flushed.
final class OCRPerformanceBaselineTests: XCTestCase {
  private struct Sample {
    let id: String
    let width: Int
    let height: Int
    let fontSize: CGFloat
    let lines: [String]
    let expected: [String]
  }
  private static let samples = [
    Sample(id: "digits", width: 360, height: 100, fontSize: 40,
      lines: ["921878"], expected: ["921878"]),
    Sample(id: "mixed", width: 760, height: 180, fontSize: 30,
      lines: ["截图测试 Snapin", "文字识别 921878"], expected: ["截图测试", "Snapin", "文字识别", "921878"]),
    Sample(id: "small", width: 760, height: 120, fontSize: 16,
      lines: ["Snapin screenshot OCR 921878", "截图与文字识别测试"],
      expected: ["Snapin", "921878", "截图", "文字识别"]),
    Sample(id: "long", width: 760, height: 2200, fontSize: 24,
      lines: (1...30).map { "第 \($0) 行 截图测试 Snapin 921878" },
      expected: ["第1行", "第30行", "Snapin", "921878", "截图测试"]),
  ]

  func testGeneratedFixtureBudgetIsBounded() {
    XCTAssertEqual(Set(Self.samples.map(\.id)).count, 4)
    for sample in Self.samples {
      XCTAssertLessThanOrEqual(sample.width * sample.height, 2_000_000)
      XCTAssertFalse(sample.expected.isEmpty)
      XCTAssertFalse(sample.lines.isEmpty)
    }
  }

  @MainActor
  func testProcessColdAndWarmBaseline() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let id = environment["SNAPIN_OCR_BENCHMARK_FIXTURE"],
      let sample = Self.samples.first(where: { $0.id == id }),
      let output = environment["SNAPIN_OCR_BENCHMARK_REPORT"] else {
      throw XCTSkip("Explicit synthetic OCR benchmark only; run scripts/check-ocr-performance.mjs")
    }
    let image = try makeImage(sample)
    var durations: [Double] = []
    var correct: [Bool] = []
    let service = VisionOCRService()
    for _ in 0..<6 {
      let start = DispatchTime.now().uptimeNanoseconds
      let result: Result<String, OCRFailure> = await withCheckedContinuation { continuation in
        _ = service.start(image) { continuation.resume(returning: $0) }
      }
      durations.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
      // Only an accuracy boolean is serialized. Even synthetic recognized text stays in memory.
      let text = (try? result.get()) ?? ""
      let normalized = text.filter { !$0.isWhitespace }
      correct.append(sample.expected.allSatisfy { normalized.contains($0.filter { !$0.isWhitespace }) })
    }
    let warm = durations.dropFirst().sorted()
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let report: [String: Any] = [
      "schemaVersion": 1, "fixture": sample.id, "width": sample.width, "height": sample.height,
      "osMajor": os.majorVersion, "osMinor": os.minorVersion,
      "architecture": Self.architecture, "firstRequestMs": durations[0],
      "warmMedianMs": warm[warm.count / 2], "warmP95Ms": warm.last!,
      "samples": durations.count, "accurate": correct.allSatisfy { $0 },
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
    // The caller owns a fresh 0700 temporary directory. Refuse to overwrite an existing file.
    let url = URL(fileURLWithPath: output)
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    try data.write(to: url, options: [.withoutOverwriting])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    XCTAssertTrue(correct.allSatisfy { $0 }, "Generated fixture accuracy must not regress: \(id)")
  }

  private static var architecture: String {
    #if arch(arm64)
    "arm64"
    #else
    "x86_64"
    #endif
  }

  @MainActor
  private func makeImage(_ sample: Sample) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: sample.width, height: sample.height,
      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: sample.width, height: sample.height))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    defer { NSGraphicsContext.restoreGraphicsState() }
    for (index, line) in sample.lines.enumerated() {
      (line as NSString).draw(at: CGPoint(x: 24,
        y: CGFloat(sample.height) - 24 - sample.fontSize - CGFloat(index) * (sample.fontSize + 26)),
        withAttributes: [.font: NSFont.systemFont(ofSize: sample.fontSize), .foregroundColor: NSColor.black])
    }
    return try XCTUnwrap(context.makeImage())
  }
}
