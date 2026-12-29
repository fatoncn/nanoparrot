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

    private func makeDefaults(proxy: ProxyChoice = .systemAuto, extraSites: Int = 0) -> UserDefaults {
        let suite = "com.fatoncn.nanoparrot.layout.\(UUID().uuidString)"
        tempSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set("iconOnlyAlertOnIssue", forKey: "display")
        defaults.set("", forKey: "expandedMetrics")
        defaults.set(proxy.rawValue, forKey: "proxyMode")
        defaults.set("proxy.example.org", forKey: "proxyHost")
        defaults.set("8080", forKey: "proxyPort")
        if extraSites > 0 {
            for idx in 1...extraSites {
                _ = ProbeSiteStore.addSite(
                    name: "节点\(idx)",
                    url: "https://probe\(idx).example.com",
                    routePolicy: idx.isMultiple(of: 2) ? .direct : .proxy,
                    isEnabled: true,
                    defaults: defaults
                )
            }
        }
        return defaults
    }

    private func host(
        expanded: Bool,
        proxy: ProxyChoice = .systemAuto,
        extraSites: Int = 0,
        editorMode: SiteEditorMode? = nil
    ) -> NSView {
        let defaults = makeDefaults(proxy: proxy, extraSites: extraSites)
        let model = Monitor(defaults: defaults)
        let view = NSHostingView(rootView: PopoverView(model: model, expanded: expanded, initialEditorMode: editorMode))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return view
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
        let collapsed = host(expanded: false).fittingSize
        let auto = host(expanded: true).fittingSize
        let manual = host(expanded: true, proxy: .manual).fittingSize
        let sixSitesAuto = host(expanded: true, extraSites: 3).fittingSize
        let sixSitesManual = host(expanded: true, proxy: .manual, extraSites: 3).fittingSize
        for size in [collapsed, auto, manual, sixSitesAuto, sixSitesManual] {
            XCTAssertEqual(size.width, 358, accuracy: 0.5)
        }
        XCTAssertGreaterThan(collapsed.height, 200)
        XCTAssertGreaterThan(auto.height, collapsed.height + 100)
        // 手动模式恰好多一行：22pt 控件 + 6pt 行距。
        XCTAssertEqual(manual.height - auto.height, 28, accuracy: 1)
        XCTAssertLessThan(manual.height, 600)
        XCTAssertLessThan(sixSitesManual.height, 620)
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
    private func controlEdges(
        in view: NSView,
        rowMidY: CGFloat,
        scanX: Range<Int> = 160..<680
    ) throws -> (left: CGFloat, right: CGFloat) {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        let row = Int(rowMidY * 2)
        func pixel(_ x: Int) -> [Int] {
            var value = [Int](repeating: 0, count: 4)
            rep.getPixel(&value, atX: x, y: row)
            return value
        }
        // x=32px (16pt) 位于外边距 14pt 与卡片内边距 24pt 之间的纯卡片底色带。
        let card = pixel(32)
        let hits = scanX.filter { x in zip(pixel(x), card).contains { abs($0 - $1) > 5 } }
        return (CGFloat(try XCTUnwrap(hits.first)) / 2, CGFloat(try XCTUnwrap(hits.last) + 1) / 2)
    }

    func testAllSettingsRowsShareColumnEdges() throws {
        let view = host(expanded: true, proxy: .manual)
        XCTAssertTrue(view.isFlipped)
        let proxyHost = try XCTUnwrap(fieldFrames(in: view)["proxy.example.org"])
        // 代理地址在 proxyHost.midY；向上依次为 系统代理 (-28)、探测站点头 (-117)、菜单栏 (-145)。
        for (name, offset) in [("菜单栏", -145.0), ("探测站点", -117.0), ("系统代理", -28.0), ("代理地址", 0.0)] {
            let edges = try controlEdges(in: view, rowMidY: proxyHost.midY + offset)
            XCTAssertEqual(edges.left, 84, accuracy: 0.5, "\(name) 左缘")
            XCTAssertEqual(edges.right, 334, accuracy: 0.5, "\(name) 右缘")
        }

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
        let fallbackUpdateEdges = try controlEdges(in: fallbackView, rowMidY: fallbackView.bounds.maxY - 29)
        XCTAssertEqual(fallbackUpdateEdges.right, 334, accuracy: 0.5, "软件更新(下载页回退) 按钮右缘")
    }

    func testAppVersionIgnoresExternalHostBundleAndReadsOfficialBundle() throws {
        // Under xctest host, PopoverView.appVersion falls back to official 0.2.3 instead of xctest 16.0
        XCTAssertEqual(PopoverView.appVersion, "0.2.3")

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

        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext2.app", id: "com.example.host", short: "16.0")), "0.2.3")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext3.app", id: "com.example.host", short: "16.0.1")), "0.2.3")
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
            XCTAssertLessThan(view.fittingSize.height, 600, "height for \(state)")
        }
    }
}
