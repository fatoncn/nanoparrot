import AppKit
import XCTest
@testable import NanoParrotCore

final class IconTests: XCTestCase {
    /// 校验图像只含 1x / 2x 位图、四边无残留像素，并返回 2x 像素数据。
    private func pixels(_ frame: Int, _ severity: Severity, blink: Bool = false) throws -> Data {
        let label = "frame=\(frame) severity=\(severity) blink=\(blink)"
        let icon = ParrotIconRenderer.image(frame: frame, severity: severity, blink: blink)
        XCTAssertEqual(icon.size, NSSize(width: 18, height: 18))
        XCTAssertEqual(icon.isTemplate, severity == .healthy, label)
        let reps = icon.representations.compactMap { $0 as? NSBitmapImageRep }
        XCTAssertEqual(reps.count, icon.representations.count, "Lazy representation in \(label)")
        XCTAssertEqual(reps.map(\.pixelsWide), [18, 36], label)
        XCTAssertEqual(reps.map(\.pixelsHigh), [18, 36], label)
        var retina = Data()
        for rep in reps {
            XCTAssertEqual(rep.size, icon.size, label)
            let side = rep.pixelsWide
            // 健康态 1x 第 0 帧底边有轻微抗锯齿；其余位图四边必须完全透明。
            let limit = severity == .healthy && frame == 0 && side == 18 ? 32 : 0
            var opaque = 0
            retina.removeAll()
            for y in 0..<side {
                for x in 0..<side {
                    var pixel = [Int](repeating: 0, count: 4)
                    rep.getPixel(&pixel, atX: x, y: y)
                    if pixel[3] > 128 { opaque += 1 }
                    if x == 0 || x == side - 1 || y == 0 || y == side - 1 {
                        XCTAssertLessThanOrEqual(pixel[3], limit, "Clipped border pixel at (\(x), \(y)) \(side)px \(label)")
                    }
                    retina.append(contentsOf: pixel.map { UInt8(clamping: $0) })
                }
            }
            let area = side * side
            XCTAssertTrue((area * 23 / 100...area * 70 / 100).contains(opaque), "Unexpected opaque count \(opaque) \(label)")
        }
        return retina
    }

    func testEverySeverityHasSixDistinctBitmapFrames() throws {
        var all = Set<Data>()
        for severity in [Severity.healthy, .warning, .critical] {
            let frames = try Set((0..<SystemMetrics.nodFrameCount).map { try pixels($0, severity) })
            XCTAssertEqual(frames.count, 6, "\(severity)")
            all.formUnion(frames)
        }
        all.insert(try pixels(0, .healthy, blink: true))
        XCTAssertEqual(all.count, 19)
        // 告警态不眨眼。
        XCTAssertEqual(try pixels(0, .warning, blink: true), try pixels(0, .warning))
        XCTAssertEqual(try pixels(0, .critical, blink: true), try pixels(0, .critical))
    }
}
