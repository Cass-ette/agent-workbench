import AppKit
import XCTest
@testable import AgentWorkbench

final class AntigravityTests: XCTestCase {
    @MainActor
    func testToolbarIconRendersVisibleBrandColorsInAppKit() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let image = try XCTUnwrap(NSImage(contentsOf: root.appendingPathComponent("Resources/Harness/agy.pdf")))
        let size = 36 // 18 points at Retina scale
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size), from: .zero,
                   operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        var visibleColors = 0
        for x in 0..<size {
            for y in 0..<size {
                if let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.5,
                   color.saturationComponent > 0.2 { visibleColors += 1 }
            }
        }
        XCTAssertGreaterThan(visibleColors, size * size / 5)
    }

    func testNativeHistoryRecognizesIDsAndPreservesTitle() throws {
        let id = UUID().uuidString.lowercased()
        let text = """
        Saved conversations: 1 (total 4.5 KB)
        ID                                    SIZE      MODIFIED          STATUS  TITLE
        \(id)  4.5 KB    2026-11-29 10:20  idle    Compare two papers
        """
        let records = try AntigravityCLI.parseList(text)
        XCTAssertEqual(records, [AgyConversation(id: id, modified: "2026-11-29 10:20", status: "idle", title: "Compare two papers")])
        XCTAssertThrowsError(try AntigravityCLI.parseList("Unsupported format"))
    }
}
