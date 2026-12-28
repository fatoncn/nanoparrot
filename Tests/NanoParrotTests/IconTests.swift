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
            var opaque = 0
            retina.removeAll()
            for y in 0..<side {
                for x in 0..<side {
                    var pixel = [Int](repeating: 0, count: 4)
                    rep.getPixel(&pixel, atX: x, y: y)
                    if pixel[3] > 128 { opaque += 1 }
                    if x == 0 || x == side - 1 || y == 0 || y == side - 1 {
                        XCTAssertEqual(pixel[3], 0, "Clipped border pixel at (\(x), \(y)) \(side)px \(label)")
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
        for (severity, blink) in [(Severity.healthy, false), (.healthy, true), (.warning, false), (.critical, false)] {
            let frames = try Set((0..<SystemMetrics.nodFrameCount).map { try pixels($0, severity, blink: blink) })
            XCTAssertEqual(frames.count, 6, "\(severity) blink=\(blink)")
            all.formUnion(frames)
        }
        XCTAssertEqual(all.count, 24)
        // 告警态不眨眼。
        XCTAssertEqual(try pixels(0, .warning, blink: true), try pixels(0, .warning))
        XCTAssertEqual(try pixels(0, .critical, blink: true), try pixels(0, .critical))
    }

    /// 警告与严重是两套表情和符号，不只是换色：只比较 alpha，忽略颜色。
    func testWarningAndCriticalDifferInShape() throws {
        func alphas(_ frame: Int, _ severity: Severity) throws -> [Int] {
            let data = try pixels(frame, severity)
            return stride(from: 3, to: data.count, by: 4).map { Int(data[$0]) }
        }
        for frame in 0..<SystemMetrics.nodFrameCount {
            let changed = try zip(alphas(frame, .warning), alphas(frame, .critical)).filter { abs($0 - $1) > 128 }.count
            // 36×36 位图中至少 5% 的像素由实变空或由空变实。
            XCTAssertGreaterThan(changed, 36 * 36 / 20, "frame=\(frame)")
        }
    }
}
