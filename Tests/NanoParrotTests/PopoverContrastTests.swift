import AppKit
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 离屏渲染，不创建窗口、不启动探测，也不切换图层或时间窗（会打开真实历史库）。
@MainActor
final class PopoverContrastTests: XCTestCase {
    private typealias RGB = [Double]

    private struct Bitmap {
        let rep: NSBitmapImageRep
        var width: Int { rep.pixelsWide }
        var height: Int { rep.pixelsHigh }

        func rgba(_ x: Int, _ y: Int) -> [Int] {
            let start = rep.bitmapData! + y * rep.bytesPerRow + x * 4
            return (0..<4).map { Int(start[$0]) }
        }
    }

    private static let schemes: [(name: String, appearance: NSAppearance.Name, isDark: Bool)] = [
        ("light", .aqua, false), ("dark", .darkAqua, true)
    ]
    /// `windowBackgroundColor` 在 macOS 14 / 15 与 26 上的取值，外加兜底色。
    private static let lightBases: [RGB] = [[1, 1, 1], [236, 236, 236].map { $0 / 255 }, [245, 245, 247].map { $0 / 255 }]
    private static let darkBases: [RGB] = [[30, 30, 30].map { $0 / 255 }, [50, 50, 50].map { $0 / 255 }]

    private var savedArguments: [String: Any] = [:]

    override func setUp() async throws {
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        var arguments = savedArguments
        arguments.merge([
            "display": "iconOnlyAlertOnIssue", "expandedMetrics": "cpu,memory", "directHost": "223.5.5.5",
            "proxyMode": ProxyChoice.systemAuto.rawValue
        ]) { $1 }
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    override func tearDown() async throws {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
    }

    // MARK: - 样本

    private func sampleModel() -> Monitor {
        let gib = 1_073_741_824.0
        var system = SystemMetrics()
        system.cpu = 95
        system.cpuUser = 71
        system.cpuSystem = 24
        system.cpuIdle = 5
        system.loadAverage = (14.2, 12.8, 10.6)
        system.topCPUProcesses = [("python3.12", "31.4%"), ("python3.12", "28.9%"), ("python3.12", "22.7%")]
            .enumerated().map { ProcessUsage(pid: Int32($0.offset + 1), name: $0.element.0, value: $0.element.1) }
        system.cpuProcessesReady = true
        system.memoryTotal = UInt64(48 * gib)
        system.memoryUsed = UInt64(31.6 * gib)
        system.memoryApp = UInt64(22.1 * gib)
        system.memoryWired = UInt64(4.3 * gib)
        system.memoryCompressed = UInt64(5.2 * gib)
        system.memoryCache = UInt64(12.4 * gib)
        system.swapUsed = UInt64(1.5 * gib)
        system.memoryPressurePercent = 38
        let vmName = SystemMetrics.processDisplayName(
            bundleIdentifier: "com.apple.Virtualization.VirtualMachine", localizedName: "limactl的"
        )
        system.topMemoryProcesses = [(vmName, "8.0G"), ("python3.12", "3.1G"), ("Safari", "1.9G")]
            .enumerated().map { ProcessUsage(pid: Int32($0.offset + 1), name: $0.element.0, value: $0.element.1) }
        system.applyDisk(DiskSnapshot(
            used: 850_000_000_000, available: 150_000_000_000, strictAvailable: 110_000_000_000,
            total: 1_000_000_000_000, externalVolumes: []
        ))
        system.download = 2_400_000
        system.upload = 310_000
        system.systemAlert = .cpuSustained(98)

        let model = Monitor(metrics: LiveMetrics(current: system))
        model.readings = [
            .gateway: .active("192.0.2.1", Measurement(avg: 3, jitter: 0.6, loss: 0)),
            .direct: .active("223.5.5.5", Measurement(avg: 14, jitter: 1.8, loss: 0)),
            .proxy: .active("proxy.example.org:8080", Measurement(avg: 182, jitter: 12, loss: 0))
        ]
        let end = Date(timeIntervalSince1970: 1_798_467_000)
        model.end = end
        model.buckets = (0..<60).map { index in
            let average = 14 + 5 * sin(Double(index) / 4) + (index == 41 ? 38 : 0)
            return Bucket(
                date: end.addingTimeInterval(Double(index - 60) * 15), average: average, maximum: average + 6,
                loss: index == 41 ? 40 : 0, samples: 5, responses: index == 41 ? 3 : 5
            )
        }
        return model
    }

    // MARK: - 渲染与测量

    private func render<Content: View>(_ content: Content, _ appearance: NSAppearance.Name) throws -> Bitmap {
        let view = NSHostingView(rootView: content)
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return try snapshot(view)
    }

    private func snapshot(_ view: NSView) throws -> Bitmap {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return Bitmap(rep: rep)
    }

    private func value(_ tone: Tone, _ isDark: Bool) -> Tone.Value { isDark ? tone.dark : tone.light }

    private func over(_ tone: Tone.Value, _ base: RGB) -> RGB {
        zip([tone.red, tone.green, tone.blue], base).map { $0 * tone.alpha + $1 * (1 - tone.alpha) }
    }

    private func contrast(_ a: RGB, _ b: RGB) -> Double {
        func luminance(_ color: RGB) -> Double {
            let linear = color.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func rgb(_ pixel: [Int]) -> RGB { pixel.prefix(3).map { Double($0) / 255 } }

    /// 区域内与底色反差最大的像素即字形笔画中心，抗锯齿边缘只会更低。
    private func strongestContrast(_ bitmap: Bitmap, x: Range<Int>, y: Range<Int>, on base: RGB) -> Double {
        var seen = Set<[Int]>()
        for row in y { for column in x { seen.insert(bitmap.rgba(column, row)) } }
        return seen.map { contrast(rgb($0), base) }.max() ?? 0
    }

    // MARK: - 用例

    func testBackgroundIsOpaqueAndIgnoresWindowBehind() throws {
        for scheme in Self.schemes {
            for expanded in [false, true] {
                let bitmap = try render(PopoverView(model: sampleModel(), expanded: expanded), scheme.appearance)
                var translucent = 0
                var leaking = 0
                let data = try XCTUnwrap(bitmap.rep.bitmapData)
                for y in 0..<bitmap.height {
                    for x in 0..<bitmap.width {
                        let pixel = data + y * bitmap.rep.bytesPerRow + x * 4
                        let alpha = Int(pixel[3])
                        if alpha != 255 { translucent += 1 }
                        // 预乘 alpha 位图叠在背窗上：前景 + 背窗 × (255 − alpha) / 255。
                        func composite(_ channel: Int, over window: Int) -> Int {
                            Int(pixel[channel]) + window * (255 - alpha) / 255
                        }
                        if composite(0, over: 255) != composite(0, over: 0)
                            || composite(1, over: 255) != composite(1, over: 0)
                            || composite(2, over: 255) != composite(2, over: 0) { leaking += 1 }
                    }
                }
                XCTAssertEqual(translucent, 0, "\(scheme.name) expanded=\(expanded) 存在半透明像素")
                XCTAssertEqual(leaking, 0, "\(scheme.name) expanded=\(expanded) 透出背窗")
                let base = contrast(rgb(bitmap.rgba(8, bitmap.height / 2)), scheme.isDark ? [1, 1, 1] : [0, 0, 0])
                XCTAssertGreaterThan(base, 10, "\(scheme.name) 底色深浅不对")
            }
        }
    }

    func testBackgroundFollowsLiveAppearanceChange() throws {
        let view = NSHostingView(rootView: PopoverView(model: sampleModel()))
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        let light = try snapshot(view).rgba(8, 8)
        view.appearance = NSAppearance(named: .darkAqua)
        view.layoutSubtreeIfNeeded()
        let dark = try snapshot(view).rgba(8, 8)
        XCTAssertGreaterThan(light[0], 200)
        XCTAssertLessThan(dark[0], 80)
    }

    func testPaletteContrastOnEverySystemBase() {
        for scheme in Self.schemes {
            let isDark = scheme.isDark
            func check(_ name: String, _ text: RGB, _ surface: RGB, atLeast limit: Double = 4.5) {
                let ratio = contrast(text, surface)
                XCTAssertGreaterThanOrEqual(ratio, limit, "\(scheme.name) \(name) = \(ratio)")
            }
            func solid(_ tone: Tone) -> RGB { over(value(tone, isDark), [0, 0, 0]) }

            for (name, style) in [("healthy", BadgeStyle.healthy), ("warning", .warning),
                                  ("critical", .critical), ("pending", .pending)] {
                check("胶囊 \(name)", solid(style.text), solid(style.fill))
            }
            for (name, tone) in [("选中文字", Palette.selectedText), ("选中警告", Palette.orangeText),
                                 ("选中严重", Palette.redText)] {
                check(name, solid(tone), solid(Palette.selectedFill))
            }
            check("输入框提示", solid(Palette.secondaryText), solid(Palette.field))

            for base in isDark ? Self.darkBases : Self.lightBases {
                let card = over(value(Palette.card, isDark), base)
                let surfaces = [
                    ("底板", base), ("卡片", card),
                    ("未选分段", over(value(Palette.segment, isDark), base)),
                    ("卡内未选分段", over(value(Palette.segment, isDark), card))
                ]
                // labelColor：85% 黑 / 白。
                let primary = Tone.Value(isDark ? 0xFFFFFF : 0x000000, 0.847)
                for (name, surface) in surfaces {
                    check("主文字/\(name)", over(primary, surface), surface)
                    check("次要文字/\(name)", solid(Palette.secondaryText), surface)
                    check("蓝字/\(name)", solid(Palette.blueText), surface)
                    check("橙字/\(name)", solid(Palette.orangeText), surface)
                    check("红字/\(name)", solid(Palette.redText), surface)
                }
                check("输入框描边", solid(Palette.fieldBorder), card, atLeast: 3)
            }
        }
    }

    func testRenderedBadgeContrast() throws {
        var warning = SystemMetrics()
        warning.systemAlert = .cpuSustained(98)
        let healthy: Samples = [.direct: .active("223.5.5.5", Measurement(avg: 14, jitter: 1, loss: 0))]
        let cases: [(String, Samples, SystemMetrics, BadgeStyle)] = [
            ("healthy", healthy, SystemMetrics(), .healthy),
            ("warning", healthy, warning, .warning),
            ("critical", [.direct: .active("223.5.5.5", Measurement())], SystemMetrics(), .critical),
            ("pending", [:], SystemMetrics(), .pending)
        ]
        for scheme in Self.schemes {
            for (name, readings, system, style) in cases {
                let badge = VerdictBadge(readings: readings, metrics: LiveMetrics(current: system))
                let bitmap = try render(badge.background { PopoverBackdrop() }, scheme.appearance)
                // 左内边距 8pt 中部没有文字，是纯填充色。
                let fill = rgb(bitmap.rgba(12, bitmap.height / 2))
                let expected = over(value(style.fill, scheme.isDark), [0, 0, 0])
                for (actual, wanted) in zip(fill, expected) {
                    XCTAssertEqual(actual, wanted, accuracy: 0.05, "\(scheme.name) \(name) 填充色")
                }
                let ratio = strongestContrast(
                    bitmap, x: 16..<(bitmap.width - 16), y: 8..<(bitmap.height - 8), on: fill
                )
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(scheme.name) \(name)")
            }
        }
    }

    func testRenderedSelectedSegmentsContrast() throws {
        for scheme in Self.schemes {
            let bitmap = try render(PopoverView(model: sampleModel()), scheme.appearance)
            let wanted = over(value(Palette.selectedFill, scheme.isDark), [0, 0, 0]).map { Int(($0 * 255).rounded()) }
            let data = try XCTUnwrap(bitmap.rep.bitmapData)
            func isFill(_ x: Int, _ y: Int) -> Bool {
                let pixel = data + y * bitmap.rep.bytesPerRow + x * 4
                return abs(Int(pixel[0]) - wanted[0]) <= 12 && abs(Int(pixel[1]) - wanted[1]) <= 12
                    && abs(Int(pixel[2]) - wanted[2]) <= 12
            }
            // 选中项填充连成的行段：第一段是「宽带」，第二段是「15分」。
            var bands: [(rows: Range<Int>, columns: Range<Int>)] = []
            var start: Int?
            var columns = (Int.max, 0)
            for y in 0...bitmap.height {
                let hits = y < bitmap.height ? (0..<bitmap.width).filter { isFill($0, y) } : []
                if hits.count > 60 {
                    if start == nil { start = y }
                    columns = (min(columns.0, hits[0]), max(columns.1, hits[hits.count - 1]))
                } else if let first = start {
                    bands.append((first..<y, columns.0..<columns.1))
                    start = nil
                    columns = (Int.max, 0)
                }
            }
            XCTAssertEqual(bands.count, 2, "\(scheme.name) 选中分段数量")
            for band in bands {
                let ratio = strongestContrast(
                    bitmap, x: (band.columns.lowerBound + 14)..<(band.columns.upperBound - 14),
                    y: (band.rows.lowerBound + 6)..<(band.rows.upperBound - 6), on: wanted.map { Double($0) / 255 }
                )
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(scheme.name) \(band)")
            }
        }
    }

    func testRenderedChartAxisContrast() throws {
        for scheme in Self.schemes {
            // TrendsChart 是图表 + 摘要两个并列视图，图表固定 96pt 在上。
            let chart = VStack(spacing: 0) { TrendsChart(model: sampleModel()) }
                .frame(width: 330)
                .background { PopoverBackdrop() }
            let bitmap = try render(chart, scheme.appearance)
            let base = rgb(bitmap.rgba(1, 1))
            let plotBottom = 96 * 2
            let regions = [
                ("左轴", 0..<24, 0..<plotBottom, Palette.blueText),
                ("右轴", (bitmap.width - 40)..<bitmap.width, 0..<plotBottom, Palette.redText),
                ("时间轴", 60..<(bitmap.width - 60), (plotBottom - 20)..<plotBottom, Palette.secondaryText)
            ]
            for (name, x, y, tone) in regions {
                let wanted = over(value(tone, scheme.isDark), [0, 0, 0])
                let ratio = strongestContrast(bitmap, x: x, y: y, on: base)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(scheme.name) \(name)")
                let usesTone = y.contains { row in
                    x.contains { column in
                        zip(rgb(bitmap.rgba(column, row)), wanted).allSatisfy { abs($0 - $1) < 0.08 }
                    }
                }
                XCTAssertTrue(usesTone, "\(scheme.name) \(name) 未使用指定前景色")
            }
        }
    }

    /// 仅在设置 `NANOPARROT_PREVIEW_DIR` 时写出整窗预览图。
    func testWritePreviewImages() throws {
        guard let directory = ProcessInfo.processInfo.environment["NANOPARROT_PREVIEW_DIR"] else { return }
        let suffix = "v021"
        for scheme in Self.schemes {
            let bitmap = try render(PopoverView(model: sampleModel(), version: "0.2.1"), scheme.appearance)
            let png = try XCTUnwrap(bitmap.rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("preview-\(scheme.name)-\(suffix).png"))
        }
    }
}

final class ProcessDisplayNameTests: XCTestCase {
    func testOnlyVirtualMachineServiceNameIsCompleted() {
        let vm = "com.apple.Virtualization.VirtualMachine"
        let cases: [(bundle: String?, name: String, expected: String)] = [
            (vm, "limactl的", "limactl 虚拟机"),
            (vm, "Example Host 的", "Example Host 虚拟机"),
            (vm, "的", "虚拟机"),
            (vm, " 的", "虚拟机"),
            (vm, "Virtual Machine Service", "Virtual Machine Service"),
            (vm, "limactl", "limactl"),
            (vm, "我的虚拟机", "我的虚拟机"),
            ("com.example.App", "我的", "我的"),
            ("com.apple.Virtualization.VirtualMachine.helper", "limactl的", "limactl的"),
            (nil, "limactl的", "limactl的")
        ]
        for item in cases {
            XCTAssertEqual(
                SystemMetrics.processDisplayName(bundleIdentifier: item.bundle, localizedName: item.name),
                item.expected
            )
        }
    }
}
