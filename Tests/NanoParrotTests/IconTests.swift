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
            let opaque = (0..<1296).filter { data[$0 * 4 + 3] > 128 }.count
            XCTAssertTrue((300...900).contains(opaque))
            frames.insert(Data(bytes: data, count: bitmap.bytesPerRow * 36))
        }
        for i in 0..<6 { try draw(i, .healthy) }
        try draw(0, .healthy, blink: true)
        try draw(0, .warning)
        try draw(0, .critical)
        XCTAssertEqual(frames.count, 9)
    }
}
