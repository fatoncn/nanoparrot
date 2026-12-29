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

    private func makeSingleSiteDefaults() -> UserDefaults {
        let defaults = makeDefaults()
        for site in ProbeSite.defaultSites.dropFirst() {
            _ = ProbeSiteStore.deleteSite(id: site.id, defaults: defaults)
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
        editorMode: SiteEditorMode? = nil,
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
        let view = NSHostingView(rootView: PopoverView(model: model, expanded: expanded, initialEditorMode: editorMode))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return (view, model)
    }

    private func host(
        expanded: Bool,
        proxy: ProxyChoice = .systemAuto,
        extraSites: Int = 0,
        editorMode: SiteEditorMode? = nil,
        withBuckets: Bool = false,
        expandedMetrics: String = ""
    ) -> NSView {
        hostWithModel(
            expanded: expanded,
            proxy: proxy,
            extraSites: extraSites,
            editorMode: editorMode,
            withBuckets: withBuckets,
            expandedMetrics: expandedMetrics
        ).view
    }

    private func fieldFrames(in root: NSView) -> [String: NSRect] {
        var frames: [String: NSRect] = [:]
        func visit(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable {
                frames[field.stringValue] = field.convert(field.bounds, to: root)
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return frames
    }

    func testPopoverSizeAcrossSettingsStates() {
        let collapsed = hostWithModel(expanded: false)
        let auto = hostWithModel(expanded: true)
        let manual = hostWithModel(expanded: true, proxy: .manual)
        let eightSites = hostWithModel(expanded: true, proxy: .manual, extraSites: 3)
        XCTAssertEqual(eightSites.model.sites.count, ProbeSiteStore.maxSites)
        for item in [collapsed, auto, manual, eightSites] {
            XCTAssertEqual(item.view.fittingSize.width, 358, accuracy: 0.5)
            XCTAssertLessThanOrEqual(item.view.fittingSize.height, PopoverView.maxPopoverHeight + 0.5)
        }
        XCTAssertGreaterThan(collapsed.view.fittingSize.height, 200)
        XCTAssertGreaterThan(auto.model.measuredContentHeight, collapsed.model.measuredContentHeight + 100)
        // 手动模式恰好多一行：22pt 控件 + 6pt 行距。
        XCTAssertEqual(manual.model.measuredContentHeight - auto.model.measuredContentHeight, 28, accuracy: 1)
    }

    func testProxyFieldsShareColumnEdgesWithDirectField() throws {
        let view = host(expanded: true, proxy: .manual, editorMode: .editing("cn-direct"))
        let frames = fieldFrames(in: view)
        let siteName = try XCTUnwrap(frames["大陆"])
        let siteURL = try XCTUnwrap(frames["https://connect.rom.miui.com/generate_204"])
        let proxyHost = try XCTUnwrap(frames["proxy.example.org"])
        let proxyPort = try XCTUnwrap(frames["8080"])
        XCTAssertEqual(siteName.minX, proxyHost.minX, accuracy: 0.5)
        XCTAssertEqual(siteURL.minX, proxyHost.minX, accuracy: 0.5)
        XCTAssertEqual(siteName.maxX, proxyPort.maxX, accuracy: 0.5)
        XCTAssertEqual(siteURL.maxX, proxyPort.maxX, accuracy: 0.5)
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
        let (view, hostedModel) = hostWithModel(expanded: true, proxy: .manual)
        try OffscreenPopover.scrollToBottom(view, naturalHeight: hostedModel.measuredContentHeight)
        XCTAssertTrue(view.isFlipped)
        let proxyHost = try XCTUnwrap(fieldFrames(in: view)["proxy.example.org"])
        // 代理地址在 proxyHost.midY；向上依次为 系统代理 (-28)、代理层 (-116)、宽带层 (-181)、内网 (-206)、菜单栏 (-234)。
        for (name, offset) in [("菜单栏", -234.0), ("系统代理", -28.0), ("代理地址", 0.0)] {
            let edges = try controlEdges(in: view, rowMidY: proxyHost.midY + offset)
            XCTAssertEqual(edges.left, 84, accuracy: 0.5, "\(name) 左缘")
            XCTAssertEqual(edges.right, 334, accuracy: 0.5, "\(name) 右缘")
        }
        for (name, offset) in [("宽带新增", -181.0), ("代理新增", -116.0)] {
            XCTAssertEqual(try controlEdges(in: view, rowMidY: proxyHost.midY + offset).left, 84, accuracy: 0.5, "\(name) 左缘")
        }
        XCTAssertEqual(try controlEdges(in: view, rowMidY: proxyHost.midY - 206).right, 334, accuracy: 0.5, "恢复默认右缘")

        // macOS 14/15 将 Toggle 包装为 NSButton；macOS 26+ SwiftUI 直接绘制控件并挂载焦点环视图。
        // 同时核对位图真实渲染边缘 [24, 334] 与存在 NSButton 时的对齐矩形左缘 24pt。
        var buttonFrames: [NSRect] = []
        func visit(_ node: NSView) {
            if let button = node as? NSButton {
                buttonFrames.append(button.convert(button.alignmentRect(forFrame: button.bounds), to: view))
            }
            node.subviews.forEach(visit)
        }
        visit(view)
        if let minButtonX = buttonFrames.map(\.minX).min() {
            XCTAssertEqual(minButtonX, 24, accuracy: 0.5)
        }
        let updateRowMidY = view.bounds.maxY - 29
        let loginRowMidY = (proxyHost.midY + 11 + (updateRowMidY - 11)) / 2
        let loginRowEdges = try controlEdges(in: view, rowMidY: loginRowMidY, scanX: 36..<680)
        XCTAssertEqual(loginRowEdges.left, 24, accuracy: 1.0, "登录时启动 复选框左缘")
        XCTAssertEqual(loginRowEdges.right, 334, accuracy: 0.5, "应用探测设置 按钮右缘")

        // 「软件更新」行位于设置卡最底行（外底边距 10 + 卡片内边距 8 + 控件半高 11 = 29pt），共享 [84, 334] 列边缘。
        let idleUpdateEdges = try controlEdges(in: view, rowMidY: updateRowMidY)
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
        let availUpdateEdges = try controlEdges(in: availView, rowMidY: availView.bounds.maxY - 29)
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
        let fallbackUpdateEdges = try controlEdges(in: fallbackView, rowMidY: fallbackView.bounds.maxY - 29)
        XCTAssertEqual(fallbackUpdateEdges.right, 334, accuracy: 0.5, "软件更新(下载页回退) 按钮右缘")
    }

    /// 不改系统给出的滚动条样式，另加常驻样式各测一遍：内容区整体平移后，列边缘仍与叠加样式的基准一致。
    func testSettingsColumnsAndBottomWithNativeScrollers() throws {
        for forcesLegacy in [false, true] {
            let model = Monitor(defaults: makeDefaults(proxy: .manual))
            let view = NSHostingView(rootView: PopoverView(model: model, expanded: true))
            view.appearance = NSAppearance(named: .darkAqua)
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
            let host = try XCTUnwrap(fieldFrames(in: view)["proxy.example.org"])
            for (name, offset) in [("菜单栏", -234.0), ("系统代理", -28.0), ("代理地址", 0.0)] {
                let edges = try controlEdges(in: view, rowMidY: host.midY + offset, contentX: contentX)
                XCTAssertEqual(edges.left, 84, accuracy: 0.5, "\(label) \(name) 左缘")
                XCTAssertEqual(edges.right, 334, accuracy: 0.5, "\(label) \(name) 右缘")
            }
            // 最底行左侧是文字，左缘随字形变化，这里只核对按钮右缘，同时证明底行已滚入可视区。
            let updateRow = try controlEdges(in: view, rowMidY: view.bounds.maxY - 29, contentX: contentX)
            XCTAssertEqual(updateRow.right, 334, accuracy: 0.5, "\(label) 软件更新 按钮右缘")
            XCTAssertGreaterThanOrEqual(contentX + 24, 0, "\(label) 标签左侧不被裁切")
            XCTAssertLessThanOrEqual(contentX + 334, min(clipFrame.maxX, view.bounds.maxX), "\(label) 控件不被滚动条遮住")
        }
    }

    func testAppVersionIgnoresExternalHostBundleAndReadsOfficialBundle() throws {
        // Under xctest host, PopoverView.appVersion falls back to official 0.2.5 instead of xctest 16.0
        XCTAssertEqual(PopoverView.appVersion, "0.2.5")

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

        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext2.app", id: "com.example.host", short: "16.0")), "0.2.5")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext3.app", id: "com.example.host", short: "16.0.1")), "0.2.5")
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
        // 单站点加空的代理层让设置页不超过封顶高度，「软件更新」行无需滚动即可点击。
        let model = Monitor(defaults: makeSingleSiteDefaults())
        model.selectedLayer = .proxy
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

        // 「软件更新」行中线距底边 29pt；「重试」贴右缘 334pt，「下载页」紧邻其左。
        func click(x: CGFloat) throws {
            let target = NSPoint(x: x, y: view.bounds.maxY - 29)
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
        // 注入真实非空图表桶后，验证 5 站 / 8 站、自动 / 手动代理、内联编辑展开及系统三项细项全开总高均 <= 608pt
        let defaultCollapsed = hostWithModel(expanded: false, proxy: .systemAuto, extraSites: 0, withBuckets: true)
        let defaultAuto = hostWithModel(expanded: true, proxy: .systemAuto, extraSites: 0, withBuckets: true)
        let defaultManual = hostWithModel(expanded: true, proxy: .manual, extraSites: 0, withBuckets: true)
        XCTAssertEqual(defaultCollapsed.view.fittingSize.width, 358, accuracy: 0.5)
        XCTAssertEqual(defaultAuto.view.fittingSize.width, 358, accuracy: 0.5)
        XCTAssertEqual(defaultManual.view.fittingSize.width, 358, accuracy: 0.5)
        // 折叠态保持紧凑自适应高；展开态超出上限时封顶
        XCTAssertLessThan(defaultCollapsed.view.fittingSize.height, 420)
        XCTAssertGreaterThan(defaultAuto.view.fittingSize.height, defaultCollapsed.view.fittingSize.height + 150)
        XCTAssertLessThanOrEqual(defaultManual.view.fittingSize.height, PopoverView.maxPopoverHeight + 0.5)

        let tallCases: [(String, (view: NSView, model: Monitor))] = [
            ("5站-手动代理", defaultManual),
            ("8站-自动代理", hostWithModel(expanded: true, proxy: .systemAuto, extraSites: 3, withBuckets: true)),
            ("8站-手动代理", hostWithModel(expanded: true, proxy: .manual, extraSites: 3, withBuckets: true)),
            ("8站-新增站点表单", hostWithModel(expanded: true, proxy: .manual, extraSites: 3, editorMode: .adding, withBuckets: true)),
            ("8站-编辑站点表单", hostWithModel(expanded: true, proxy: .manual, extraSites: 3, editorMode: .editing("cn-direct"), withBuckets: true)),
            ("8站-编辑+系统三项全展开", hostWithModel(expanded: true, proxy: .manual, extraSites: 3, editorMode: .editing("cn-direct"), withBuckets: true, expandedMetrics: "cpu,memory,disk"))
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

    func testRealPopoverConvergenceAndFirstClickInlineEditorPreservesStateAcrossCap() throws {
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

        func editableFields(in root: NSView) -> [NSTextField] {
            var found: [NSTextField] = []
            func visit(_ node: NSView) {
                if let tf = node as? NSTextField, tf.isEditable {
                    found.append(tf)
                }
                node.subviews.forEach(visit)
            }
            visit(root)
            return found
        }

        func syntheticClick(in hostView: NSView, flippedPoint: NSPoint) throws {
            let win = try XCTUnwrap(hostView.window)
            let winPoint = hostView.convert(flippedPoint, to: nil)
            let ts = ProcessInfo.processInfo.systemUptime
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: winPoint, modifierFlags: [], timestamp: ts,
                windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: winPoint, modifierFlags: [], timestamp: ts + 0.01,
                windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0
            ))
            win.sendEvent(down)
            win.sendEvent(up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }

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
            let defaults = makeDefaults(proxy: .manual, extraSites: 3, expandedMetrics: "cpu,memory,disk")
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

        // ③ 仅保留「大陆」一站、停在空的代理层，设置展开态低于 608pt：首次合成点击一次「+ 新增站点」与「编辑」跨越 608pt（窗高封顶 608pt），
        //    首击即出现内联 NSTextField 与底部保存/取消按钮；打开编辑态期间实时数据与图表变化不丢失草稿，点击「取消」回缩回原高
        do {
            let defaults = makeSingleSiteDefaults()
            let model = Monitor(defaults: defaults)
            model.selectedLayer = .proxy
            populateSampleChart(on: model)

            let popover = NSPopover()
            popover.behavior = .applicationDefined
            let controller = NSHostingController(rootView: PopoverView(model: model, expanded: true))
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            popover.contentViewController = controller
            model.onContentSizeChange = { [weak controller, weak popover] size in
                guard let controller, let popover else { return }
                PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
            }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            defer { if popover.isShown { popover.close() } }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))

            let hostView = controller.view
            let preClickHeight = popover.contentSize.height
            XCTAssertLessThan(preClickHeight, PopoverView.maxPopoverHeight, "Single-site expanded starts below 608pt cap")
            XCTAssertTrue(editableFields(in: hostView).isEmpty)

            // 首次单击宽带层「+ 新增站点」芯片（左列 84..156pt，距底边约 157pt）
            try syntheticClick(in: hostView, flippedPoint: NSPoint(x: 116, y: hostView.bounds.maxY - 157))

            let addFields = editableFields(in: hostView)
            XCTAssertEqual(addFields.count, 2, "First single click on '+ 新增站点' crossing 608pt must immediately render 2 inline NSTextFields")
            XCTAssertTrue(addFields.map(\.stringValue).contains("https://"))
            let expandedFormHeight = model.measuredContentHeight
            XCTAssertGreaterThan(expandedFormHeight, PopoverView.maxPopoverHeight + 50, "Document must include inline form and Save/Cancel row")
            XCTAssertEqual(popover.contentSize.height, PopoverView.maxPopoverHeight, accuracy: 1.0)

            // 在表单输入框写入草稿，并模拟打开编辑态期间实时读数与图表分桶更新（表单最小自然高 ~669..703pt 均 > 608pt，外窗稳态封顶 608pt），验证草稿零丢失
            let sortedAddFields = addFields.sorted {
                $0.convert($0.bounds, to: hostView).minY < $1.convert($1.bounds, to: hostView).minY
            }
            let nameField = sortedAddFields[0]
            let urlField = sortedAddFields[1]
            let win = try XCTUnwrap(hostView.window)
            _ = win.makeFirstResponder(nameField)
            nameField.currentEditor()?.string = "草稿节点"
            nameField.validateEditing()
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: nameField)
            _ = win.makeFirstResponder(urlField)
            urlField.currentEditor()?.string = "https://draft.example.org"
            urlField.validateEditing()
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: urlField)
            _ = win.makeFirstResponder(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))

            model.series = []
            model.readings = []
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(model.measuredContentHeight, expandedFormHeight, accuracy: 1.0, "有无采样不改变弹窗高度")
            XCTAssertEqual(popover.contentSize.height, PopoverView.maxPopoverHeight, accuracy: 1.0)

            populateSampleChart(on: model)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(model.measuredContentHeight, expandedFormHeight, accuracy: 1.0)
            XCTAssertEqual(popover.contentSize.height, PopoverView.maxPopoverHeight, accuracy: 1.0)

            let preservedFields = editableFields(in: hostView).sorted {
                $0.convert($0.bounds, to: hostView).minY < $1.convert($1.bounds, to: hostView).minY
            }
            let preservedValues = Set(preservedFields.map(\.stringValue))
            XCTAssertTrue(preservedValues.contains("草稿节点"), "Draft name must survive live chart and reading updates")
            XCTAssertTrue(preservedValues.contains("https://draft.example.org"), "Draft URL must survive live chart and reading updates")

            // 滚动真窗 NSScrollView 至底部，验证「取消 / 保存」按钮在首击展开后真实渲染，且点击「取消」关闭表单并回缩回原高
            var outerScroll: NSScrollView?
            func findScroll(_ node: NSView) {
                if let sv = node as? NSScrollView, sv.bounds.height >= 400 { outerScroll = sv; return }
                node.subviews.forEach(findScroll)
            }
            findScroll(hostView)
            let sv = try XCTUnwrap(outerScroll)
            let doc = try XCTUnwrap(sv.documentView)
            let clip = sv.contentView
            clip.postsBoundsChangedNotifications = true
            // 程序化滚动只保证像素更新；macOS 15 还需滚动通知与主循环，SwiftUI 才会刷新点击命中坐标。
            // 主循环期间 SwiftUI 可能还原滚动条样式或位置，故重复到两者稳定后再取坐标。
            func isPinnedAtBottom() -> Bool {
                sv.scrollerStyle == .overlay
                    && abs(clip.bounds.minY - max(0, doc.bounds.height - clip.bounds.height)) <= 0.5
            }
            let scrollDeadline = Date().addingTimeInterval(1.5)
            repeat {
                // 常驻滚动条会占用内容宽度；右缘断言按叠加滚动条校准，故只固定被测滚动视图，不依赖系统偏好。
                sv.scrollerStyle = .overlay
                hostView.layoutSubtreeIfNeeded()
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: sv)
                clip.scroll(to: NSPoint(x: 0, y: max(0, doc.bounds.height - clip.bounds.height)))
                sv.reflectScrolledClipView(clip)
                NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: sv)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: sv)
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                hostView.layoutSubtreeIfNeeded()
            } while !isPinnedAtBottom() && Date() < scrollDeadline
            XCTAssertTrue(isPinnedAtBottom(), "Scroll view must settle at the bottom with overlay scrollers")

            let scrolledURLMidY = preservedFields[1].convert(preservedFields[1].bounds, to: hostView).midY
            let saveCancelMidY = scrolledURLMidY + 53
            let saveCancelEdges = try controlEdges(in: hostView, rowMidY: saveCancelMidY, scanX: 460..<680)
            XCTAssertEqual(saveCancelEdges.right, 334, accuracy: 1.0, "保存按钮右缘对齐 334pt")
            XCTAssertLessThan(saveCancelEdges.left, 270, "取消与保存按钮同时可见")
            let cancelPoint = NSPoint(x: saveCancelEdges.left + 16, y: saveCancelMidY)
            let clickContext = "point=\(cancelPoint) edges=\(saveCancelEdges) clip=\(clip.bounds) doc=\(doc.frame) "
                + "hit=\(hostView.hitTest(hostView.convert(cancelPoint, to: hostView.superview)).map { String(describing: type(of: $0)) } ?? "nil")"
            try syntheticClick(in: hostView, flippedPoint: cancelPoint)
            XCTAssertTrue(
                editableFields(in: hostView).isEmpty,
                "Clicking 取消 after scrolling must close inline editor [\(clickContext)]"
            )
            XCTAssertEqual(popover.contentSize.height, preClickHeight, accuracy: 1.0, "Popover height must shrink back after cancelling editor")
        }

        // 独立实测首次单击第一行「大陆」右侧「编辑」按钮跨越 608pt：首击即出现预填「大陆」与 URL 的内联表单
        do {
            let defaults = makeSingleSiteDefaults()
            let model = Monitor(defaults: defaults)
            model.selectedLayer = .proxy
            populateSampleChart(on: model)

            let popover = NSPopover()
            popover.behavior = .applicationDefined
            let controller = NSHostingController(rootView: PopoverView(model: model, expanded: true))
            controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
            popover.contentViewController = controller
            model.onContentSizeChange = { [weak controller, weak popover] size in
                guard let controller, let popover else { return }
                PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
            }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            defer { if popover.isShown { popover.close() } }
            PopoverSizeSync.sync(controller: controller, popover: popover)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))

            let hostView = controller.view
            XCTAssertLessThan(popover.contentSize.height, PopoverView.maxPopoverHeight)
            XCTAssertTrue(editableFields(in: hostView).isEmpty)

            // 首次单击第一条站点行（「大陆」）右侧「编辑」按钮（x ≈ 293pt，距底边约 134.5pt）
            try syntheticClick(in: hostView, flippedPoint: NSPoint(x: 293, y: hostView.bounds.maxY - 134.5))

            let editFields = editableFields(in: hostView)
            XCTAssertEqual(editFields.count, 2, "First single click on '编辑' crossing 608pt must immediately render 2 inline NSTextFields")
            let editValues = Set(editFields.map(\.stringValue))
            XCTAssertTrue(editValues.contains("大陆"))
            XCTAssertTrue(editValues.contains("https://connect.rom.miui.com/generate_204"))
            XCTAssertEqual(popover.contentSize.height, PopoverView.maxPopoverHeight, accuracy: 1.0)
        }
    }
}
