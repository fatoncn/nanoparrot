import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 真实设置窗口以全透明方式放在屏幕外，不激活应用；偏好只写独立临时套间，不读写系统剪贴板。
@MainActor
final class SettingsWindowTests: XCTestCase {
    private var suites: [String] = []
    private var controllers: [SettingsWindowController] = []

    override func tearDown() async throws {
        controllers.forEach { $0.window.close() }
        controllers.removeAll()
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites.removeAll()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "com.fatoncn.nanoparrot.settings.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    /// 不读取真实前台应用。
    private let localFront = FrontmostAppSource(center: NotificationCenter(), current: { "com.fatoncn.nanoparrot" })

    private func makeController(
        _ model: Monitor, shortcuts: AppShortcutManager? = nil, activate: @escaping () -> Void = {}
    ) -> SettingsWindowController {
        let controller = SettingsWindowController(
            model: model, shortcuts: shortcuts ?? AppShortcutManager(defaults: model.defaults, frontmost: localFront), activate: activate
        )
        controller.window.alphaValue = 0
        controller.window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        controllers.append(controller)
        return controller
    }

    private func pump(_ seconds: Double = 0.1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private func allFields(_ controller: SettingsWindowController) -> [NSTextField] {
        controller.window.contentView.map(OffscreenPopover.editableFields) ?? []
    }

    /// 快捷键页常驻一个搜索框，靠同页内嵌的应用列表识别；站点表单的断言不计入它。
    private func isSearchField(_ field: NSTextField) -> Bool {
        func hasList(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: hasList) }
        return field.enclosingScrollView?.documentView.map(hasList) ?? false
    }

    private func searchField(_ controller: SettingsWindowController) throws -> NSTextField {
        try XCTUnwrap(allFields(controller).first(where: isSearchField))
    }

    private func fields(_ controller: SettingsWindowController) -> [NSTextField] {
        allFields(controller).filter { !isSearchField($0) }
    }

    private func type(_ text: String, into field: NSTextField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        pump(0.05)
    }

    // MARK: - 窗口生命周期

    func testSingleWindowIsReusedAndSwitchesTabs() {
        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        var visibleWhenActivated: [Bool] = []
        weak var window: NSWindow?
        let controller = makeController(model) { visibleWhenActivated.append(window?.isVisible ?? true) }
        window = controller.window
        model.onOpenSettings = { controller.show($0) }

        model.onOpenSettings?(.sites)
        XCTAssertTrue(controller.window.isVisible)
        XCTAssertEqual(controller.window.title, "NanoParrot 设置")
        XCTAssertTrue(controller.window.canBecomeKey)
        XCTAssertEqual(visibleWhenActivated, [false], "先收起弹窗并激活应用，再前置窗口")
        XCTAssertEqual(controller.navigation.tab, .sites)
        let content = controller.window.contentView?.subviews.first
        XCTAssertNotNil(content)

        model.onOpenSettings?(.shortcuts)
        XCTAssertEqual(controller.navigation.tab, .shortcuts)
        XCTAssertTrue(controller.window.contentView?.subviews.first === content, "已打开时只切页，不重建内容")
        XCTAssertEqual(NSApp.windows.filter { $0.title == "NanoParrot 设置" && $0.isVisible }.count, 1)
        XCTAssertEqual(controller.window.contentLayoutRect.width, 540, accuracy: 0.5)
    }

    func testClosingKeepsAppRunningAndReopensOnRequestedTab() throws {
        XCTAssertFalse(AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        let controller = makeController(model)
        let size = controller.window.frame.size
        model.addSiteRequest = .direct
        controller.show(.sites)
        pump()
        XCTAssertEqual(fields(controller).count, 2, "图表空态的新增请求直接打开表单")
        XCTAssertNil(model.addSiteRequest)

        for tab in [SettingsTab.shortcuts, .sites] {
            controller.window.performClose(nil)
            pump(0.2)
            XCTAssertFalse(controller.window.isVisible)
            controller.show(tab)
            pump()
            XCTAssertTrue(controller.window.isVisible)
            XCTAssertEqual(controller.navigation.tab, tab)
            XCTAssertEqual(controller.window.frame.size, size)
            XCTAssertTrue(fields(controller).isEmpty, "关闭后不保留未保存的表单")
        }

        // 窗口已打开时再次请求同样生效
        model.addSiteRequest = .proxy
        controller.show(.sites)
        pump()
        XCTAssertEqual(fields(controller).count, 2)
    }

    /// 尺寸限制须在布局稳定后仍然有效：SwiftUI 宿主视图直接当 `contentView` 时会在约 0.4 秒后把它们清掉。
    func testSizeLimitsSurviveLayoutTabSwitchAndReopen() throws {
        let controller = makeController(Monitor(defaults: makeDefaults(), gatewayProber: .stub))
        let window = controller.window
        func check(_ step: String) throws {
            pump(0.8)
            XCTAssertEqual(window.contentMinSize, NSSize(width: 540, height: 320), step)
            XCTAssertEqual(window.contentMaxSize, NSSize(width: 540, height: 1200), step)
            for (requested, height) in [(NSSize(width: 300, height: 220), 320.0), (NSSize(width: 900, height: 1500), 1200)] {
                let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: requested)).size
                let allowed = controller.windowWillResize(window, to: frame)
                XCTAssertEqual(
                    window.contentRect(forFrameRect: NSRect(origin: .zero, size: allowed)).size,
                    NSSize(width: 540, height: height), step
                )
            }
            // 内容铺满窗口且不超出，左右两侧都不裁切。
            window.setContentSize(NSSize(width: 540, height: 400))
            pump(0.1)
            let root = try XCTUnwrap(window.contentView)
            let content = try XCTUnwrap(root.subviews.first)
            XCTAssertEqual(root.subviews.count, 1, step)
            XCTAssertEqual(root.bounds.size, NSSize(width: 540, height: 400), step)
            XCTAssertEqual(content.frame, root.bounds, step)
        }
        controller.show(.sites)
        try check("首次打开")
        controller.show(.shortcuts)
        try check("切换页签")
        window.performClose(nil)
        pump(0.2)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(window.contentView?.subviews.count, 0, "关闭后释放内容")
        controller.show(.sites)
        try check("关闭后重开")
    }

    // MARK: - 编辑快捷键

    private final class ActionRecorder: NSObject {
        var actions: [String] = []
        @objc func record(_ sender: NSMenuItem) { actions.append(sender.representedObject as? String ?? "") }
    }

    func testMenuDispatchesEditingAndCloseShortcuts() throws {
        // 真实按键事件交给菜单匹配；目标换成记录器，不碰系统剪贴板。
        let menu = SettingsMenu.make()
        let recorder = ActionRecorder()
        for item in menu.items.compactMap(\.submenu).flatMap(\.items) {
            XCTAssertNil(item.target, "由当前第一响应者处理")
            item.representedObject = item.action.map(NSStringFromSelector)
            item.target = recorder
            item.action = #selector(ActionRecorder.record(_:))
        }
        let keys: [(String, NSEvent.ModifierFlags, UInt16, String)] = [
            ("x", .command, 7, "cut:"), ("c", .command, 8, "copy:"), ("v", .command, 9, "paste:"),
            ("a", .command, 0, "selectAll:"), ("z", .command, 6, "undo:"), ("Z", [.command, .shift], 6, "redo:"),
            ("w", .command, 13, "performClose:")
        ]
        for (characters, flags, code, action) in keys {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
            recorder.actions = []
            XCTAssertTrue(menu.performKeyEquivalent(with: event), action)
            XCTAssertEqual(recorder.actions, [action])
        }
    }

    func testFocusedFieldAndWindowHandleMenuActions() throws {
        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        let controller = makeController(model)
        model.addSiteRequest = .proxy
        controller.show(.sites)
        pump()
        let window = controller.window
        let url = try XCTUnwrap(fields(controller).first { $0.stringValue == "https://" })
        try type("https://example.org/ok", into: url, in: window)
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        for item in SettingsMenu.make().items.compactMap(\.submenu).flatMap(\.items) {
            let action = try XCTUnwrap(item.action)
            var responder: NSResponder? = editor
            while let current = responder, !current.responds(to: action) { responder = current.nextResponder }
            XCTAssertNotNil(responder, "响应链上没有对象处理 \(action)")
        }

        func send(_ title: String) throws {
            let items = SettingsMenu.make().items.compactMap(\.submenu).flatMap(\.items)
            let action = try XCTUnwrap(items.first { $0.title == title }?.action)
            XCTAssertTrue(try XCTUnwrap(window.firstResponder).tryToPerform(action, with: nil), title)
            pump(0.05)
        }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try send("全选")
        XCTAssertEqual(editor.selectedRange().length, editor.string.count)
        try send("撤销")
        XCTAssertEqual(editor.string, "https://")
        try send("重做")
        XCTAssertEqual(editor.string, "https://example.org/ok")
        try send("关闭")
        pump(0.2)
        XCTAssertFalse(window.isVisible)
    }

    // MARK: - 录制快捷键

    private final class FakeBackend: CarbonHotKeyBackend {
        private(set) var active: Set<UInt32> = []
        func installHandler(_ onPress: @escaping @MainActor (UInt32) -> Bool) -> OSStatus { noErr }
        func removeHandler() -> OSStatus { noErr }
        func register(_ combo: KeyCombo, id: UInt32, ref: inout EventHotKeyRef?) -> OSStatus {
            active.insert(id)
            ref = OpaquePointer(bitPattern: UInt(id))
            return noErr
        }
        func unregister(_ ref: EventHotKeyRef) { active.remove(UInt32(UInt(bitPattern: ref))) }
    }

    private func recordingFixture(
        front: FrontmostAppSource? = nil
    ) -> (SettingsWindowController, AppShortcutManager, FakeBackend) {
        let backend = FakeBackend()
        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        let shortcuts = AppShortcutManager(
            defaults: model.defaults, hotKeys: AppHotKeys(backend: backend), frontmost: front ?? localFront
        )
        shortcuts.start()
        for (name, key) in [("A", UInt32(0)), ("B", 11)] {
            XCTAssertNil(shortcuts.save(AppShortcut(
                bundleID: "com.example.\(name)", displayName: name, keyCode: key, modifiers: [.control, .option]
            )))
        }
        let controller = makeController(model, shortcuts: shortcuts)
        controller.show(.shortcuts)
        pump()
        return (controller, shortcuts, backend)
    }

    private func send(
        _ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [], to window: NSWindow
    ) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code
        )))
        pump(0.05)
    }

    func testEveryExitPathRestoresHotKeys() throws {
        let (controller, shortcuts, backend) = recordingFixture()
        let window = controller.window
        let recorder = shortcuts.recorder
        let paths: [(String, () throws -> Void)] = [
            ("保存", { try self.send("e", code: 14, flags: [.control, .option], to: window) }),
            ("Esc", { try self.send("\u{1b}", code: 53, to: window) }),
            ("切页", { controller.navigation.tab = .sites }),
            ("失焦", { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }),
            ("点击搜索框", { XCTAssertTrue(window.makeFirstResponder(try self.searchField(controller))) }),
            ("关窗", { window.performClose(nil) })
        ]
        for (name, leave) in paths {
            controller.show(.shortcuts)
            window.makeFirstResponder(nil)
            pump()
            recorder.toggle(ShortcutRow.rows(shortcuts: shortcuts.shortcuts, apps: []).bound[0])
            XCTAssertNotNil(recorder.target, name)
            XCTAssertTrue(backend.active.isEmpty, name)
            try leave()
            pump()
            XCTAssertNil(recorder.target, name)
            XCTAssertEqual(backend.active.count, 2, name)
        }
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(shortcuts.shortcuts.map(\.label), ["⌃⌥E", "⌃⌥B"])
    }

    private func click(x: CGFloat, fromTop y: CGFloat, in window: NSWindow) throws {
        let root = try XCTUnwrap(window.contentView)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: root.bounds.height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )))
        }
        pump()
    }

    /// 开关默认选中；点击后写入偏好，并让远程桌面在前台时的热键随之恢复或挂起。
    func testYieldSwitchIsOnByDefaultAndTogglesHotKeys() throws {
        let front = FrontmostAppSource(center: NotificationCenter(), current: { "com.apple.ScreenSharing" })
        let (controller, shortcuts, backend) = recordingFixture(front: front)
        let window = controller.window
        let defaults = try XCTUnwrap(UserDefaults(suiteName: try XCTUnwrap(suites.last)))
        // 只在快捷键页内查找：部分系统版本里，隐藏的站点页的按钮也是 `NSButton`。
        let page = try XCTUnwrap(try searchField(controller).enclosingScrollView?.documentView)
        func checkboxes(_ view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(checkboxes)
        }
        let checkbox = try XCTUnwrap(checkboxes(page).first)
        XCTAssertEqual(checkboxes(page).count, 1)
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertTrue(backend.active.isEmpty, "挂起期间只保存")
        XCTAssertEqual(shortcuts.shortcuts.count, 2)

        // 分别点方框和文字。
        for (x, enabled) in [(35.0, false), (200.0, true)] {
            try click(x: x, fromTop: 83, in: window)
            XCTAssertEqual(checkbox.state, enabled ? .on : .off)
            XCTAssertEqual(shortcuts.yieldInRemoteDesktop, enabled)
            XCTAssertEqual(defaults.object(forKey: AppShortcutManager.yieldDefaultsKey) as? Bool, enabled)
            XCTAssertEqual(backend.active.count, enabled ? 0 : 2)
        }

        // 常驻滚动条占宽时，内容仍不超出可视宽度。
        let scroll = try XCTUnwrap(checkbox.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        XCTAssertLessThanOrEqual(document.frame.width, clip.bounds.width + 0.5, "不出现横向滚动")
        for view in [checkbox, try searchField(controller)] as [NSView] {
            let frame = view.convert(view.bounds, to: clip)
            XCTAssertGreaterThanOrEqual(frame.minX, clip.bounds.minX)
            XCTAssertLessThanOrEqual(frame.maxX, clip.bounds.maxX)
        }
    }

    /// 搜索框有焦点时点胶囊进入录制，随后再点搜索框即退出；再次点击胶囊同样退出。
    func testClickingChipAndSearchFieldTogglesRecording() throws {
        let (controller, shortcuts, backend) = recordingFixture()
        let window = controller.window
        let recorder = shortcuts.recorder
        let first = shortcuts.shortcuts[0].id.uuidString
        XCTAssertTrue(window.makeFirstResponder(try searchField(controller)))
        pump()
        // 首个已绑定行中线距顶 153pt，胶囊在右侧「删除」之前。
        try click(x: 460, fromTop: 153, in: window)
        XCTAssertEqual(recorder.target, first)
        XCTAssertTrue(backend.active.isEmpty)
        XCTAssertFalse(window.firstResponder is NSTextView, "搜索框应已失焦")
        XCTAssertTrue(window.makeFirstResponder(try searchField(controller)))
        pump()
        XCTAssertNil(recorder.target)
        XCTAssertEqual(backend.active.count, 2)

        try click(x: 460, fromTop: 153, in: window)
        XCTAssertEqual(recorder.target, first)
        // 录制中的胶囊变宽，右缘不变。
        try click(x: 460, fromTop: 153, in: window)
        XCTAssertNil(recorder.target)
        XCTAssertEqual(backend.active.count, 2)
    }

    /// 真实按键事件经应用分发：录制时 `⌘W` / `⌘Q` 只给提示，不关窗也不退出。
    func testReservedKeysAreSwallowedOnlyWhileRecording() throws {
        let (controller, shortcuts, backend) = recordingFixture()
        let recorder = shortcuts.recorder
        let window = controller.window
        let previousMenu = NSApp.mainMenu
        defer { NSApp.mainMenu = previousMenu }
        let menu = SettingsMenu.make()
        let recorded = ActionRecorder()
        for item in menu.items.compactMap(\.submenu).flatMap(\.items) {
            item.representedObject = item.title
            item.target = recorded
            item.action = #selector(ActionRecorder.record(_:))
        }
        NSApp.mainMenu = menu

        recorder.toggle(ShortcutRow.rows(shortcuts: shortcuts.shortcuts, apps: []).bound[0])
        for (key, code) in [("w", UInt16(13)), ("q", 12), ("h", 4), ("m", 46), ("v", 9)] {
            try send(key, code: code, flags: .command, to: window)
            XCTAssertEqual(recorder.notice?.text.contains("系统保留快捷键"), true, key)
            XCTAssertNotNil(recorder.target, key)
        }
        XCTAssertEqual(recorded.actions, [])
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(backend.active.isEmpty)
        recorder.cancel()

        for (key, code) in [("v", UInt16(9)), ("c", 8), ("a", 0), ("x", 7), ("z", 6), ("w", 13)] {
            try send(key, code: code, flags: .command, to: window)
        }
        XCTAssertEqual(recorded.actions, ["粘贴", "拷贝", "全选", "剪切", "撤销", "关闭"], "非录制态照常分发")
    }

    func testSearchFieldEditsAndKeepsQueryAcrossTabs() throws {
        let (controller, shortcuts, _) = recordingFixture()
        let field = try searchField(controller)
        try type("no-such-app", into: field, in: controller.window)
        XCTAssertEqual(try searchField(controller).stringValue, "no-such-app")
        let editor = try XCTUnwrap(controller.window.firstResponder as? NSTextView)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.tryToPerform(#selector(NSText.selectAll(_:)), with: nil))
        XCTAssertEqual(editor.selectedRange().length, 11)
        controller.show(.sites)
        pump()
        controller.show(.shortcuts)
        pump()
        XCTAssertEqual(try searchField(controller).stringValue, "no-such-app")
        XCTAssertEqual(shortcuts.shortcuts.count, 2)
        controller.window.makeFirstResponder(editor)
        XCTAssertTrue(controller.window.tryToPerform(#selector(NSWindow.performClose(_:)), with: nil))
        pump(0.2)
        XCTAssertFalse(controller.window.isVisible)
    }

    // MARK: - 站点与代理

    func testDraftSurvivesLiveUpdatesAndTabSwitches() throws {
        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        let controller = makeController(model)
        model.addSiteRequest = .proxy
        controller.show(.sites)
        pump()
        try type("https://draft.example.org", into: XCTUnwrap(fields(controller).first { $0.stringValue == "https://" }), in: controller.window)
        controller.window.makeFirstResponder(nil)
        model.gatewayReading = GatewayReading(state: .active(address: "192.0.2.1"), measurement: nil)
        model.readings = []
        controller.show(.shortcuts)
        pump()
        controller.show(.sites)
        pump()
        XCTAssertTrue(fields(controller).contains { $0.stringValue == "https://draft.example.org" })
    }

    /// 8 站、手动代理、编辑表单同时出现时仍能滚到最底部。
    func testFullSitesPageScrollsToBottomInsideWindow() throws {
        let defaults = makeDefaults()
        for index in 1...4 {
            _ = try ProbeSiteStore.addSite(
                name: "节点\(index)", url: "https://probe\(index).example.com/a/fairly/long/path",
                routePolicy: index.isMultiple(of: 2) ? .proxy : .direct, defaults: defaults
            ).get()
        }
        defaults.set(ProxyChoice.manual.rawValue, forKey: "proxyMode")
        defaults.set("proxy.example.org", forKey: "proxyHost")
        defaults.set("8080", forKey: "proxyPort")
        let model = Monitor(defaults: defaults, gatewayProber: .stub)
        XCTAssertEqual(model.sites.count, ProbeSiteStore.maxSites)
        let controller = makeController(model)
        controller.window.setContentSize(controller.window.contentMinSize)
        model.addSiteRequest = .direct
        controller.show(.sites)
        pump(0.3)
        let port = try XCTUnwrap(fields(controller).first { $0.stringValue == "8080" })
        let scroll = try XCTUnwrap(port.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        XCTAssertLessThanOrEqual(document.bounds.width, scroll.bounds.width + 0.5, "不出现横向滚动")
        let bottom = document.convert(port.bounds, from: port).maxY
        XCTAssertLessThanOrEqual(bottom + 28, document.bounds.height, "代理按钮行在内容范围内")
        // 当前页在上层，滚轮与点击落在它而不是隐藏页上
        let center = NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY)
        let content = try XCTUnwrap(controller.window.contentView)
        let hit = try XCTUnwrap(content.hitTest(scroll.convert(center, to: content.superview)))
        XCTAssertTrue(hit.isDescendant(of: scroll), "命中 \(Swift.type(of: hit))")
    }

    func testFieldsShareColumnEdges() throws {
        let defaults = makeDefaults()
        defaults.set(ProxyChoice.manual.rawValue, forKey: "proxyMode")
        defaults.set("proxy.example.org", forKey: "proxyHost")
        defaults.set("8080", forKey: "proxyPort")
        let view = NSHostingView(rootView: SettingsWindowView(
            model: Monitor(defaults: defaults, gatewayProber: .stub), shortcuts: AppShortcutManager(defaults: defaults, frontmost: localFront),
            navigation: SettingsNavigation(), initialEditorMode: .editing("cn-direct")
        ).frame(height: 560))
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fittingSize.width, 540, accuracy: 0.5)
        let frames = Dictionary(uniqueKeysWithValues: OffscreenPopover.editableFields(in: view).map {
            ($0.stringValue, $0.convert($0.bounds, to: view))
        })
        let host = try XCTUnwrap(frames["proxy.example.org"])
        let port = try XCTUnwrap(frames["8080"])
        for text in ["大陆", "https://connect.rom.miui.com/generate_204"] {
            let field = try XCTUnwrap(frames[text])
            XCTAssertEqual(field.minX, host.minX, accuracy: 0.5)
            XCTAssertEqual(field.maxX, port.maxX, accuracy: 0.5)
        }
    }

    // MARK: - 主面板入口

    func testPopoverButtonsOpenMatchingTab() throws {
        let model = Monitor(defaults: makeDefaults(), gatewayProber: .stub)
        var opened: [SettingsTab] = []
        model.onOpenSettings = { opened.append($0) }
        let view = NSHostingView(rootView: PopoverView(model: model, expanded: true))
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: view.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        pump()
        // 「登录时启动」行中线距底 93pt：右缘依次是「站点与代理…」「应用快捷键…」。
        for x in [210.0, 300.0] {
            let target = NSPoint(x: x, y: view.bounds.maxY - 93)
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
            pump()
        }
        XCTAssertEqual(opened, [.sites, .shortcuts])
    }
}
