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
            guard x >= 0, x < width, y >= 0, y < height else {
                XCTFail("Bitmap out-of-bounds pixel access (\(x), \(y)) in \(width)x\(height)")
                return [0, 0, 0, 255]
            }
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

    private var tempSuites: [String] = []

    override func tearDown() async throws {
        for suite in tempSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        tempSuites.removeAll()
    }

    private func makeDefaults(proxy: ProxyChoice = .systemAuto, proxyHost: String = "") -> UserDefaults {
        let suite = "com.fatoncn.nanoparrot.contrast.\(UUID().uuidString)"
        tempSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("iconOnlyAlertOnIssue", forKey: "display")
        defaults.set("cpu,memory", forKey: "expandedMetrics")
        defaults.set(proxy.rawValue, forKey: "proxyMode")
        defaults.set(proxyHost, forKey: "proxyHost")
        defaults.set("8080", forKey: "proxyPort")
        return defaults
    }

    // MARK: - 样本

    private func processes(_ rows: [(name: String, value: String)]) -> [ProcessUsage] {
        rows.enumerated().map { ProcessUsage(pid: Int32($0.offset + 1), name: $0.element.name, value: $0.element.value) }
    }

    private func sampleModel(defaults: UserDefaults? = nil, alert: SystemAlert? = .cpuSustained(98)) -> Monitor {
        let prefs = defaults ?? makeDefaults()
        let gib = 1_073_741_824.0
        var system = SystemMetrics()
        system.cpu = 95
        system.cpuUser = 71
        system.cpuSystem = 24
        system.cpuIdle = 5
        system.loadAverage = (14.2, 12.8, 10.6)
        system.topCPUProcesses = processes([("python3.12", "31.4%"), ("python3.12", "28.9%"), ("python3.12", "22.7%")])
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
        system.topMemoryProcesses = processes([(vmName, "8.0G"), ("python3.12", "3.1G"), ("Safari", "1.9G")])
        system.applyDisk(DiskSnapshot(
            used: 850_000_000_000, available: 150_000_000_000, strictAvailable: 110_000_000_000,
            total: 1_000_000_000_000, externalVolumes: []
        ))
        system.download = 2_400_000
        system.upload = 310_000
        system.systemAlert = alert

        let sites = ProbeSite.defaultSites
        let model = Monitor(metrics: LiveMetrics(current: system), defaults: prefs)
        model.gatewayReading = GatewayReading(
            state: .active(address: "192.0.2.1"),
            measurement: Measurement(avg: 3, jitter: 0.6, loss: 0, disconnected: false, severity: .healthy)
        )
        model.readings = [
            SiteReading(site: sites[0], target: "直连 · connect.rom.miui.com", measurement: Measurement(avg: 14, jitter: 1.8, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[1], target: "直连 · detectportal.firefox.com", measurement: Measurement(avg: 198, jitter: 12, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[2], target: "proxy.example.org:8080 · www.gstatic.com", measurement: Measurement(avg: 182, jitter: 12, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[3], target: "proxy.example.org:8080 · github.githubassets.com", measurement: Measurement(avg: 236, jitter: 15, loss: 0, disconnected: false, severity: .healthy))
        ]
        model.end = Date(timeIntervalSince1970: 1_798_467_000)
        model.series = [
            ChartFixture.series(slot: 0, level: 3, end: model.end), ChartFixture.series(slot: 1, level: 24, end: model.end),
            ChartFixture.series(slot: 3, level: 198, end: model.end, outageAt: 41),
            ChartFixture.series(slot: 2, level: 182, end: model.end), ChartFixture.series(slot: 4, level: 236, end: model.end)
        ]
        return model
    }

    // MARK: - 渲染与测量

    private func render<Content: View>(_ content: Content, _ appearance: NSAppearance.Name) throws -> Bitmap {
        try snapshot(host(content, appearance))
    }

    private func host<Content: View>(_ content: Content, _ appearance: NSAppearance.Name) -> NSView {
        let view = NSHostingView(rootView: content)
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return view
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

    /// 单个文字区域的对比度：底色取区域内出现最多的颜色。区域须避开描边与相邻文字。
    private func textContrast(_ bitmap: Bitmap, x: Range<Int>, y: Range<Int>) throws -> Double {
        var counts: [[Int]: Int] = [:]
        for row in y { for column in x { counts[bitmap.rgba(column, row), default: 0] += 1 } }
        let base = rgb(try XCTUnwrap(counts.max { $0.value < $1.value }).key)
        return try XCTUnwrap(counts.keys.map { contrast(rgb($0), base) }.max())
    }

    /// 分段内最右一簇文字（状态数字）的列范围；名称与数字之间的空隙远宽于字符间隙。
    private func trailingTextColumns(_ bitmap: Bitmap, x: Range<Int>, y: Range<Int>) throws -> Range<Int> {
        let fill = bitmap.rgba(x.lowerBound, y.lowerBound)
        let inked = x.filter { column in
            y.contains { row in zip(bitmap.rgba(column, row), fill).contains { abs($0 - $1) > 24 } }
        }
        let last = try XCTUnwrap(inked.last)
        var first = last
        for column in inked.reversed() {
            if first - column > 8 { break }
            first = column
        }
        return first..<(last + 1)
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
                // 折线与图例只画在底板上，卡片一并校验以便挪动。
                for (index, tone) in Palette.series.enumerated() {
                    check("折线\(index + 1)/底板", solid(tone), base)
                    check("折线\(index + 1)/卡片", solid(tone), card)
                }
                // 折线是图形而非文字，叠在丢包柱上按 3:1 要求；柱子本身也要能从底板上看出来。
                let bar = over(value(Palette.lossBar, isDark), base)
                for (index, tone) in Palette.series.enumerated() {
                    check("折线\(index + 1)/丢包柱", solid(tone), bar, atLeast: 3)
                }
                check("丢包柱/底板", bar, base, atLeast: 1.3)
                check("输入框描边", solid(Palette.fieldBorder), card, atLeast: 3)
            }
        }
    }

    /// 多条线叠在一起时靠色相区分：任意两色的 HSV 色相至少相差 55°，深色下不能偏粉白。
    func testSeriesColorsAreFarApartInHue() {
        func hsv(_ tone: Tone.Value) -> (hue: Double, saturation: Double) {
            let color = NSColor(srgbRed: tone.red, green: tone.green, blue: tone.blue, alpha: 1)
            return (Double(color.hueComponent) * 360, Double(color.saturationComponent))
        }
        XCTAssertEqual(Palette.series.count, 4)
        for scheme in Self.schemes {
            let colors = Palette.series.map { hsv(value($0, scheme.isDark)) }
            for (index, first) in colors.enumerated() {
                for (offset, second) in colors.enumerated().dropFirst(index + 1) {
                    let raw = abs(first.hue - second.hue)
                    let gap = min(raw, 360 - raw)
                    XCTAssertGreaterThanOrEqual(gap, 55, "\(scheme.name) 折线\(index + 1) 与折线\(offset + 1)")
                }
                if scheme.isDark {
                    XCTAssertGreaterThanOrEqual(first.saturation, 0.45, "深色折线\(index + 1) 饱和度")
                }
            }
        }
    }

    func testRenderedBadgeContrast() throws {
        var warning = SystemMetrics()
        warning.systemAlert = .cpuSustained(98)
        var throttled = SystemMetrics()
        throttled.systemAlert = .cpuSustained(98, thermallyThrottled: true)
        let sites = ProbeSite.defaultSites
        let healthy: [SiteReading] = [
            SiteReading(site: sites[0], target: sites[0].url, measurement: Measurement(avg: 14, jitter: 1, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[1], target: sites[1].url, measurement: Measurement(avg: 210, jitter: 4, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[2], target: sites[2].url, measurement: Measurement(avg: 180, jitter: 3, loss: 0, disconnected: false, severity: .healthy))
        ]
        let allDown: [SiteReading] = sites.map {
            SiteReading(site: $0, target: $0.url, measurement: Measurement())
        }
        let firstTickAllFailed: [SiteReading] = sites.map {
            SiteReading(
                site: $0,
                target: $0.url,
                measurement: Measurement(avg: nil, max: nil, jitter: nil, loss: 100, disconnected: false, severity: .healthy)
            )
        }
        let cases: [(String, [SiteReading], SystemMetrics, BadgeStyle)] = [
            ("healthy", healthy, SystemMetrics(), .healthy),
            ("warning", healthy, warning, .warning),
            ("critical", allDown, SystemMetrics(), .critical),
            ("cpu-throttled", healthy, throttled, .critical),
            ("pending", [], SystemMetrics(), .pending),
            ("pending-first-tick-failed", firstTickAllFailed, SystemMetrics(), .pending)
        ]
        for scheme in Self.schemes {
            // 热降频文案与普通满载等宽，不会挤占弹窗头部。
            let widths = [warning, throttled].map { system in
                host(VerdictBadge(readings: healthy, metrics: LiveMetrics(current: system)), scheme.appearance)
                    .fittingSize.width
            }
            XCTAssertEqual(widths[0], widths[1], accuracy: 1, "\(scheme.name) CPU 徽章宽度")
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
            // 选中项填充连成的行段：第一段是「宽带」层，第二段是「15分」。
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

    /// 状态数字逐个单测，避免同一分段内更醒目的名称掩盖它。
    func testRenderedLayerStatusContrast() throws {
        // 三个分段等宽：内容区 28…688px，间距 12px。
        let tabs = [28..<240, 252..<464, 476..<688]
        let sites = ProbeSite.defaultSites
        func gateway(_ avg: Double?) -> GatewayReading {
            GatewayReading(state: .active(address: "192.0.2.1"), measurement: avg.map {
                Measurement(avg: $0, jitter: 1, loss: 0, disconnected: false, severity: .healthy)
            } ?? Measurement())
        }
        func ok(_ site: ProbeSite, _ value: Double) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement(avg: value, jitter: 2, loss: 0, disconnected: false, severity: .healthy))
        }
        func warn(_ site: ProbeSite, _ value: Double) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement(avg: value, jitter: 15, loss: 13.3, disconnected: false, severity: .warning))
        }
        func down(_ site: ProbeSite) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement())
        }
        let cases: [(name: String, gateway: GatewayReading, readings: [SiteReading], tones: [Tone])] = [
            ("正常", gateway(12), [ok(sites[0], 215), ok(sites[2], 182)], [Palette.secondaryText, Palette.selectedText, Palette.secondaryText]),
            ("选中告警", gateway(nil), [ok(sites[0], 20), warn(sites[1], 560), down(sites[2])], [Palette.orangeText, Palette.orangeText, Palette.redText]),
            ("选中断开", .noRoute, [down(sites[0]), down(sites[1]), warn(sites[2], 620)], [Palette.secondaryText, Palette.redText, Palette.orangeText])
        ]
        for scheme in Self.schemes {
            for item in cases {
                let model = sampleModel()
                model.gatewayReading = item.gateway
                model.readings = item.readings
                let bitmap = try render(PopoverView(model: model), scheme.appearance)
                let fill = over(value(Palette.selectedFill, scheme.isDark), [0, 0, 0])
                // 「宽带」左内边距内没有文字，首段连续的选中底色即分段行。
                let rows = (0..<bitmap.height).drop { row in
                    !zip(rgb(bitmap.rgba(260, row)), fill).allSatisfy { abs($0 - $1) < 0.05 }
                }
                let top = try XCTUnwrap(rows.first)
                let y = (top + 8)..<(top + 40)
                for (index, tab) in tabs.enumerated() {
                    let label = "\(scheme.name) \(item.name) 分段\(index)"
                    let x = try trailingTextColumns(bitmap, x: (tab.lowerBound + 14)..<(tab.upperBound - 14), y: y)
                    XCTAssertTrue((14...80).contains(x.count), "\(label) 数字区宽 \(x.count)px")
                    XCTAssertGreaterThanOrEqual(try textContrast(bitmap, x: x, y: y), 4.5, label)
                    let wanted = over(value(item.tones[index], scheme.isDark), [0, 0, 0])
                    let usesTone = y.contains { row in
                        x.contains { column in
                            zip(rgb(bitmap.rgba(column, row)), wanted).allSatisfy { abs($0 - $1) < 0.2 }
                        }
                    }
                    XCTAssertTrue(usesTone, "\(label) 未使用指定前景色")
                }
            }
        }
    }

    /// 只覆盖自绘标签、分段与输入框；复选框、按钮和禁用态等系统原生控件外观由系统决定，不在此断言。
    func testRenderedSettingsContrast() throws {
        for scheme in Self.schemes {
            func check(_ bitmap: Bitmap, _ regions: [(name: String, left: CGFloat, right: CGFloat, midY: CGFloat)]) throws {
                for region in regions {
                    let mid = Int(region.midY * 2)
                    let ratio = try textContrast(
                        bitmap, x: Int(region.left * 2)..<Int(region.right * 2), y: (mid - 14)..<(mid + 14)
                    )
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(scheme.name) \(region.name)")
                }
            }

            // 主面板设置卡自下而上：软件更新（距底 65pt）、登录时启动（93pt）、菜单栏（121pt）。
            let model = sampleModel(alert: nil)
            let popover = host(PopoverView(model: model, expanded: true), scheme.appearance)
            try OffscreenPopover.scrollToBottom(popover, naturalHeight: model.measuredContentHeight)
            let bottom = popover.bounds.maxY
            try check(try snapshot(popover), [
                ("菜单栏标签", 24, 78, bottom - 121), ("选中分段", 90, 157, bottom - 121),
                ("未选分段", 176, 242, bottom - 121), ("当前版本", 84, 155, bottom - 65)
            ])

            let settingsModel = sampleModel(defaults: makeDefaults(proxy: .manual))
            let shortcuts = AppShortcutManager(defaults: makeDefaults())
            let settings = host(
                SettingsWindowView(model: settingsModel, shortcuts: shortcuts, navigation: SettingsNavigation(),
                                   initialEditorMode: .editing("cn-direct"))
                    .frame(height: 560),
                scheme.appearance
            )
            let bitmap = try snapshot(settings)
            func midY(_ text: String) throws -> CGFloat {
                let field = try XCTUnwrap(OffscreenPopover.editableFields(in: settings).first { $0.stringValue == text })
                return field.convert(field.bounds, to: settings).midY
            }
            let nameY = try midY("大陆")
            let proxyY = try midY("8080")
            try check(bitmap, [
                ("选中页签", 30, 250, 23), ("未选页签", 290, 510, 23),
                ("站点名称标签", 28, 80, nameY), ("站点名称", 98, 200, nameY),
                ("系统代理标签", 28, 80, proxyY - 28), ("代理主机输入框提示", 98, 240, proxyY)
            ])
        }
    }

    func testRenderedChartAxisContrast() throws {
        for scheme in Self.schemes {
            // TrendsChart 是图表 (96pt + 4pt 顶部留白 = 100pt) + 摘要两个并列视图。
            let chart = VStack(spacing: 0) { TrendsChart(model: sampleModel()) }
                .frame(width: 330)
                .background { PopoverBackdrop() }
            let bitmap = try render(chart, scheme.appearance)
            let base = rgb(bitmap.rgba(1, 1))
            let plotBottom = 100 * 2
            let regions = [
                ("左轴", 0..<40, 0..<(plotBottom - 24), Palette.secondaryText),
                ("时间轴", 60..<(bitmap.width - 60), (plotBottom - 24)..<plotBottom, Palette.secondaryText)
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

    /// 图表区内指定横向比例处、自下而上第 `level` 高度的像素是否为丢包柱底色。
    private func isLossBar(_ bitmap: Bitmap, x: CGFloat, level: CGFloat, isDark: Bool) -> Bool {
        let base = rgb(bitmap.rgba(1, 1))
        let bar = over(value(Palette.lossBar, isDark), base)
        // 图表顶部留白 4pt，绘图区高约 78pt，下方是时间轴。
        let pixel = rgb(bitmap.rgba(Int(x * CGFloat(bitmap.width)), Int((4 + 78 * (1 - level)) * 2)))
        return zip(pixel, bar).allSatisfy { abs($0 - $1) < 0.03 }
    }

    private func chartBitmap(_ model: Monitor, _ appearance: NSAppearance.Name) throws -> Bitmap {
        try render(TrendsChart(model: model).frame(width: 330).background { PopoverBackdrop() }, appearance)
    }

    /// 右侧 26pt 内、图例以上是否出现丢包轴的红字。
    private func hasLossAxis(_ bitmap: Bitmap, isDark: Bool) -> Bool {
        let red = over(value(Palette.redText, isDark), [0, 0, 0])
        return (0..<200).contains { y in
            ((bitmap.width - 52)..<bitmap.width).contains { x in
                zip(rgb(bitmap.rgba(x, y)), red).allSatisfy { abs($0 - $1) < 0.08 }
            }
        }
    }

    func testLossBarsAppearOnlyWithLoss() throws {
        for scheme in Self.schemes {
            let model = sampleModel(alert: nil)
            model.series = [
                ChartFixture.series(slot: 1, level: 24, end: model.end), ChartFixture.series(slot: 3, level: 198, end: model.end)
            ]
            let clean = try chartBitmap(model, scheme.appearance)
            XCTAssertFalse(hasLossAxis(clean, isDark: scheme.isDark), "\(scheme.name) 零丢包不显示右轴")
            for x in stride(from: 0.15, to: 0.95, by: 0.01) {
                XCTAssertFalse(isLossBar(clean, x: x, level: 0.9, isDark: scheme.isDark), "\(scheme.name) 零丢包无柱 x=\(x)")
            }

            // 前半段两站全丢包，之后 15 格没有采样，其余正常。
            model.series = [1, 3].map { slot in
                ChartFixture.series(slot: slot, level: 100, end: model.end, loss: { $0 < 30 ? 100 : ($0 < 45 ? nil : 0) })
            }
            let mixed = try chartBitmap(model, scheme.appearance)
            XCTAssertTrue(hasLossAxis(mixed, isDark: scheme.isDark), "\(scheme.name) 有丢包时显示右轴")
            func columns(_ range: ClosedRange<Double>) -> Int {
                stride(from: range.lowerBound, through: range.upperBound, by: 0.01)
                    .filter { isLossBar(mixed, x: $0, level: 0.95, isDark: scheme.isDark) }.count
            }
            XCTAssertGreaterThan(columns(0.15...0.40), 18, "\(scheme.name) 断网段为满高柱")
            XCTAssertEqual(columns(0.55...0.90), 0, "\(scheme.name) 未采样与正常段无柱")
        }
    }

    /// 柱高与丢包率成正比：60% 的柱子盖住 42% 高度处，到不了 78% 处。
    /// 两处都避开 0 / 50% / 100% 网格线，以及落在 53%–67% 的折线。
    func testPartialLossBarHeightIsProportional() throws {
        for scheme in Self.schemes {
            let model = sampleModel(alert: nil)
            model.series = [(1, 25.0), (3, 60.0)].map { slot, lost in
                ChartFixture.series(slot: slot, level: 90, end: model.end, loss: { (20..<28).contains($0) ? lost : 0 })
            }
            let bitmap = try chartBitmap(model, scheme.appearance)
            // 第 20–27 格约占整图横向 35%–46%，取其内部。
            for x in stride(from: 0.37, through: 0.43, by: 0.01) {
                XCTAssertTrue(isLossBar(bitmap, x: x, level: 0.42, isDark: scheme.isDark), "\(scheme.name) 42% 高度应有红柱 x=\(x)")
                XCTAssertFalse(isLossBar(bitmap, x: x, level: 0.78, isDark: scheme.isDark), "\(scheme.name) 78% 高度不应有红柱 x=\(x)")
            }
        }
    }

    /// 整窗口全部丢包时没有任何折线点，仍须画出满高红柱，而不是「暂无采样」。
    func testFullOutageStillRendersChart() throws {
        for scheme in Self.schemes {
            let model = sampleModel(alert: nil)
            model.series = [1, 3].map { ChartFixture.series(slot: $0, level: 100, end: model.end, loss: { _ in 100 }) }
            let outage = try chartBitmap(model, scheme.appearance)
            XCTAssertTrue(hasLossAxis(outage, isDark: scheme.isDark))
            let hits = stride(from: 0.15, to: 0.85, by: 0.01).filter { isLossBar(outage, x: $0, level: 0.95, isDark: scheme.isDark) }
            XCTAssertGreaterThan(hits.count, 50, "\(scheme.name) 满高红柱")

            // 所有分桶都没有采样时才是空态。
            model.series = [1, 3].map {
                SlotSeries(slot: $0, buckets: [Bucket(date: model.end.addingTimeInterval(-60), average: nil, maximum: nil, loss: 100, samples: 0, responses: 0)],
                           average: nil, p95: nil, loss: nil)
            }
            XCTAssertFalse(hasLossAxis(try chartBitmap(model, scheme.appearance), isDark: scheme.isDark))
        }
    }

    func testLossBarsFollowVisiblePage() throws {
        let defaults = makeDefaults()
        for name in ["代理三", "代理四"] {
            _ = try ProbeSiteStore.addSite(name: name, url: "https://example.org", routePolicy: .proxy, defaults: defaults).get()
        }
        let model = sampleModel(defaults: defaults, alert: nil)
        model.selectedLayer = .proxy
        let sites = model.enabledSites(in: .proxy)
        XCTAssertEqual(sites.count, 4)
        model.series = sites.enumerated().map { index, site in
            ChartFixture.series(slot: site.storageSlot, level: 100, end: model.end, loss: { _ in index == 3 ? 60 : 0 })
        }
        XCTAssertFalse(hasLossAxis(try chartBitmap(model, .darkAqua), isDark: true), "第 2 页的丢包不画在第 1 页")
        model.turnChartPage(by: 1)
        XCTAssertTrue(hasLossAxis(try chartBitmap(model, .darkAqua), isDark: true))
    }

    func testQuitConfirmationContrast() throws {
        for scheme in Self.schemes {
            let model = sampleModel(alert: nil)
            model.requestQuit { XCTFail("首次点击不得退出") }
            let view = host(PopoverView(model: model, onQuit: {}), scheme.appearance)
            let bitmap = try snapshot(view)
            // 底栏文字中线距底约 18.5pt，「确认退出？」贴右缘 344pt。
            let y = (bitmap.height - 52)..<(bitmap.height - 22)
            let x = 570..<688
            XCTAssertGreaterThanOrEqual(try textContrast(bitmap, x: x, y: y), 4.5, scheme.name)
            let red = over(value(Palette.redText, scheme.isDark), [0, 0, 0])
            XCTAssertTrue(y.contains { row in
                x.contains { zip(rgb(bitmap.rgba($0, row)), red).allSatisfy { abs($0 - $1) < 0.08 } }
            }, "\(scheme.name) 未使用醒目红字")
        }
    }

    /// 仅在设置 `NANOPARROT_PREVIEW_DIR` 时写出整窗预览图。
    func testWritePreviewImages() throws {
        guard let directory = ProcessInfo.processInfo.environment["NANOPARROT_PREVIEW_DIR"] else { return }
        for scheme in Self.schemes {
            for layer in Layer.allCases {
                let model = sampleModel(alert: nil)
                model.selectedLayer = layer
                let bitmap = try render(PopoverView(model: model, expanded: false), scheme.appearance)
                let png = try XCTUnwrap(bitmap.rep.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("preview-\(scheme.name)-\(layer).png"))
            }
            // 图表停在第 2 页并带一个限流站点。
            let defaults = makeDefaults()
            for name in ["代理三", "代理四"] {
                _ = try ProbeSiteStore.addSite(name: name, url: "https://example.org", routePolicy: .proxy, defaults: defaults).get()
            }
            let model = sampleModel(defaults: defaults, alert: nil)
            model.focus(siteID: try XCTUnwrap(model.sites.last?.id))
            model.readings.append(SiteReading(site: try XCTUnwrap(model.sites.last), target: "example.org", measurement: nil, rateLimitedUntil: model.end))
            for expanded in [false, true] {
                let view = host(PopoverView(model: model, expanded: expanded), scheme.appearance)
                if expanded { try OffscreenPopover.scrollToBottom(view, naturalHeight: model.measuredContentHeight) }
                let png = try XCTUnwrap(try snapshot(view).rep.representation(using: .png, properties: [:]))
                let name = "preview-\(scheme.name)-\(expanded ? "settings" : "page2").png"
                try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
            }
        }
    }
}

@MainActor
enum OffscreenPopover {
    static func editableFields(in root: NSView) -> [NSTextField] {
        let own = (root as? NSTextField).flatMap { $0.isEditable ? [$0] : nil } ?? []
        return own + root.subviews.flatMap(editableFields)
    }

    /// 向窗口发送一次真实的左键点击；系统原生按钮直接触发，避免进入鼠标跟踪循环。
    static func click(_ target: NSPoint, in view: NSView) throws {
        let window = try XCTUnwrap(view.window)
        func nativeButton(_ node: NSView) -> NSButton? {
            if let button = node as? NSButton, button.convert(button.bounds, to: view).contains(target) { return button }
            return node.subviews.lazy.compactMap(nativeButton).first
        }
        if let button = nativeButton(view) {
            button.performClick(nil)
        } else {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: view.convert(target, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                )))
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    }

    static func scrollToBottom(_ root: NSView, naturalHeight: CGFloat) throws {
        // 先触发一次离屏渲染让 SwiftUI ScrollView 物化内部视图与高度偏好，再按真实内容高度滚到底部
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(root.bounds.width * 2), pixelsHigh: Int(root.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = root.bounds.size
        root.cacheDisplay(in: root.bounds, to: rep)
        let targetDocHeight = max(naturalHeight, root.bounds.height)
        func visit(_ node: NSView) {
            if let scrollView = node as? NSScrollView,
               scrollView.bounds.height >= 400,
               let docView = scrollView.documentView {
                // 坐标断言按叠加滚动条校准；常驻滚动条会让内容左移，只固定被测滚动视图。
                scrollView.scrollerStyle = .overlay
                if docView.bounds.height < targetDocHeight {
                    docView.frame.size = NSSize(width: scrollView.contentView.bounds.width, height: targetDocHeight)
                }
                docView.layoutSubtreeIfNeeded()
                let maxY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
                if maxY > 0 {
                    let target = scrollView.contentView.isFlipped ? NSPoint(x: 0, y: maxY) : .zero
                    scrollView.contentView.scroll(to: target)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
            node.subviews.forEach(visit)
        }
        visit(root)
        root.layoutSubtreeIfNeeded()
    }
}

/// 图表样本：60 个 15 秒分桶，可在指定位置放一个全丢包桶，或逐桶给出丢包率。
enum ChartFixture {
    /// `loss` 返回 `nil` 表示该桶没有采样。
    static func series(slot: Int, level: Double, end: Date, loss: (Int) -> Double?) -> SlotSeries {
        let buckets = (0..<60).compactMap { index -> Bucket? in
            guard let lost = loss(index) else { return nil }
            let average = lost >= 100 ? nil : level * (1 + 0.12 * sin(Double(index + slot * 7) / 4))
            return Bucket(
                date: end.addingTimeInterval(Double(index - 60) * 15), average: average, maximum: average,
                loss: lost, samples: 1, responses: average == nil ? 0 : 1
            )
        }
        let total = buckets.map(\.loss).reduce(0, +) / Double(max(1, buckets.count))
        let hasLatency = buckets.contains { $0.average != nil }
        return SlotSeries(slot: slot, buckets: buckets, average: hasLatency ? level : nil, p95: hasLatency ? level * 1.11 : nil, loss: total)
    }

    static func series(slot: Int, level: Double, end: Date, outageAt: Int? = nil) -> SlotSeries {
        let buckets = (0..<60).map { index in
            let down = index == outageAt
            let average = level * (1 + 0.12 * sin(Double(index + slot * 7) / 4))
            return Bucket(
                date: end.addingTimeInterval(Double(index - 60) * 15), average: down ? nil : average,
                maximum: down ? nil : average * 4, loss: down ? 100 : 0, samples: 1, responses: down ? 0 : 1
            )
        }
        return SlotSeries(slot: slot, buckets: buckets, average: level, p95: level * 1.11, loss: outageAt == nil ? 0 : 1.7)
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
