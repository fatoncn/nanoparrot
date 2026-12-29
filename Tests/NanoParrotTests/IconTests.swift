import AppKit
import SwiftUI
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

    private static let menuStates: [(Severity, Bool)] = [(.healthy, false), (.healthy, true), (.warning, false), (.critical, false)]

    /// 定稿公式另写一份在本文件里，两边在同一系统上渲染后逐通道比较，不受各版 macOS 抗锯齿差异影响。
    func testMenuBitmapsMatchReferenceWithClearBorderAndFixedBase() throws {
        var bases = Set<Data>()
        var checked = 0
        for (severity, blink) in Self.menuStates {
            for frame in 0..<SystemMetrics.nodFrameCount {
                let icon = ParrotIconRenderer.image(frame: frame, severity: severity, blink: blink)
                for (index, scale) in [1, 2].enumerated() {
                    let label = "\(severity) blink=\(blink) frame=\(frame) @\(scale)x"
                    let rep = try XCTUnwrap(icon.representations[index] as? NSBitmapImageRep)
                    let side = 18 * scale
                    XCTAssertEqual(rep.pixelsWide, side, label)
                    let actual = rgba(try XCTUnwrap(rep.cgImage), side)
                    let expected = rgba(Reference.menu(frame: frame, severity: severity, blink: blink, scale: scale), side)
                    XCTAssertEqual(maxDifference(actual, expected), 0, label)

                    for i in 0..<side {
                        for pixel in [i, (side - 1) * side + i, i * side, i * side + side - 1] {
                            XCTAssertEqual(actual[pixel * 4 + 3], 0, "边缘不透明 \(label)")
                        }
                    }
                    if scale == 2 {
                        // 最低一行有墨的像素：只比 alpha，四态颜色不同。
                        let rows = (0..<side).map { y in (0..<side).map { actual[(y * side + $0) * 4 + 3] } }
                        let bottom = try XCTUnwrap(rows.lastIndex { $0.contains { $0 > 0 } })
                        bases.insert(Data([UInt8(bottom)] + rows[bottom]))
                    }
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 48)
        XCTAssertEqual(bases.count, 1, "24 张 @2x 位图底行应完全一致")
    }

    func testAppIconIsPureSingleInkAndMatchesReference() throws {
        let side = 1024
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("nanoparrot-icon-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["swift", root.appendingPathComponent("scripts/generate-icon.swift").path,
                             "--png", output.path, "--size", "\(side)"]
        // 不把测试进程的 sanitizer 注入传给脚本解释器。
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: output)))
        XCTAssertEqual([rep.pixelsWide, rep.pixelsHigh], [side, side])
        let actual = rgba(try XCTUnwrap(rep.cgImage), side)
        XCTAssertEqual(maxDifference(actual, rgba(Reference.appIcon(bird: true), side)), 0)
        assertOutlineMatchesMenuFrameZero(actual, side)

        // 内缩 6px 避开描边，只统计底牌内部。
        let mask = rgba(Reference.cardMask(inset: 6), side)
        let base = rgba(Reference.appIcon(bird: false), side)
        let ink = [0.11, 0.105, 0.10].map { $0 * 255 }
        var blush = 0
        var foreign = 0
        var dark = [Bool](repeating: false, count: side * side)
        for i in 0..<side * side where mask[i * 4 + 3] >= 128 {
            let color = (0..<3).map { Double(actual[i * 4 + $0]) }
            let high = color.max()!, low = color.min()!
            if high > 100, color[0] == high, (high - low) / high > 0.58, color[1] / color[0] < 0.75 { blush += 1 }
            // 每个像素都应落在「底牌色—墨色」连线上，偏离即第三种颜色。
            let span = (0..<3).map { Double(base[i * 4 + $0]) - ink[$0] }
            let t = (0..<3).map { (color[$0] - ink[$0]) * span[$0] }.reduce(0, +) / span.map { $0 * $0 }.reduce(0, +)
            if t < -0.03 || t > 1.03 || (0..<3).contains(where: { abs(color[$0] - ink[$0] - t * span[$0]) > 4 }) { foreign += 1 }
            dark[i] = color[0] < 140
        }
        XCTAssertEqual(blush, 0, "橘红腮红像素")
        XCTAssertEqual(foreign, 0, "第三色像素")

        // 鸟身、眼、上喙、下喙各成一块，没有碎墨屑。
        var blobs: [Int] = []
        for start in dark.indices where dark[start] {
            var stack = [start]
            var count = 0
            dark[start] = false
            while let i = stack.popLast() {
                count += 1
                for next in [i - 1, i + 1, i - side, i + side] where dark[next] {
                    dark[next] = false
                    stack.append(next)
                }
            }
            blobs.append(count)
        }
        XCTAssertEqual(blobs.count, 4, "\(blobs)")
        XCTAssertTrue(blobs.allSatisfy { $0 > 1000 }, "\(blobs)")
    }

    /// 每行最左 / 最右、每列最高 / 最低的墨点应与菜单栏第 0 帧放大 35 倍重合，只有下巴补缺和额尖削圆两小块例外。
    private func assertOutlineMatchesMenuFrameZero(_ icon: [UInt8], _ side: Int) {
        let zoom = 35
        let menuSide = 18 * zoom
        let menu = rgba(Reference.menu(frame: 0, severity: .healthy, blink: false, scale: zoom), menuSide)
        func menuInk(_ x: Int, _ y: Int) -> Bool {
            let (mx, my) = (x - 201, y - 198)
            guard (0..<menuSide).contains(mx), (0..<menuSide).contains(my) else { return false }
            return menu[(my * menuSide + mx) * 4 + 3] >= 128
        }
        // 底牌圆角外是透明像素，不算墨。
        func iconInk(_ x: Int, _ y: Int) -> Bool {
            let i = (y * side + x) * 4
            return icon[i + 3] == 255 && icon[i] < 140
        }
        let span = 110..<914
        let throat = (x: 595...622, y: 650...732), forehead = (x: 610...642, y: 526...554)
        for i in span {
            let edges: [(String, Int?, Int?, Bool)] = [
                ("左缘", span.first { menuInk($0, i) }, span.first { iconInk($0, i) }, false),
                ("右缘", span.last { menuInk($0, i) }, span.last { iconInk($0, i) }, throat.y.contains(i) || forehead.y.contains(i)),
                ("顶缘", span.first { menuInk(i, $0) }, span.first { iconInk(i, $0) }, false),
                ("底缘", span.last { menuInk(i, $0) }, span.last { iconInk(i, $0) }, throat.x.contains(i) || forehead.x.contains(i))
            ]
            for (name, expected, actual, exempt) in edges where !exempt {
                XCTAssertLessThanOrEqual(abs((expected ?? -1) - (actual ?? -1)), 1, "\(name) \(i)")
            }
        }
    }

    private func rgba(_ image: CGImage, _ side: Int) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: side * side * 4)
        data.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return data
    }

    private func maxDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        XCTAssertEqual(a.count, b.count)
        return zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }
}

/// 定稿图形的参考公式，独立于产品代码；路径用 SVG 式数字串记录（首点 + 每段三次曲线 6 个数）。
private enum Reference {
    typealias Map = (CGPoint) -> CGPoint

    static let crest = "5.6 6.6 5.8 4.6 4.4 3.4 2.7 3.4 2.0 3.4 1.9 2.6 2.5 2.3 5.4 0.5 9.8 1.2 10.8 5.6"
    static let body = """
        2.5 16.6 2.1 16.6 1.9 16.3 2.0 15.9 2.4 14.4 1.7 12.8 1.7 10.8 1.7 7.0 4.5 4.3 8.2 4.3 11.6 4.3 14.0 6.7 14.2 9.9 \
        14.2 12.2 13.2 13.9 12.0 14.7 11.6 15.0 11.6 15.5 11.7 15.9 11.8 16.3 11.6 16.6 11.2 16.6
        """
    static let upper = "13.0 9.3 14.9 8.5 17.0 9.9 16.75 12.5 16.7 13.2 16.05 13.35 15.65 12.85 15.0 12.15 14.1 12.2 13.1 12.2 12.4 11.6 12.3 9.9 13.0 9.3"
    static let lower = "13.0 12.95 13.7 12.85 14.4 12.9 14.85 13.4 14.6 14.3 13.7 14.5 13.1 14.1 12.8 13.8 12.8 13.3 13.0 12.95"
    // 以下三段按 1024 图坐标书写。
    static let chinPatch = "588 690 595 690 602 692 611 690 605 703 600.4 714 600.4 728 596 729 592 729 588 729 588 716 588 703 588 690"
    static let foreheadCut = "616 526 619 537 623 543.5 650 535.5 650 541 650 547 642 553 632 553 622 553 612 553"
    static let throatArc = "533 693.6 570 693.6 576 671 614 671"
    static let warningCrests = [
        "7.2 5.6 7.2 3.9 6.6 2.9 5.5 2.0 4.9 1.5 5.3 0.8 6.0 0.8 8.9 0.8 11.2 2.5 11.4 6.0",
        "4.4 6.6 4.5 5.3 3.8 4.5 2.7 4.0 2.0 3.6 2.2 2.9 2.9 2.8 5.2 2.5 7.4 3.6 8.0 5.8"
    ]
    static let criticalCrests = [
        "7.4 5.6 7.5 3.6 6.7 1.8 5.0 0.2 8.4 0.0 11.4 2.0 11.6 6.2 10.0 6.4 8.7 6.2 7.4 5.6",
        "3.9 7.2 3.9 5.4 2.9 3.9 1.0 2.7 4.0 2.3 6.8 3.5 7.8 5.8 6.5 6.4 5.2 6.9 3.9 7.2"
    ]
    static let openUpper = "13.1 8.5 15.1 7.6 17.3 9.0 17.1 11.9 17.05 12.7 16.4 12.9 16.0 12.35 15.4 11.5 14.4 11.3 13.2 11.3 12.5 10.8 12.4 9.1 13.1 8.5"
    static let openLower = "12.8 12.4 13.7 12.3 14.8 12.5 15.8 13.0 15.9 14.3 14.3 15.0 13.2 14.5 12.5 14.1 12.4 13.0 12.8 12.4"

    static func curve(_ text: String, _ map: Map = { $0 }) -> CGPath {
        let n = text.split(separator: " ").map { Double($0)! }
        let points = stride(from: 0, to: n.count, by: 2).map { map(CGPoint(x: n[$0], y: n[$0 + 1])) }
        let path = CGMutablePath()
        path.move(to: points[0])
        for i in stride(from: 1, to: points.count, by: 3) {
            path.addCurve(to: points[i + 2], control1: points[i], control2: points[i + 1])
        }
        path.closeSubpath()
        return path
    }

    static func turned(_ path: CGPath, _ degrees: Double, _ x: Double, _ y: Double) -> CGPath {
        var transform = CGAffineTransform(translationX: -x, y: -y)
            .concatenating(CGAffineTransform(rotationAngle: degrees * .pi / 180))
            .concatenating(CGAffineTransform(translationX: x, y: y))
        return path.copy(using: &transform)!
    }

    static func disc(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) -> CGPath {
        CGPath(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2), transform: nil)
    }

    static func fill(_ c: CGContext, _ path: CGPath) {
        c.addPath(path)
        c.fillPath()
    }

    static func line(_ c: CGContext, _ path: CGPath, _ width: CGFloat) {
        c.setLineWidth(width)
        c.addPath(path)
        c.strokePath()
    }

    static func cut(_ c: CGContext, _ body: () -> Void) {
        c.setBlendMode(.clear)
        body()
        c.setBlendMode(.normal)
    }

    static func canvas(_ side: Int, _ scale: CGFloat, _ body: (CGContext) -> Void) -> CGImage {
        let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.translateBy(x: 0, y: CGFloat(side))
        c.scaleBy(x: scale, y: -scale)
        body(c)
        return c.makeImage()!
    }

    static func useInk(_ c: CGContext, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) {
        let color = CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
        c.setFillColor(color)
        c.setStrokeColor(color)
        c.setLineCap(.round)
        c.setLineJoin(.round)
    }

    static func pose(frame: Int, calm: Bool) -> CGAffineTransform {
        let phase = Double(frame) * .pi / 3
        let nod = cos(phase), spring = sin(phase)
        return CGAffineTransform(translationX: 9 + (calm ? 0.55 : 0.3) * spring, y: 9 + (calm ? 0.7 : 0.4) * nod)
            .rotated(by: (calm ? 0.15 : 0.07) * nod + (calm ? 0.06 : 0.04) * spring)
            .scaledBy(x: calm ? 0.9 : 0.86, y: calm ? 0.9 : 0.86)
            .translatedBy(x: -9.05, y: calm ? -9 : -8.8)
    }

    /// 头颈轮廓：越靠下的点越跟随静止底座。
    static func neck(_ pose: CGAffineTransform) -> CGPath {
        let still = CGAffineTransform(translationX: 9, y: 8.76).scaledBy(x: 0.9, y: 0.9)
            .translatedBy(x: -9.05, y: -9).concatenating(pose.inverted())
        return curve(body) { point in
            let w = min(1, max(0, (point.y - 13) / 2.4)), q = point.applying(still)
            return CGPoint(x: point.x + (q.x - point.x) * w, y: point.y + (q.y - point.y) * w)
        }
    }

    static func menu(frame: Int, severity: Severity, blink: Bool, scale: Int) -> CGImage {
        canvas(18 * scale, CGFloat(scale)) { c in
            let spring = sin(Double(frame) * .pi / 3)
            let pose = Self.pose(frame: frame, calm: severity == .healthy)
            c.concatenate(pose)
            let neck = Self.neck(pose)
            switch severity {
            case .healthy:
                useInk(c, 0, 0, 0)
                fill(c, turned(curve(crest), -7 * spring, 8.5, 6))
                fill(c, neck)
                closedBeak(c)
                if blink {
                    let smile = CGMutablePath()
                    smile.move(to: CGPoint(x: 7.1, y: 10.9))
                    smile.addQuadCurve(to: CGPoint(x: 10.9, y: 10.9), control: CGPoint(x: 9, y: 7.7))
                    cut(c) { line(c, smile, 1.35) }
                } else {
                    cut(c) { fill(c, disc(8.75, 9.85, 2.35, 2.4)) }
                    fill(c, disc(9.42, 9.18, 1, 1))
                }
            case .warning:
                useInk(c, 1, 0.61, 0.06)
                warningCrests.forEach { fill(c, curve($0)) }
                fill(c, neck)
                openBeak(c, upper: -8, lower: 7, gap: 1.15)
                cut(c) { fill(c, disc(8.65, 9.9, 2.5, 2.55)) }
                fill(c, disc(8.7, 9.9, 0.85, 0.85))
                let shake = CGMutablePath()
                for (x1, y1, x2, y2) in [(13.638, 4.636, 14.068, 2.658), (14.842, 5.41, 16.132, 3.69), (15.53, 6.7, 17.078, 6.012)] {
                    shake.move(to: CGPoint(x: x1, y: y1))
                    shake.addLine(to: CGPoint(x: x2, y: y2))
                }
                line(c, shake, 0.989)
            case .critical:
                useInk(c, 1, 0.28, 0.25)
                criticalCrests.forEach { fill(c, curve($0)) }
                fill(c, neck)
                openBeak(c, upper: -13, lower: 11, gap: 1.2)
                let squint = CGMutablePath()
                squint.addLines(between: [CGPoint(x: 6.6, y: 7.8), CGPoint(x: 9.7, y: 9.9), CGPoint(x: 6.6, y: 12)])
                cut(c) { line(c, squint, 1.55) }
                let vein = CGMutablePath()
                for (x, y) in [(1.0, 1.0), (1.0, -1.0), (-1.0, 1.0), (-1.0, -1.0)] {
                    vein.move(to: CGPoint(x: 15.25 + x * 0.8, y: 3.8 + y * 2.1))
                    vein.addQuadCurve(to: CGPoint(x: 15.25 + x * 2.1, y: 3.8 + y * 0.8),
                                      control: CGPoint(x: 15.25 + x * 0.8, y: 3.8 + y * 0.8))
                }
                line(c, vein, 0.9)
            }
        }
    }

    static func closedBeak(_ c: CGContext) {
        let shift: Map = { CGPoint(x: $0.x + 0.1, y: $0.y - 0.4) }
        let top = curve(upper, shift), bottom = curve(lower, shift)
        cut(c) {
            line(c, top, 1.1)
            line(c, bottom, 1.1 * 2 / 3)
        }
        fill(c, top)
        fill(c, bottom)
    }

    static func openBeak(_ c: CGContext, upper: Double, lower: Double, gap: CGFloat) {
        let top = turned(curve(openUpper), upper, 13, 11.3), bottom = turned(curve(openLower), lower, 13, 11.3)
        cut(c) {
            line(c, top, gap)
            line(c, bottom, gap)
        }
        fill(c, top)
        fill(c, bottom)
    }

    // MARK: - 应用图标

    static func card(inset: CGFloat, radius: CGFloat) -> CGPath {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .path(in: CGRect(x: 100, y: 100, width: 824, height: 824).insetBy(dx: inset, dy: inset)).cgPath
    }

    static func cardMask(inset: CGFloat) -> CGImage {
        canvas(1024, 1) { fill($0, card(inset: inset, radius: 185.4 - inset)) }
    }

    static func appIcon(bird: Bool) -> CGImage {
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        return canvas(1024, 1) { c in
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0.08, 0.09, 0.14, 0.24))
            c.setFillColor(color(1, 0.96, 0.88))
            fill(c, card(inset: 0, radius: 185.4))
            c.restoreGState()

            c.saveGState()
            c.addPath(card(inset: 0, radius: 185.4))
            c.clip()
            let base = [color(1, 0.985, 0.945), color(0.995, 0.935, 0.805), color(0.975, 0.815, 0.515)] as CFArray
            c.drawLinearGradient(CGGradient(colorsSpace: space, colors: base, locations: [0, 0.56, 1])!,
                                 start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
            let glow = [color(1, 1, 1, 0.78), color(1, 0.99, 0.96, 0)] as CFArray
            let center = CGPoint(x: 525, y: 545)
            c.drawRadialGradient(CGGradient(colorsSpace: space, colors: glow, locations: [0, 1])!, startCenter: center, startRadius: 0,
                                 endCenter: center, endRadius: 340, options: [.drawsBeforeStartLocation])
            c.setStrokeColor(color(1, 1, 1, 0.65))
            line(c, card(inset: 3, radius: 182.9), 4)
            c.setStrokeColor(color(0.68, 0.43, 0.12, 0.30))
            line(c, card(inset: 1.5, radius: 184.2), 3)
            c.restoreGState()

            guard bird else { return }
            c.translateBy(x: 201, y: 198)
            c.scaleBy(x: 35, y: 35)
            c.beginTransparencyLayer(auxiliaryInfo: nil)
            useInk(c, 0.11, 0.105, 0.10)
            openFaceBird(c)
            c.endTransparencyLayer()
        }
    }

    /// 菜单栏第 0 帧的轮廓与姿态，头颈等厚内缩成白脸，眼睛改为实心圆挖小高光。
    static func openFaceBird(_ c: CGContext) {
        let pose = Self.pose(frame: 0, calm: true)
        var fromIcon = pose.concatenating(CGAffineTransform(a: 35, b: 0, c: 0, d: 35, tx: 201, ty: 198)).inverted()
        func band(_ path: CGPath, _ width: CGFloat) -> CGPath {
            path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        }
        let neck = Self.neck(pose)
        var face = neck.subtracting(band(neck, 3.2))
        face = face.subtracting(band(face, 1.2))
        face = face.union(band(face, 1.2))
        let n = throatArc.split(separator: " ").map { Double($0)! }
        let throat = CGMutablePath()
        throat.move(to: CGPoint(x: n[0], y: n[1]))
        throat.addCurve(to: CGPoint(x: n[6], y: n[7]), control1: CGPoint(x: n[2], y: n[3]), control2: CGPoint(x: n[4], y: n[5]))
        for (x, y) in [(626.0, 671.0), (626, 599), (473, 599), (473, 693.6)] { throat.addLine(to: CGPoint(x: x, y: y)) }
        throat.closeSubpath()

        c.concatenate(pose)
        fill(c, curve(crest))
        fill(c, neck)
        fill(c, curve(chinPatch).copy(using: &fromIcon)!)
        cut(c) {
            fill(c, face.union(throat.copy(using: &fromIcon)!))
            fill(c, curve(foreheadCut).copy(using: &fromIcon)!)
        }
        closedBeak(c)
        fill(c, disc(8.75, 9.85, 2.35, 2.4))
        cut(c) { fill(c, disc(9.42, 9.18, 0.75, 0.75)) }
    }
}
