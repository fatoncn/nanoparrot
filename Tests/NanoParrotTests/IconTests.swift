import AppKit
import XCTest
@testable import NanoParrotCore

final class IconTests: XCTestCase {
    func testDistinctRetinaFrames() throws {
        var frames = Set<Data>()
        func draw(_ frame: Int, _ severity: Severity, blink: Bool = false) throws {
            let icon = ParrotIconRenderer.image(frame: frame, severity: severity, blink: blink)
            XCTAssertEqual(icon.size, NSSize(width: 18, height: 18))
            XCTAssertEqual(icon.isTemplate, severity == .healthy)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = icon.size
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
            icon.draw(in: NSRect(origin: .zero, size: icon.size))
            let data = try XCTUnwrap(bitmap.bitmapData)
            let rowStride = bitmap.bytesPerRow
            var opaque = 0
            var rawPixels = Data(capacity: 36 * 36 * 4)
            for y in 0..<36 {
                for x in 0..<36 {
                    let offset = y * rowStride + x * 4
                    let alpha = data[offset + 3]
                    if alpha > 128 { opaque += 1 }
                    if x == 0 || x == 35 || y == 0 || y == 35 {
                        XCTAssertLessThanOrEqual(alpha, 32, "Clipped border pixel at (\(x), \(y)) frame=\(frame) severity=\(severity) blink=\(blink)")
                    }
                    rawPixels.append(data[offset])
                    rawPixels.append(data[offset + 1])
                    rawPixels.append(data[offset + 2])
                    rawPixels.append(alpha)
                }
            }
            XCTAssertTrue((300...900).contains(opaque), "Unexpected opaque pixel count \(opaque)")
            frames.insert(rawPixels)
        }
        for i in 0..<6 { try draw(i, .healthy) }
        try draw(0, .healthy, blink: true)
        try draw(0, .warning)
        try draw(0, .critical)
        XCTAssertEqual(frames.count, 9)
    }
}
