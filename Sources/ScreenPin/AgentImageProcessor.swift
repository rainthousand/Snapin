import CoreGraphics
import CryptoKit
import Foundation
import SnapinAgentProtocol
import Vision

enum AgentImageProcessor {
  struct Output: @unchecked Sendable {
    let image: CGImage
    let png: Data
    let sha256: String
    var ocr: OCRDocument?
  }

  nonisolated static func process(
    _ source: CGImage, maximumDimension: Int?, includeOCR: Bool, preserveDimensions: Bool = false
  ) throws -> Output {
    let image = try outputImage(source, maximumDimension: maximumDimension, preserveDimensions: preserveDimensions)
    var result = try encode(image, ocr: nil)
    if includeOCR { result.ocr = try recognizeText(in: image) }
    return result
  }

  nonisolated static func outputImage(_ source: CGImage, maximumDimension: Int?,
    preserveDimensions: Bool = false) throws -> CGImage {
    try Task.checkCancellation()
    let limit = maximumDimension ?? 2_048
    guard (preserveDimensions || (256...4_096).contains(limit)), source.width > 0, source.height > 0,
      Double(source.width) * Double(source.height) <= 60_000_000
    else { throw AgentImageProcessingError.invalidDimensions }
    if preserveDimensions {
      guard Double(source.width) * Double(source.height) <= 6_000_000,
        max(source.width, source.height) <= 16_384 else { throw AgentImageProcessingError.invalidDimensions }
    }
    return preserveDimensions ? source : try resized(source, maximumDimension: limit)
  }

  nonisolated static func encode(_ image: CGImage, ocr: OCRDocument?) throws -> Output {
    try Task.checkCancellation()
    let png = try ImageEncoding.png(image)
    try Task.checkCancellation()
    guard png.count <= AgentArtifactStore.defaultMaximumEncodedBytes else {
      throw AgentImageProcessingError.encodedImageTooLarge
    }
    let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
    return Output(image: image, png: png, sha256: digest,
      ocr: ocr)
  }

  nonisolated private static func resized(
    _ source: CGImage, maximumDimension: Int
  ) throws -> CGImage {
    let largest = max(source.width, source.height)
    guard largest > maximumDimension else { return source }
    let ratio = CGFloat(maximumDimension) / CGFloat(largest)
    let width = max(1, Int((CGFloat(source.width) * ratio).rounded()))
    let height = max(1, Int((CGFloat(source.height) * ratio).rounded()))
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw AgentImageProcessingError.allocationFailed }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let output = context.makeImage() else {
      throw AgentImageProcessingError.allocationFailed
    }
    return output
  }

  nonisolated static func recognizeText(in image: CGImage) throws -> OCRDocument {
    try Task.checkCancellation()
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    let preferred = ["zh-Hans", "zh-Hant", "en-US"]
    let supported = try request.supportedRecognitionLanguages()
    request.recognitionLanguages = preferred.filter(supported.contains)
    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    try Task.checkCancellation()
    let observations = (request.results ?? []).prefix(512)
    let blocks = observations.compactMap { observation -> OCRBlock? in
      guard let candidate = observation.topCandidates(1).first else { return nil }
      let bounds = observation.boundingBox
      return OCRBlock(
        text: candidate.string, confidence: Double(candidate.confidence),
        boundingBoxPixels: RectValue(
          x: bounds.minX * Double(image.width),
          y: (1 - bounds.maxY) * Double(image.height),
          width: bounds.width * Double(image.width),
          height: bounds.height * Double(image.height)))
    }
    let ordered = blocks.sorted {
      if abs($0.boundingBoxPixels.y - $1.boundingBoxPixels.y) > Double(image.height) * 0.015 {
        return $0.boundingBoxPixels.y < $1.boundingBoxPixels.y
      }
      return $0.boundingBoxPixels.x < $1.boundingBoxPixels.x
    }
    return OCRDocument(text: ordered.map(\.text).joined(separator: "\n"), blocks: ordered)
  }
}

enum AgentImageProcessingError: Error, LocalizedError {
  case invalidDimensions
  case allocationFailed
  case encodedImageTooLarge

  var errorDescription: String? {
    switch self {
    case .invalidDimensions: "Requested Agent capture dimensions exceed the safety limit."
    case .allocationFailed: "Agent capture image could not be resized."
    case .encodedImageTooLarge: "Encoded Agent capture exceeds the 12 MB safety limit."
    }
  }
}
