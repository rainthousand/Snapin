import CoreGraphics
import XCTest

@testable import ScreenPin

final class PanelSelectionIndexTests: XCTestCase {
  private let local = CGRect(x: 0, y: 0, width: 640, height: 400)

  private func frozen(scale: CGFloat = 1, draw: (CGContext) -> Void) throws -> CGImage {
    let context = try XCTUnwrap(CGContext(data: nil, width: Int(local.width * scale),
      height: Int(local.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.scaleBy(x: scale, y: scale)
    context.setFillColor(gray: 0.97, alpha: 1)
    context.fill(local)
    draw(context)
    return try XCTUnwrap(context.makeImage())
  }

  func testRetinaSidebarAndNestedCardPreferSmallestVisiblePanel() throws {
    let card = CGRect(x: 290, y: 210, width: 210, height: 110)
    let screen = local.offsetBy(dx: -640, dy: 35)
    let image = try frozen(scale: 2) { ctx in
      ctx.setFillColor(gray: 0.80, alpha: 1)
      ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 400))
      ctx.setFillColor(red: 0.95, green: 0.68, blue: 0.56, alpha: 1)
      ctx.fill(card)
    }
    let index = PanelSelectionIndex.build(image: image, bounds: screen, windows: [screen])
    XCTAssertEqual(index.panel(at: CGPoint(x: -600, y: 150), in: screen),
      CGRect(x: -640, y: 35, width: 160, height: 400))
    XCTAssertEqual(index.panel(at: CGPoint(x: -300, y: 300), in: screen), card.offsetBy(dx: -640, dy: 35))
    XCTAssertEqual(index.panel(at: CGPoint(x: -100, y: 150), in: screen),
      CGRect(x: -480, y: 35, width: 480, height: 400))
  }

  func testRoundedCardInsetNearWindowEdgeKeepsItsOwnBorder() throws {
    let card = CGRect(x: 120, y: 6, width: 300, height: 140)
    let image = try frozen { ctx in
      ctx.setFillColor(gray: 0.68, alpha: 1)
      ctx.addPath(CGPath(roundedRect: card, cornerWidth: 14, cornerHeight: 14, transform: nil))
      ctx.fillPath()
    }
    let index = PanelSelectionIndex.build(image: image, bounds: local, windows: [local])
    let target = try XCTUnwrap(index.panel(at: CGPoint(x: 180, y: 80), in: local))
    XCTAssertEqual(target.minX, card.minX, accuracy: 1)
    XCTAssertEqual(target.minY, card.minY, accuracy: 1)
    XCTAssertEqual(target.maxX, card.maxX, accuracy: 1)
    XCTAssertEqual(target.maxY, card.maxY, accuracy: 1)
  }

  func testOccludedPanelFallsBackToBackWindow() throws {
    let back = local
    let front = CGRect(x: 180, y: 120, width: 120, height: 100)
    let image = try frozen { ctx in
      ctx.setFillColor(gray: 0.7, alpha: 1)
      ctx.fill(CGRect(x: 110, y: 70, width: 300, height: 220))
      ctx.setFillColor(gray: 0.4, alpha: 1)
      ctx.fill(front)
    }
    let index = PanelSelectionIndex.build(image: image, bounds: local, windows: [front, back])
    XCTAssertNil(index.panel(at: CGPoint(x: 130, y: 85), in: back))
    XCTAssertNil(index.panel(at: CGPoint(x: front.midX, y: front.midY), in: front))
  }

  func testTinyControlsAndTableRowsFallBackToWindow() throws {
    let image = try frozen { ctx in
      ctx.setFillColor(gray: 0.45, alpha: 1)
      ctx.fill(CGRect(x: 35, y: 344, width: 90, height: 26))
      for i in 1..<15 { ctx.fill(CGRect(x: 30, y: i * 20, width: 580, height: 1)) }
    }
    let index = PanelSelectionIndex.build(image: image, bounds: local, windows: [local])
    XCTAssertNil(index.panel(at: CGPoint(x: 70, y: 350), in: local))
    XCTAssertNil(index.panel(at: CGPoint(x: 311, y: 150), in: local))
  }

  func testShortStackOfFullWidthRowsCannotMergeIntoLargerTargets() throws {
    let image = try frozen { ctx in
      ctx.setFillColor(gray: 0.55, alpha: 1)
      for i in 1...6 { ctx.fill(CGRect(x: 0, y: i * 32, width: 640, height: 1)) }
    }
    let index = PanelSelectionIndex.build(image: image, bounds: local, windows: [local])
    XCTAssertNil(index.panel(at: CGPoint(x: 350, y: 80), in: local))
  }

  func testInsetWindowWithBottomPaneUsesWindowBounds() throws {
    let window = CGRect(x: 34, y: 28, width: 500, height: 310)
    let pane = CGRect(x: 34, y: 28, width: 500, height: 94)
    let image = try frozen { ctx in
      ctx.setFillColor(gray: 0.88, alpha: 1)
      ctx.fill(window)
      ctx.setFillColor(gray: 0.72, alpha: 1)
      ctx.fill(pane)
    }
    let index = PanelSelectionIndex.build(image: image, bounds: local, windows: [window])
    XCTAssertEqual(index.panel(at: CGPoint(x: 100, y: 41), in: window), pane)
    XCTAssertNil(index.panel(at: .zero, in: window))
  }
}
