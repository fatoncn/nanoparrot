import AppKit
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 全程离屏：不创建窗口、不启动探测与历史库，偏好只放进进程内的易失参数域。
@MainActor
final class PopoverLayoutTests: XCTestCase {
    private var savedArguments: [String: Any] = [:]

    override func setUp() async throws {
        savedArguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    }

    override func tearDown() async throws {
        UserDefaults.standard.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
    }

    private func host(expanded: Bool, proxy: ProxyChoice = .systemAuto) -> NSView {
        var arguments = savedArguments
        arguments.merge([
            "display": "iconOnlyAlertOnIssue", "expandedMetrics": "", "directHost": "223.5.5.5",
            "proxyMode": proxy.rawValue, "proxyHost": "proxy.example.org", "proxyPort": "8080"
        ]) { $1 }
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        let view = NSHostingView(rootView: PopoverView(model: Monitor(), expanded: expanded))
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
        for size in [collapsed, auto, manual] {
            XCTAssertEqual(size.width, 358, accuracy: 0.5)
        }
        XCTAssertGreaterThan(collapsed.height, 200)
        XCTAssertGreaterThan(auto.height, collapsed.height + 100)
        // 手动模式恰好多一行：22pt 控件 + 8pt 行距。
        XCTAssertEqual(manual.height - auto.height, 30, accuracy: 1)
        XCTAssertLessThan(manual.height, 600)
    }

    func testProxyFieldsShareColumnEdgesWithDirectField() throws {
        let frames = fieldFrames(in: host(expanded: true, proxy: .manual))
        let direct = try XCTUnwrap(frames["223.5.5.5"])
        let proxyHost = try XCTUnwrap(frames["proxy.example.org"])
        let proxyPort = try XCTUnwrap(frames["8080"])
        XCTAssertEqual(direct.minX, proxyHost.minX, accuracy: 0.5)
        XCTAssertEqual(direct.maxX, proxyPort.maxX, accuracy: 0.5)
    }

    /// 在 2x 离屏位图上取一行中线，返回 80pt 右侧首末个异于卡片底色的位置（pt），即右列控件的可见边缘。
    private func controlEdges(in view: NSView, rowMidY: CGFloat) throws -> (left: CGFloat, right: CGFloat) {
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
        let card = pixel(36)
        let hits = (160..<680).filter { x in zip(pixel(x), card).contains { abs($0 - $1) > 5 } }
        return (CGFloat(try XCTUnwrap(hits.first)) / 2, CGFloat(try XCTUnwrap(hits.last) + 1) / 2)
    }

    func testAllSettingsRowsShareColumnEdges() throws {
        let view = host(expanded: true, proxy: .manual)
        XCTAssertTrue(view.isFlipped)
        let direct = try XCTUnwrap(fieldFrames(in: view)["223.5.5.5"])
        // 行距 30pt：22pt 控件 + 8pt 间距。
        for (name, offset) in [("菜单栏", -30.0), ("直连目标", 0), ("系统代理", 30), ("代理地址", 60)] {
            let edges = try controlEdges(in: view, rowMidY: direct.midY + offset)
            XCTAssertEqual(edges.left, 84, accuracy: 0.5, "\(name) 左缘")
            XCTAssertEqual(edges.right, 334, accuracy: 0.5, "\(name) 右缘")
        }
        var buttonFrames: [NSRect] = []
        func visit(_ node: NSView) {
            if let button = node as? NSButton {
                buttonFrames.append(button.convert(button.alignmentRect(forFrame: button.bounds), to: view))
            }
            node.subviews.forEach(visit)
        }
        visit(view)
        // 最靠左的原生按钮是「登录时启动」复选框，即左列基准。
        XCTAssertEqual(try XCTUnwrap(buttonFrames.map(\.minX).min()), 24, accuracy: 0.5)

        // 「软件更新」行位于设置卡最底行（底边距 14 + 卡片内边距 9 + 控件半高 11 = 34pt），与前四行共享 [84, 334] 列边缘。
        let idleUpdateEdges = try controlEdges(in: view, rowMidY: view.bounds.maxY - 34)
        XCTAssertEqual(idleUpdateEdges.left, 84, accuracy: 1.5, "软件更新(空闲) 左缘")
        XCTAssertEqual(idleUpdateEdges.right, 334, accuracy: 0.5, "软件更新(空闲) 按钮右缘")

        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let zipURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let signedUpdate = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: zipURL, signatureURL: sigURL)
        let model = Monitor()
        model.updateState = .available(signedUpdate, canSelfUpdate: true)
        let availView = NSHostingView(rootView: PopoverView(model: model, expanded: true))
        availView.appearance = NSAppearance(named: .darkAqua)
        availView.frame = NSRect(origin: .zero, size: availView.fittingSize)
        availView.layoutSubtreeIfNeeded()
        let availUpdateEdges = try controlEdges(in: availView, rowMidY: availView.bounds.maxY - 34)
        XCTAssertEqual(availUpdateEdges.left, 84, accuracy: 0.5, "软件更新(可更新) 按钮左缘")
        XCTAssertGreaterThanOrEqual(availUpdateEdges.right, 331, "软件更新(可更新) 文本右缘")
        XCTAssertLessThanOrEqual(availUpdateEdges.right, 334.5, "软件更新(可更新) 不超出右列")

        let fallbackModel = Monitor()
        fallbackModel.updateState = .available(signedUpdate, canSelfUpdate: false)
        let fallbackView = NSHostingView(rootView: PopoverView(model: fallbackModel, expanded: true))
        fallbackView.appearance = NSAppearance(named: .darkAqua)
        fallbackView.frame = NSRect(origin: .zero, size: fallbackView.fittingSize)
        fallbackView.layoutSubtreeIfNeeded()
        let fallbackUpdateEdges = try controlEdges(in: fallbackView, rowMidY: fallbackView.bounds.maxY - 34)
        XCTAssertEqual(fallbackUpdateEdges.right, 334, accuracy: 0.5, "软件更新(下载页回退) 按钮右缘")
    }

    func testAppVersionIgnoresExternalHostBundleAndReadsOfficialBundle() throws {
        // Under xctest host, PopoverView.appVersion falls back to official 0.2.0 instead of xctest 16.0
        XCTAssertEqual(PopoverView.appVersion, "0.2.0")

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

        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext2.app", id: "com.example.host", short: "16.0")), "0.2.0")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Ext3.app", id: "com.example.host", short: "16.0.1")), "0.2.0")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "Official.app", id: SelfUpdater.expectedBundleIdentifier, short: "0.2.1")), "0.2.1")
        XCTAssertEqual(PopoverView.appVersion(bundle: try makeBundle(name: "OfficialPre.app", id: SelfUpdater.expectedBundleIdentifier, short: "0.2.1", display: "0.2.1-beta.1")), "0.2.1-beta.1")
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

        var arguments = savedArguments
        arguments.merge([
            "display": "iconOnlyAlertOnIssue", "expandedMetrics": "", "directHost": "223.5.5.5",
            "proxyMode": ProxyChoice.manual.rawValue, "proxyHost": "proxy.example.org", "proxyPort": "8080"
        ]) { $1 }
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)

        for state in states {
            let model = Monitor()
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
