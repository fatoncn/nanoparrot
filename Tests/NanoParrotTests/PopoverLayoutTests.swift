import AppKit
import SwiftUI
import XCTest
@testable import NanoParrot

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
}
