import AppKit
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 全程离屏：不创建窗口、不启动探测与历史库，偏好只写独立临时 `UserDefaults` 套间。
@MainActor
final class PopoverLayoutTests: XCTestCase {
    private var tempSuites: [String] = []

    override func tearDown() async throws {
        for suite in tempSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        tempSuites.removeAll()
    }

    private func makeDefaults(
        proxy: ProxyChoice = .systemAuto,
        extraSites: Int = 0,
        expandedMetrics: String = ""
    ) -> UserDefaults {
        let suite = "com.fatoncn.nanoparrot.layout.\(UUID().uuidString)"
        tempSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("iconOnlyAlertOnIssue", forKey: "display")
        defaults.set(expandedMetrics, forKey: "expandedMetrics")
        defaults.set(proxy.rawValue, forKey: "proxyMode")
        defaults.set("proxy.example.org", forKey: "proxyHost")
        defaults.set("8080", forKey: "proxyPort")
        if extraSites > 0 {
            for idx in 1...extraSites {
                _ = ProbeSiteStore.addSite(
                    name: "节点\(idx)",
                    url: "https://probe\(idx).example.com",
                    routePolicy: idx.isMultiple(of: 2) ? .proxy : .direct,
                    isEnabled: true,
                    defaults: defaults
                )
            }
        }
        return defaults
    }

    private func populateSampleChart(on model: Monitor) {
        let end = Date(timeIntervalSince1970: 1_798_528_592)
        model.end = end
        model.series = [GatewayReading.storageSlot].map { ChartFixture.series(slot: $0, level: 3, end: end) }
            + model.sites.enumerated().map { index, site in
                ChartFixture.series(
                    slot: site.storageSlot, level: 160 + Double(index) * 20, end: end, outageAt: index == 1 ? 42 : nil
                )
            }
        model.readings = model.sites.filter(\.isEnabled).map { site in
            SiteReading(
                site: site,
                target: "直连 · example.com",
                measurement: Measurement(avg: 48, max: 72, jitter: 6, loss: 0, disconnected: false, severity: .healthy)
            )
        }
    }

    private func hostWithModel(
        expanded: Bool,
        proxy: ProxyChoice = .systemAuto,
        extraSites: Int = 0,
        withBuckets: Bool = false,
        expandedMetrics: String = ""
    ) -> (view: NSView, model: Monitor) {
        let defaults = makeDefaults(proxy: proxy, extraSites: extraSites, expandedMetrics: expandedMetrics)
        var sys = SystemMetrics()
        sys.cpu = 42
        sys.cpuProcessesReady = true
        sys.topCPUProcesses = [
            ProcessUsage(pid: 1, name: "procA", value: "12.0%"),
            ProcessUsage(pid: 2, name: "procB", value: "8.0%"),
            ProcessUsage(pid: 3, name: "procC", value: "5.0%")
        ]
        sys.topMemoryProcesses = [
            ProcessUsage(pid: 1, name: "procA", value: "2.1G"),
            ProcessUsage(pid: 2, name: "procB", value: "1.4G"),
            ProcessUsage(pid: 3, name: "procC", value: "900M")
        ]
        sys.applyDisk(DiskSnapshot(
            used: 400_000_000_000,
            available: 100_000_000_000,
            strictAvailable: 80_000_000_000,
            total: 500_000_000_000,
            externalVolumes: [VolumeUsage(path: "/Volumes/Ext", name: "ExtSSD", used: 200_000_000_000, available: 300_000_000_000, total: 500_000_000_000, usage: 0.4)]
        ))
        let model = Monitor(metrics: LiveMetrics(current: sys), defaults: defaults)
        if withBuckets {
            populateSampleChart(on: model)
        }
        let view = NSHostingView(rootView: PopoverView(model: model, expanded: expanded))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return (view, model)
    }

    func testPopoverSizeAcrossSettingsStates() {
        let collapsed = hostWithModel(expanded: false, withBuckets: true)
        let normal = hostWithModel(expanded: true, withBuckets: true)
        let manual = hostWithModel(expanded: true, proxy: .manual, withBuckets: true)
        let eightSites = hostWithModel(expanded: true, proxy: .manual, extraSites: 4, withBuckets: true)
        XCTAssertEqual(eightSites.model.sites.count, ProbeSiteStore.maxSites)
        for item in [collapsed, normal, manual, eightSites] {
            XCTAssertEqual(item.view.fittingSize.width, 358, accuracy: 0.5)
        }
        XCTAssertGreaterThan(collapsed.view.fittingSize.height, 200)
        // 设置卡只有三行：间距 9 + 内边距 16 + 22 × 3 + 6 × 2 = 103pt。
        XCTAssertEqual(normal.model.measuredContentHeight - collapsed.model.measuredContentHeight, 103, accuracy: 2)
        XCTAssertLessThan(normal.model.measuredContentHeight, PopoverView.maxPopoverHeight - 100, "默认展开后远低于封顶高度")
        XCTAssertEqual(manual.model.measuredContentHeight, normal.model.measuredContentHeight, accuracy: 0.5, "代理设置已移出主面板")
        // 宽带层从 2 站增至 4 站只多一行图例，设置卡不变。
        XCTAssertEqual(eightSites.model.measuredContentHeight, normal.model.measuredContentHeight + 18, accuracy: 1)
    }

    // MARK: - 底栏与退出确认

    /// 底栏在收起与展开时都贴着面板最底边：最下 46pt 右侧像素（版本号与退出）完全一致，展开时设置卡紧接其上。
    func testFooterStaysAtBottomBelowSettings() throws {
        func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return rep
        }
        let collapsedView = hostWithModel(expanded: false, withBuckets: true).view
        let expandedView = hostWithModel(expanded: true, withBuckets: true).view
        let collapsed = try bitmap(collapsedView)
        let expanded = try bitmap(expandedView)
        let scale = CGFloat(collapsed.pixelsHigh) / collapsedView.bounds.height
        func color(_ rep: NSBitmapImageRep, x: CGFloat, fromBottom y: CGFloat) -> NSColor? {
            rep.colorAt(x: Int(x * scale), y: rep.pixelsHigh - Int(y * scale))
        }
        var inked = 0
        for y in stride(from: 1.0, to: 45, by: 0.5) {
            for x in stride(from: 140.0, to: 350, by: 0.5) {
                let pixel = color(expanded, x: x, fromBottom: y)
                XCTAssertEqual(pixel, color(collapsed, x: x, fromBottom: y), "x=\(x) 距底=\(y)")
                if y < 28, let pixel, pixel != color(expanded, x: 4, fromBottom: y) { inked += 1 }
            }
        }
        XCTAssertGreaterThan(inked, 200, "底栏文字就在最底一行")
        // 设置卡底边紧贴底栏区上沿：上方是卡片底色，下方是面板底色。
        let panel = color(expanded, x: 4, fromBottom: 50)
        XCTAssertNotEqual(color(expanded, x: 40, fromBottom: 50), panel)
        XCTAssertEqual(color(expanded, x: 40, fromBottom: 42), panel)
    }

    private func pump(_ seconds: TimeInterval = 0.05) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    func testQuitNeedsSecondClickWithinThreeSeconds() throws {
        for expanded in [false, true] {
            let model = Monitor(defaults: makeDefaults())
            var quits = 0
            let view = NSHostingView(rootView: PopoverView(model: model, expanded: expanded, onQuit: { quits += 1 }))
            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: view.fittingSize),
                styleMask: .borderless, backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = view
            window.orderBack(nil)
            defer { window.close() }
            pump(0.2)
            model.visible = true
            // 点在「退」字上：确认文案更短，点击区域仍须覆盖原位置。
            func clickQuit() throws { try OffscreenPopover.click(NSPoint(x: 262, y: view.bounds.maxY - 18.5), in: view) }

            try clickQuit()
            XCTAssertTrue(model.isConfirmingQuit)
            XCTAssertEqual(quits, 0, "首次点击只进入待确认")
            try clickQuit()
            XCTAssertEqual(quits, 1)
            XCTAssertFalse(model.isConfirmingQuit)

            // 面板收起立即复位，重新打开后仍需两次。
            try clickQuit()
            model.visible = false
            XCTAssertFalse(model.isConfirmingQuit)
            model.visible = true
            try clickQuit()
            XCTAssertEqual(quits, 1)
            XCTAssertTrue(model.isConfirmingQuit)

            // 未满 3 秒保持，超过后自动复位；上一轮已取消的计时不会提前触发。
            guard expanded else { continue }
            pump(2.5)
            XCTAssertTrue(model.isConfirmingQuit)
            pump(0.9)
            XCTAssertFalse(model.isConfirmingQuit)
            try clickQuit()
            XCTAssertEqual(quits, 1, "超时后重新计为首次点击")
            XCTAssertTrue(model.isConfirmingQuit)
        }
    }

    /// 全程不让出主线程，超时任务没有机会执行；此时能否退出只看截止时刻。
    func testLateSecondClickNeverQuitsWhenTimeoutIsDelayed() {
        var now = ContinuousClock.now
        let model = Monitor(defaults: makeDefaults(), quitNow: { now })
        var quits = 0
        func click() { model.requestQuit { quits += 1 } }

        click()
        now += .seconds(3)
        XCTAssertTrue(model.isConfirmingQuit, "复位任务尚未执行")
        click()
        XCTAssertEqual(quits, 0, "已到截止时刻，不得退出")
        XCTAssertTrue(model.isConfirmingQuit, "视为新的首次点击")

        // 截止时刻随之重置：再过 2.9 秒仍可确认。
        now += .seconds(2.9)
        click()
        XCTAssertEqual(quits, 1)
        XCTAssertFalse(model.isConfirmingQuit)

        // 取消后截止时刻一并清空。
        click()
        model.cancelQuitConfirmation()
        click()
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(model.isConfirmingQuit)
    }

    /// 在 2x 离屏位图上取一行中线，返回给定横向搜索区间内首末个异于卡片底色的位置（pt）。
    /// `contentX` 是内容区在视图中的横向偏移，搜索区间与返回值都相对内容区。
    private func controlEdges(
        in view: NSView,
        rowMidY: CGFloat,
        scanX: Range<Int> = 160..<680,
        contentX: CGFloat = 0
    ) throws -> (left: CGFloat, right: CGFloat) {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        let row = Int(rowMidY * 2)
        let shift = Int((contentX * 2).rounded())
        func pixel(_ x: Int) -> [Int] {
            var value = [Int](repeating: 0, count: 4)
            rep.getPixel(&value, atX: x + shift, y: row)
            return value
        }
        // x=32px (16pt) 位于外边距 14pt 与卡片内边距 24pt 之间的纯卡片底色带。
        let card = pixel(32)
        let hits = scanX.filter { x in zip(pixel(x), card).contains { abs($0 - $1) > 5 } }
        return (CGFloat(try XCTUnwrap(hits.first)) / 2, CGFloat(try XCTUnwrap(hits.last) + 1) / 2)
    }

    func testAllSettingsRowsShareColumnEdges() throws {
        // 设置卡自下而上：底栏区 46pt（外底边距 10 + 底栏 17 + 分隔线 1 + 间距 9 × 2），软件更新（46 + 卡片内边距 8 + 控件半高 11 = 65pt）、登录时启动（93pt）、菜单栏（121pt）。
        let (view, _) = hostWithModel(expanded: true)
        XCTAssertTrue(view.isFlipped)
        let bottom = view.bounds.maxY
        let display = try controlEdges(in: view, rowMidY: bottom - 121)
        XCTAssertEqual(display.left, 84, accuracy: 0.5, "菜单栏 左缘")
        XCTAssertEqual(display.right, 334, accuracy: 0.5, "菜单栏 右缘")
        let login = try controlEdges(in: view, rowMidY: bottom - 93, scanX: 36..<680)
        XCTAssertEqual(login.left, 24, accuracy: 1, "登录时启动 复选框左缘")
        XCTAssertEqual(login.right, 334, accuracy: 0.5, "应用快捷键… 按钮右缘")
        let idleUpdateEdges = try controlEdges(in: view, rowMidY: bottom - 65)
        XCTAssertEqual(idleUpdateEdges.left, 84, accuracy: 1.5, "软件更新(空闲) 左缘")
        XCTAssertEqual(idleUpdateEdges.right, 334, accuracy: 0.5, "软件更新(空闲) 按钮右缘")

        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let zipURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let signedUpdate = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: zipURL, signatureURL: sigURL)
        let model = Monitor(defaults: makeDefaults())
        model.updateState = .available(signedUpdate, canSelfUpdate: true)
        let availView = NSHostingView(rootView: PopoverView(model: model, expanded: true))
        availView.appearance = NSAppearance(named: .darkAqua)
        availView.frame = NSRect(origin: .zero, size: availView.fittingSize)
        availView.layoutSubtreeIfNeeded()
        try OffscreenPopover.scrollToBottom(availView, naturalHeight: model.measuredContentHeight)
        let availUpdateEdges = try controlEdges(in: availView, rowMidY: availView.bounds.maxY - 65)
        XCTAssertEqual(availUpdateEdges.left, 84, accuracy: 1.5, "软件更新(可更新) 按钮左缘")
        XCTAssertGreaterThanOrEqual(availUpdateEdges.right, 331, "软件更新(可更新) 文本右缘")
        XCTAssertLessThanOrEqual(availUpdateEdges.right, 334.5, "软件更新(可更新) 不超出右列")

        let fallbackModel = Monitor(defaults: makeDefaults())
        fallbackModel.updateState = .available(signedUpdate, canSelfUpdate: false)
        let fallbackView = NSHostingView(rootView: PopoverView(model: fallbackModel, expanded: true))
        fallbackView.appearance = NSAppearance(named: .darkAqua)
        fallbackView.frame = NSRect(origin: .zero, size: fallbackView.fittingSize)
        fallbackView.layoutSubtreeIfNeeded()
        try OffscreenPopover.scrollToBottom(fallbackView, naturalHeight: fallbackModel.measuredContentHeight)
        let fallbackUpdateEdges = try controlEdges(in: fallbackView, rowMidY: fallbackView.bounds.maxY - 65)
        XCTAssertEqual(fallbackUpdateEdges.right, 334, accuracy: 0.5, "软件更新(下载页回退) 按钮右缘")
    }

    /// 不改系统给出的滚动条样式，另加常驻样式各测一遍：内容区整体平移后，列边缘仍与叠加样式的基准一致。
    func testSettingsColumnsAndBottomWithNativeScrollers() throws {
        for forcesLegacy in [false, true] {
            // 三项系统细项全部展开才会超过封顶高度。
            let (view, model) = hostWithModel(expanded: true, extraSites: 4, withBuckets: true, expandedMetrics: "cpu,memory,disk")
            let window = NSWindow(
                contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: view.fittingSize),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = view
            window.orderBack(nil)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))

            var found: NSScrollView?
            func visit(_ node: NSView) {
                if let scroll = node as? NSScrollView, scroll.bounds.height >= 400 { found = scroll }
                node.subviews.forEach(visit)
            }
            visit(view)
            let scroll = try XCTUnwrap(found)
            XCTAssertEqual(scroll.scrollerStyle, NSScroller.preferredScrollerStyle)
            if forcesLegacy {
                scroll.scrollerStyle = .legacy
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            }
            let label = scroll.scrollerStyle == .legacy ? "常驻" : "叠加"
            let clip = scroll.contentView
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(document.bounds.height, model.measuredContentHeight, accuracy: 1, label)

            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: document.bounds.height - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertGreaterThan(document.bounds.height, clip.bounds.height)
            XCTAssertEqual(clip.documentVisibleRect.maxY, document.bounds.height, accuracy: 0.5, "\(label) 滚到底部")

            // 常驻滚动条把滚动视图撑宽，内容区随之左移；坐标一律相对内容区。
            let contentX = document.convert(document.bounds, to: view).minX
            let clipFrame = clip.convert(clip.bounds, to: view)
            let display = try controlEdges(in: view, rowMidY: view.bounds.maxY - 121, contentX: contentX)
            XCTAssertEqual(display.left, 84, accuracy: 0.5, "\(label) 菜单栏 左缘")
            XCTAssertEqual(display.right, 334, accuracy: 0.5, "\(label) 菜单栏 右缘")
            // 最底行左侧是文字，左缘随字形变化，这里只核对按钮右缘，同时证明底行已滚入可视区。
            let updateRow = try controlEdges(in: view, rowMidY: view.bounds.maxY - 65, contentX: contentX)
            XCTAssertEqual(updateRow.right, 334, accuracy: 0.5, "\(label) 软件更新 按钮右缘")
            XCTAssertGreaterThanOrEqual(contentX + 24, 0, "\(label) 标签左侧不被裁切")
            XCTAssertLessThanOrEqual(contentX + 334, min(clipFrame.maxX, view.bounds.maxX), "\(label) 控件不被滚动条遮住")
        }
    }

    func testAppVersionIgnoresExternalHostBundleAndReadsOfficialBundle() throws {
        // Under xctest host, PopoverView.appVersion falls back to official 0.2.8 instead of xctest 16.0
        XCTAssertEqual(PopoverView.appVersion, "0.2.8")

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("nanoparrot-ver-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        func makeBundle(name: String, id: String, short: String, display: String? = nil) throws -> Bundle {
            let appURL = tempRoot.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: appURL.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true)
            var dict: [String: Any] = [
                "CFBundleIdentifier": id,
                "CFBundleShortVersionString": short,
                "CFBundlePackageType": "APPL"
            ]
            if let display { dict["NanoParrotDisplayVersion"] = display }
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
            return try XCTUnwrap(Bundle(url: appURL))
        }

        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext2.app", id: "com.example.host", short: "16.0")), "0.2.8")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext3.app", id: "com.example.host", short: "16.0.1")), "0.2.8")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Official.app", id: SelfUpdater.expectedBundleIdentifier, short: "0.2.2")), "0.2.2")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "OfficialPre.app", id: SelfUpdater.expectedBundleIdentifier, short: "0.2.2", display: "0.2.2-beta.1")), "0.2.2-beta.1")
    }

    func testPopoverLayoutAcrossUpdateStates() throws {
        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let zipURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let signedUpdate = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: zipURL, signatureURL: sigURL)
        let states: [UpdateUIState] = [
            .idle,
            .checking,
            .upToDate,
            .available(signedUpdate, canSelfUpdate: true),
            .available(signedUpdate, canSelfUpdate: false),
            .updating("正在下载并验签…"),
            .failed("无权写入当前应用所在目录", fallbackURL: releaseURL),
            .failed("无权写入当前应用所在目录，或被系统「App 管理」权限拦截：Permission denied", fallbackURL: releaseURL, retryUpdate: signedUpdate),
            .failed("检查更新失败，请稍后重试", fallbackURL: nil)
        ]

        for state in states {
            let model = Monitor(defaults: makeDefaults(proxy: .manual))
            model.updateState = state
            let view = NSHostingView(rootView: PopoverView(model: model, expanded: true))
            view.appearance = NSAppearance(named: .darkAqua)
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.fittingSize.width, 358, accuracy: 0.5, "width for \(state)")
            XCTAssertLessThanOrEqual(view.fittingSize.height, PopoverView.maxPopoverHeight + 0.5, "height for \(state)")
        }
    }

    func testFailedInstallRowOffersBothRetryAndDownloadPage() throws {
        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let update = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL)
        let model = Monitor(defaults: makeDefaults())
        var installs: [AvailableUpdate] = []
        var opened: [URL] = []
        var checks = 0
        model.onInstallUpdate = { installs.append($0) }
        model.onOpenUpdateURL = { opened.append($0) }
        model.onCheckForUpdates = { checks += 1 }
        model.updateState = .failed(
            "无权写入当前应用所在目录，或被系统「App 管理」权限拦截：Permission denied", fallbackURL: releaseURL, retryUpdate: update
        )

        let anchorWindow = NSWindow(
            contentRect: NSRect(x: 400, y: 700, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false
        )
        anchorWindow.isReleasedWhenClosed = false
        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 24))
        anchorWindow.contentView = anchorView
        anchorWindow.orderFront(nil)
        defer { anchorWindow.orderOut(nil) }
        let controller = NSHostingController(rootView: PopoverView(model: model, expanded: true))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.contentViewController = controller
        PopoverSizeSync.sync(controller: controller, popover: popover)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        defer { popover.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let view = controller.view
        let window = try XCTUnwrap(view.window)

        // 「软件更新」行中线距底边 65pt；「重试」贴右缘 334pt，「下载页」紧邻其左。
        func click(x: CGFloat) throws {
            let target = NSPoint(x: x, y: view.bounds.maxY - 65)
            // macOS 14/15 的带边框按钮是真实 NSButton，合成 mouseDown 会进入跟踪循环一直等待 mouseUp，故直接触发。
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

        try click(x: 318)
        XCTAssertEqual(installs, [update], "「重试」必须直接重新安装失败的版本")
        try click(x: 270)
        XCTAssertEqual(opened, [releaseURL], "「下载页」必须保留")
        XCTAssertEqual(checks, 0)

        // 仅检查失败时没有可安装版本，「重试」重新检查。
        model.updateState = .failed("检查更新失败，请稍后重试", fallbackURL: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        try click(x: 318)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(installs.count, 1)
    }

    func testPopoverHeightCappedAndScrollableWithPopulatedBuckets() throws {
        let collapsed = hostWithModel(expanded: false, withBuckets: true)
        XCTAssertLessThan(collapsed.view.fittingSize.height, 420, "折叠态保持紧凑")
        let tallCases: [(String, (view: NSView, model: Monitor))] = [
            ("8站-系统三项全展开", hostWithModel(expanded: true, extraSites: 4, withBuckets: true, expandedMetrics: "cpu,memory,disk"))
        ]

        for (label, item) in tallCases {
            let view = item.view
            XCTAssertEqual(view.fittingSize.width, 358, accuracy: 0.5, "\(label) width")
            XCTAssertLessThanOrEqual(view.fittingSize.height, PopoverView.maxPopoverHeight + 0.5, "\(label) height must be capped <= 608pt")

            let warmRep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            warmRep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: warmRep)

            var outerScroll: NSScrollView?
            func findOuterScroll(_ node: NSView) {
                if let sv = node as? NSScrollView, sv.bounds.height >= 400 {
                    outerScroll = sv
                    return
                }
                node.subviews.forEach(findOuterScroll)
            }
            findOuterScroll(view)
            let sv = try XCTUnwrap(outerScroll, "\(label) must provide outer vertical NSScrollView")
            let doc = try XCTUnwrap(sv.documentView, "\(label) scrollView must have documentView")
            let naturalHeight = max(doc.bounds.height, item.model.measuredContentHeight)
            if doc.bounds.height < naturalHeight {
                doc.frame.size = NSSize(width: sv.contentView.bounds.width, height: naturalHeight)
            }
            doc.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(doc.bounds.height, sv.contentView.bounds.height, "\(label) document must exceed viewport")
            let maxY = doc.bounds.height - sv.contentView.bounds.height
            sv.contentView.scroll(to: sv.contentView.isFlipped ? NSPoint(x: 0, y: maxY) : .zero)
            sv.reflectScrolledClipView(sv.contentView)
            view.layoutSubtreeIfNeeded()
            let visible = sv.contentView.documentVisibleRect
            if sv.contentView.isFlipped {
                XCTAssertEqual(visible.maxY, doc.bounds.height, accuracy: 1.0, "\(label) must reach bottom controls")
            } else {
                XCTAssertEqual(visible.minY, 0, accuracy: 1.0, "\(label) must reach bottom controls")
            }
        }
    }

    func testRealPopoverConvergesWithoutOscillation() throws {
        let anchorWindow = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 240, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        anchorWindow.isReleasedWhenClosed = false
        anchorWindow.alphaValue = 0
        let anchorView = NSView(frame: NSRect(x: 80, y: 10, width: 40, height: 24))
        anchorWindow.contentView?.addSubview(anchorView)
        anchorWindow.orderBack(nil)
        defer { anchorWindow.close() }

        // ① 默认站点收起态（含 60 个真实非空图表桶），真实 NSPopover（保留默认 animates=true 检验 PopoverSizeSync 无动画守卫）
        //    pump RunLoop.main 1.0s 确认一次收敛且后 0.8s 回调增量 == 0
        do {
            let defaults = makeDefaults(proxy: .systemAuto, extraSites: 0)
            let model = Monitor(defaults: defaults)
            populateSampleChart(on: model)

            let popover = NSPopover()
            popover.behavior = .applicationDefined
            let controller = NSHostingController(rootView: PopoverView(model: model, expanded: false))
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            popover.contentViewController = controller

            var callbackCount = 0
            model.onContentSizeChange = { [weak controller, weak popover] size in
                callbackCount += 1
                guard let controller, let popover else { return }
                PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
            }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            defer { if popover.isShown { popover.close() } }
            PopoverSizeSync.sync(controller: controller, popover: popover)

            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let countAt02s = callbackCount
            let sizeAt02s = popover.contentSize
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))

            XCTAssertEqual(callbackCount - countAt02s, 0, "Collapsed real NSPopover must have 0 resize callbacks in final 0.8s")
            XCTAssertLessThanOrEqual(callbackCount, 5)
            XCTAssertEqual(popover.contentSize.width, 358, accuracy: 0.5)
            XCTAssertEqual(popover.contentSize.height, sizeAt02s.height, accuracy: 0.5)
            XCTAssertLessThan(popover.contentSize.height, 420)
        }

        // ② 8 站 + cpu,memory,disk 全展开态（含 60 个非空桶），真实 NSPopover contentSize.height <= 608 且后 0.8s 回调增量 == 0
        do {
            var sys = SystemMetrics()
            sys.cpu = 55
            sys.cpuProcessesReady = true
            sys.topCPUProcesses = [ProcessUsage(pid: 1, name: "worker", value: "22.0%")]
            sys.topMemoryProcesses = [ProcessUsage(pid: 1, name: "worker", value: "3.2G")]
            let defaults = makeDefaults(proxy: .manual, extraSites: 4, expandedMetrics: "cpu,memory,disk")
            let model = Monitor(metrics: LiveMetrics(current: sys), defaults: defaults)
            populateSampleChart(on: model)

            let popover = NSPopover()
            popover.behavior = .applicationDefined
            let controller = NSHostingController(rootView: PopoverView(model: model, expanded: true))
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            popover.contentViewController = controller

            var callbackCount = 0
            model.onContentSizeChange = { [weak controller, weak popover] size in
                callbackCount += 1
                guard let controller, let popover else { return }
                PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
            }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            defer { if popover.isShown { popover.close() } }
            PopoverSizeSync.sync(controller: controller, popover: popover)

            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let countAt02s = callbackCount
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))

            XCTAssertLessThanOrEqual(callbackCount, 5, "8-site expanded real NSPopover must converge in <= 5 callbacks")
            XCTAssertEqual(callbackCount - countAt02s, 0, "8-site expanded real NSPopover must have 0 callbacks in final 0.8s")
            XCTAssertEqual(popover.contentSize.width, 358, accuracy: 0.5)
            XCTAssertLessThanOrEqual(popover.contentSize.height, PopoverView.maxPopoverHeight + 0.5)
        }
    }
}
