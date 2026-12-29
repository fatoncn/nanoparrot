import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 应用切换与窗口查询全部走替身；热键除一项真实 Carbon 后端用例外也走替身；偏好只写独立临时 `UserDefaults` 套间。
@MainActor
final class AppShortcutTests: XCTestCase {
    // MARK: - 替身

    private final class FakeBackend: CarbonHotKeyBackend {
        var installStatus = noErr
        var removeStatus = noErr
        var failures: [KeyCombo: OSStatus] = [:]
        private(set) var installs = 0
        private(set) var removals = 0
        private(set) var log: [String] = []
        private(set) var active: [UInt32: KeyCombo] = [:]
        private var onPress: (@MainActor (UInt32) -> Bool)?

        func installHandler(_ onPress: @escaping @MainActor (UInt32) -> Bool) -> OSStatus {
            installs += 1
            if installStatus == noErr { self.onPress = onPress }
            return installStatus
        }

        func removeHandler() -> OSStatus {
            removals += 1
            if removeStatus == noErr { onPress = nil }
            return removeStatus
        }

        func register(_ combo: KeyCombo, id: UInt32, ref: inout EventHotKeyRef?) -> OSStatus {
            log.append("register \(combo.keyCode)")
            if let failure = failures[combo] { return failure }
            active[id] = combo
            ref = OpaquePointer(bitPattern: UInt(id))
            return noErr
        }

        func unregister(_ ref: EventHotKeyRef) {
            let combo = active.removeValue(forKey: UInt32(UInt(bitPattern: ref)))
            log.append("unregister \(combo.map { "\($0.keyCode)" } ?? "unknown")")
        }

        func press(_ combo: KeyCombo) -> Bool {
            guard let id = active.first(where: { $0.value == combo })?.key else { return false }
            return press(id: id)
        }

        func press(id: UInt32) -> Bool { onPress?(id) ?? false }
    }

    private final class FakeApp: RunningAppControlling {
        let processIdentifier: pid_t = 4242
        let bundleURL: URL?
        var isHidden: Bool
        var hideSucceeds = true
        private let record: (String) -> Void

        init(_ path: String, hidden: Bool = false, record: @escaping (String) -> Void) {
            bundleURL = URL(fileURLWithPath: path)
            isHidden = hidden
            self.record = record
        }

        func hide() -> Bool { record("hide"); return hideSucceeds }
        func unhide() -> Bool { record("unhide"); return true }
    }

    private final class FakeWorkspace: WorkspaceControlling {
        var frontmostApp: RunningAppControlling?
        var running: [RunningAppControlling] = []
        var hasWindow = false
        var bundles: [String: String] = ["/Apps/Target.app": "com.example.target"]
        var installed: [URL] = []
        private(set) var calls: [String] = []
        private(set) var pending: [@MainActor (Error?) -> Void] = []

        func record(_ call: String) { calls.append(call) }
        func runningApps(bundleID: String) -> [RunningAppControlling] { running }
        func bundleID(at url: URL) -> String? { bundles[url.path] }
        func installedURLs(bundleID: String) -> [URL] { installed }
        func hasOnScreenStandardWindow(pid: pid_t) -> Bool { pid == 4242 && hasWindow }
        func open(_ url: URL, completion: @escaping @MainActor (Error?) -> Void) {
            calls.append("open \(url.path)")
            pending.append(completion)
        }

        func finish(_ error: Error? = nil) { pending.removeFirst()(error) }
    }

    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites.removeAll()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "com.fatoncn.nanoparrot.shortcuts.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func shortcut(
        _ name: String = "Target", key: Int = kVK_ANSI_E, modifiers: [ShortcutModifier] = [.control, .option]
    ) -> AppShortcut {
        AppShortcut(
            bundleID: "com.example.\(name.lowercased())", displayName: name, appURLPath: "/Apps/\(name).app",
            keyCode: UInt32(key), modifiers: modifiers
        )
    }

    private func manager(_ defaults: UserDefaults, _ backend: FakeBackend, _ workspace: FakeWorkspace? = nil) -> AppShortcutManager {
        let workspace = workspace ?? FakeWorkspace()
        return AppShortcutManager(
            defaults: defaults, hotKeys: AppHotKeys(backend: backend),
            switcher: AppSwitcher(workspace: workspace)
        )
    }

    // MARK: - 组合键

    func testKeyTableMatchesANSIKeyCodesAndLabels() {
        let expected = [
            kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
            kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
            kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z,
            kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9
        ].map(UInt32.init)
        XCTAssertEqual(AppShortcut.keys.map(\.code), expected)
        XCTAssertEqual(AppShortcut.keys.map(\.label).joined(), "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        XCTAssertEqual(shortcut().label, "⌃⌥E")
        let all = shortcut(key: kVK_ANSI_7, modifiers: [.command, .shift, .option, .control])
        XCTAssertEqual(all.label, "⌃⌥⇧⌘7")
        XCTAssertEqual(all.combo.carbonModifiers, UInt32(controlKey | optionKey | shiftKey | cmdKey))
    }

    func testValidationRequiresPrimaryModifierAndLetterOrDigit() {
        for modifier in [ShortcutModifier.command, .option, .control] {
            XCTAssertTrue(shortcut(modifiers: [modifier]).isValid)
            XCTAssertTrue(shortcut(modifiers: [modifier, .shift]).isValid)
        }
        XCTAssertFalse(shortcut(modifiers: []).isValid)
        XCTAssertFalse(shortcut(modifiers: [.shift]).isValid)
        XCTAssertFalse(shortcut(key: kVK_Space).isValid)
        XCTAssertFalse(shortcut(key: kVK_F1).isValid)

        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        XCTAssertNotNil(manager.save(shortcut(modifiers: [.shift])))
        XCTAssertTrue(manager.shortcuts.isEmpty)
        XCTAssertEqual(backend.installs, 0)
    }

    // MARK: - 热键生命周期

    func testEmptyConfigurationNeverInstallsHandler() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        manager.start()
        manager.stop()
        XCTAssertEqual(backend.installs, 0)
        XCTAssertEqual(backend.removals, 0)
        XCTAssertTrue(backend.log.isEmpty)
    }

    func testSingleHandlerServesAllKeysAndIsRemovedWithTheLastOne() {
        let backend = FakeBackend()
        let hotKeys = AppHotKeys(backend: backend)
        var pressed: [UUID] = []
        hotKeys.onPress = { pressed.append($0) }
        let (a, b) = (shortcut("A", key: kVK_ANSI_A), shortcut("B", key: kVK_ANSI_B))
        XCTAssertEqual(noErr, hotKeys.set(a.combo, for: a.id))
        XCTAssertEqual(noErr, hotKeys.set(b.combo, for: b.id))
        XCTAssertEqual(backend.installs, 1)
        XCTAssertTrue(backend.press(b.combo))
        XCTAssertTrue(backend.press(a.combo))
        XCTAssertEqual(pressed, [b.id, a.id])
        XCTAssertFalse(backend.press(id: 999), "未知事件必须留给其他 handler")

        hotKeys.remove(a.id)
        XCTAssertEqual(backend.removals, 0)
        hotKeys.remove(b.id)
        XCTAssertEqual(backend.removals, 1)
        XCTAssertTrue(backend.active.isEmpty)
        hotKeys.removeAll()
        XCTAssertEqual(backend.removals, 1)
    }

    func testEditRegistersNewKeyBeforeReleasingOldOne() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        var edited = shortcut(key: kVK_ANSI_E)
        XCTAssertNil(manager.save(edited))
        edited.keyCode = UInt32(kVK_ANSI_R)
        XCTAssertNil(manager.save(edited))
        XCTAssertEqual(backend.log, ["register \(kVK_ANSI_E)", "register \(kVK_ANSI_R)", "unregister \(kVK_ANSI_E)"])
        XCTAssertEqual(manager.shortcuts, [edited])
        XCTAssertEqual(backend.installs, 1)
    }

    func testFailedEditKeepsOldKeyAndOtherKeys() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let defaults = makeDefaults()
        let manager = manager(defaults, backend, workspace)
        let original = shortcut(key: kVK_ANSI_E)
        let other = shortcut("Other", key: kVK_ANSI_O)
        XCTAssertNil(manager.save(original))
        XCTAssertNil(manager.save(other))
        let stored = defaults.data(forKey: AppShortcutManager.defaultsKey)

        var edited = original
        edited.keyCode = UInt32(kVK_ANSI_R)
        backend.failures = [edited.combo: OSStatus(eventHotKeyExistsErr)]
        XCTAssertEqual(manager.save(edited), "⌃⌥R 已被其他应用占用，请换一个组合")
        XCTAssertEqual(manager.shortcuts, [original, other])
        XCTAssertEqual(defaults.data(forKey: AppShortcutManager.defaultsKey), stored)
        XCTAssertEqual(Set(backend.active.values), [original.combo, other.combo])
        XCTAssertTrue(backend.press(original.combo))
        XCTAssertEqual(workspace.calls, ["open /Apps/Target.app"])
    }

    func testChangingTargetOfSameKeyOnlyUpdatesMapping() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        workspace.bundles["/Apps/Other.app"] = "com.example.other"
        let manager = manager(makeDefaults(), backend, workspace)
        var item = shortcut()
        XCTAssertNil(manager.save(item))
        item.bundleID = "com.example.other"
        item.appURLPath = "/Apps/Other.app"
        XCTAssertNil(manager.save(item))
        XCTAssertEqual(backend.log, ["register \(kVK_ANSI_E)"])
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(workspace.calls, ["open /Apps/Other.app"])
    }

    func testDuplicateAndSystemFailuresAreReported() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        XCTAssertNil(manager.save(shortcut()))
        XCTAssertEqual(manager.save(shortcut("Other")), "⌃⌥E 已用于「Target」")
        XCTAssertEqual(backend.log.count, 1, "本地重复不应触达系统注册")

        let optionOnly = shortcut("Other", key: kVK_ANSI_X, modifiers: [.option])
        backend.failures = [optionOnly.combo: -9868]
        XCTAssertEqual(manager.save(optionOnly), "⌥X 注册失败（OSStatus -9868）")
        XCTAssertEqual(manager.shortcuts.count, 1)
    }

    func testFirstRegistrationFailureLeavesNoHandlerBehind() {
        let backend = FakeBackend()
        let hotKeys = AppHotKeys(backend: backend)
        let item = shortcut()
        backend.installStatus = -50
        XCTAssertEqual(hotKeys.set(item.combo, for: item.id), -50)
        XCTAssertEqual(backend.removals, 0)
        backend.installStatus = noErr
        backend.failures = [item.combo: OSStatus(eventHotKeyExistsErr)]
        XCTAssertEqual(hotKeys.set(item.combo, for: item.id), OSStatus(eventHotKeyExistsErr))
        XCTAssertEqual(backend.removals, 1)
    }

    func testSuccessStatusWithoutReferenceIsNotTreatedAsRegistered() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        let item = shortcut()
        backend.failures = [item.combo: noErr]
        XCTAssertEqual(manager.save(item), "⌃⌥E 注册失败（OSStatus \(paramErr)）")
        XCTAssertTrue(manager.shortcuts.isEmpty)
        XCTAssertFalse(backend.press(item.combo))
        XCTAssertEqual(backend.removals, 1)
    }

    func testFailedHandlerRemovalIsReusedInsteadOfInstalledTwice() {
        let backend = FakeBackend()
        let hotKeys = AppHotKeys(backend: backend)
        let item = shortcut()
        XCTAssertEqual(noErr, hotKeys.set(item.combo, for: item.id))
        backend.removeStatus = -50
        hotKeys.remove(item.id)
        XCTAssertEqual(noErr, hotKeys.set(item.combo, for: item.id))
        XCTAssertEqual(backend.installs, 1)
        XCTAssertTrue(backend.press(item.combo))
        backend.removeStatus = noErr
        hotKeys.removeAll()
        XCTAssertEqual(backend.removals, 2)
    }

    /// 真实 Carbon 后端：只用无人使用的 ⌃⌥⇧⌘F19，测完立即注销。
    func testSystemBackendDetectsExclusiveConflictAndBalancesItsLifetime() throws {
        weak var released: SystemHotKeyBackend?
        try autoreleasepool {
            let backend: SystemHotKeyBackend? = SystemHotKeyBackend()
            released = backend
            var received: [UInt32] = []
            XCTAssertEqual(backend?.installHandler { received.append($0); return $0 == 7 }, noErr)

            func event(signature: OSType, id: UInt32) throws -> EventRef {
                var event: EventRef?
                XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event), noErr)
                var hotKeyID = EventHotKeyID(signature: signature, id: id)
                XCTAssertEqual(SetEventParameter(
                    try XCTUnwrap(event), EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    MemoryLayout<EventHotKeyID>.size, &hotKeyID
                ), noErr)
                return try XCTUnwrap(event)
            }
            for (signature, id, status) in [
                (OSType(0x4E50_4854), UInt32(7), noErr), (0x4E50_4854, 8, OSStatus(eventNotHandledErr)),
                (0x4142_4344, 7, OSStatus(eventNotHandledErr))
            ] {
                let event = try event(signature: signature, id: id)
                XCTAssertEqual(backend?.handle(event), status)
                ReleaseEvent(event)
            }
            XCTAssertEqual(received, [7, 8])

            let combo = KeyCombo(keyCode: UInt32(kVK_F19), carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
            var (first, second): (EventHotKeyRef?, EventHotKeyRef?)
            let statuses = [backend?.register(combo, id: 1, ref: &first), backend?.register(combo, id: 2, ref: &second)]
            for ref in [first, second].compactMap({ $0 }) { backend?.unregister(ref) }
            XCTAssertEqual(statuses, [noErr, OSStatus(eventHotKeyExistsErr)])
            XCTAssertNotNil(first)
        }
        // 此处已无任何强引用，对象只由 Carbon 上下文持有。
        XCTAssertNotNil(released, "handler 移除前上下文必须存活")
        try autoreleasepool {
            let installed = try XCTUnwrap(released)
            XCTAssertEqual(installed.removeHandler(), noErr)
            XCTAssertEqual(installed.removeHandler(), noErr, "重复移除不得重复释放")
        }
        XCTAssertNil(released, "handler 移除后上下文必须释放")
    }

    // MARK: - 六态切换

    func testToggleStates() {
        struct Case {
            let name: String
            var running = true, frontmost = false, hidden = false, window = false
            let calls: [String]
        }
        let open = "open /Apps/Target.app"
        let cases = [
            Case(name: "在最前且有可见窗口", frontmost: true, window: true, calls: ["hide"]),
            Case(name: "未运行", running: false, calls: [open]),
            Case(name: "在后台", window: true, calls: [open]),
            Case(name: "已隐藏", hidden: true, calls: ["unhide", open]),
            Case(name: "在最前但窗口全部最小化或无窗口", frontmost: true, calls: [open]),
            Case(name: "在另一桌面", calls: [open]),
            Case(name: "仍报告为最前但已隐藏", frontmost: true, hidden: true, window: true, calls: ["unhide", open])
        ]
        for item in cases {
            let workspace = FakeWorkspace()
            let app = FakeApp("/Apps/Target.app", hidden: item.hidden) { [unowned workspace] in workspace.record($0) }
            workspace.running = item.running ? [app] : []
            workspace.frontmostApp = item.frontmost ? app : FakeApp("/Apps/Front.app") { _ in XCTFail("不得操作其他应用") }
            workspace.hasWindow = item.window
            AppSwitcher(workspace: workspace).toggle(shortcut()) { XCTAssertNil($0) }
            XCTAssertEqual(workspace.calls, item.calls, item.name)
        }
    }

    /// 同一 bundle ID 装有 A、B 两份，快捷键指向 A。
    func testOnlyTheSelectedCopyIsHiddenOrUnhidden() {
        let (a, b) = ("/Apps/Target.app", "/Other/Target.app")
        func run(selectedExists: Bool = true, front: String?, running: [String], hidden: Bool) -> (calls: [String], error: String?) {
            let workspace = FakeWorkspace()
            workspace.bundles = selectedExists ? [a: "com.example.target"] : ["/Copy/Target.app": "com.example.target"]
            workspace.bundles[b] = "com.example.target"
            workspace.installed = workspace.bundles.keys.map { URL(fileURLWithPath: $0) }
            let apps = running.map { path in FakeApp(path, hidden: hidden) { [unowned workspace] in workspace.record("\($0) \(path)") } }
            workspace.running = apps
            workspace.frontmostApp = apps.first { $0.bundleURL?.path == front }
            workspace.hasWindow = true
            var result: String?
            AppSwitcher(workspace: workspace).toggle(shortcut()) { result = $0 }
            return (workspace.calls, result)
        }
        XCTAssertEqual(run(front: b, running: [b], hidden: false).calls, ["open \(a)"], "B 在最前时打开 A，不隐藏 B")
        XCTAssertEqual(run(front: nil, running: [b], hidden: true).calls, ["open \(a)"], "不唤醒已隐藏的 B")
        XCTAssertEqual(run(front: nil, running: [b, a], hidden: true).calls, ["unhide \(a)", "open \(a)"])
        XCTAssertEqual(run(front: a, running: [b, a], hidden: false).calls, ["hide \(a)"])
        let ambiguous = run(selectedExists: false, front: b, running: [b], hidden: false)
        XCTAssertEqual(ambiguous.calls, [])
        XCTAssertEqual(ambiguous.error, "找不到该应用或有多个副本，请重新选择")
    }

    func testRejectedHideIsReportedInsteadOfClearingTheIssue() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace)
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        let app = FakeApp("/Apps/Target.app") { [unowned workspace] in workspace.record($0) }
        workspace.frontmostApp = app
        workspace.hasWindow = true
        app.hideSucceeds = false
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(manager.issues[item.id], "隐藏请求失败，请再按一次")
        app.hideSucceeds = true
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertNil(manager.issues[item.id])
        XCTAssertEqual(workspace.calls, ["hide", "hide"])
    }

    func testStaleOpenResultDoesNotOverwriteNewerFailure() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace)
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        XCTAssertTrue(backend.press(item.combo))

        // 窗口已出现，但打开回调还没到；此时隐藏被拒。
        let app = FakeApp("/Apps/Target.app") { [unowned workspace] in workspace.record($0) }
        app.hideSucceeds = false
        workspace.frontmostApp = app
        workspace.hasWindow = true
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(manager.issues[item.id], "隐藏请求失败，请再按一次")
        workspace.finish()
        XCTAssertEqual(manager.issues[item.id], "隐藏请求失败，请再按一次")

        // 作废的回调仍须清除在途状态；纯重复按键不作废原回调。
        workspace.hasWindow = false
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(workspace.calls, ["open /Apps/Target.app", "hide", "open /Apps/Target.app"])
        workspace.finish()
        XCTAssertNil(manager.issues[item.id])

        // 打开在途时应用失效，同样保留较新的提示。
        XCTAssertTrue(backend.press(item.combo))
        workspace.bundles = [:]
        XCTAssertTrue(backend.press(item.combo))
        workspace.finish()
        XCTAssertEqual(manager.issues[item.id], "找不到该应用或有多个副本，请重新选择")
    }

    func testInFlightOpenRequestsAreMergedAndClearedOnSuccessAndFailure() {
        let workspace = FakeWorkspace()
        workspace.bundles["/Apps/Other.app"] = "com.example.other"
        let switcher = AppSwitcher(workspace: workspace)
        var results: [Bool] = []
        func press(_ item: AppShortcut) { switcher.toggle(item) { results.append($0 == nil) } }
        press(shortcut())
        press(shortcut())
        XCTAssertEqual(workspace.calls.count, 1)
        press(shortcut("Other"))
        XCTAssertEqual(workspace.calls.count, 2, "不同应用互不影响")
        workspace.finish(CocoaError(.fileNoSuchFile))
        press(shortcut())
        XCTAssertEqual(workspace.calls.count, 3, "失败后可再次打开")
        workspace.finish()
        workspace.finish()
        press(shortcut())
        XCTAssertEqual(workspace.calls.count, 4, "成功后可再次打开")
        XCTAssertEqual(results, [false, true, true])
    }

    func testWindowFilterIgnoresOtherOwnersLayersTransparentAndTinyWindows() {
        func window(pid: Int = 7, layer: Int = 0, alpha: Double = 1, width: Double = 800, height: Double = 600) -> [CFString: Any] {
            [kCGWindowOwnerPID: pid, kCGWindowLayer: layer, kCGWindowAlpha: alpha,
             kCGWindowBounds: ["X": 0.0, "Y": 0.0, "Width": width, "Height": height]]
        }
        func visible(_ windows: [CFString: Any]...) -> Bool { SystemWorkspace.containsStandardWindow(windows, pid: 7) }
        XCTAssertFalse(visible())
        XCTAssertFalse(visible(window(pid: 8)))
        XCTAssertFalse(visible(window(layer: 25)))
        XCTAssertFalse(visible(window(alpha: 0.01)))
        XCTAssertFalse(visible(window(width: 39)))
        XCTAssertFalse(visible(window(height: 39)))
        XCTAssertFalse(visible([kCGWindowOwnerPID: 7, kCGWindowLayer: 0]))
        XCTAssertTrue(visible(window(width: 40, height: 40)))
        XCTAssertTrue(visible(window(layer: 25), window()))
        XCTAssertFalse(SystemWorkspace().hasOnScreenStandardWindow(pid: -1))
    }

    // MARK: - 持久化与解析

    func testPersistenceRoundTripAndRemoval() {
        let defaults = makeDefaults()
        let first = manager(defaults, FakeBackend())
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_1, modifiers: [.shift, .command])]
        items.forEach { XCTAssertNil(first.save($0)) }

        let backend = FakeBackend()
        let second = manager(defaults, backend)
        XCTAssertEqual(second.shortcuts, items)
        XCTAssertEqual(backend.installs, 0, "start() 之前不注册")
        second.start()
        XCTAssertEqual(Set(backend.active.values), Set(items.map(\.combo)))
        second.stop()
        XCTAssertTrue(backend.active.isEmpty)
        XCTAssertEqual(backend.removals, 1)
        XCTAssertEqual(manager(defaults, FakeBackend()).shortcuts, items, "退出清理不得删除配置")

        second.start()
        items.forEach { second.delete($0.id) }
        XCTAssertEqual(backend.removals, 2)
        XCTAssertNil(defaults.object(forKey: AppShortcutManager.defaultsKey))
    }

    func testUnreadableOrInvalidConfigurationIsIgnored() throws {
        let defaults = makeDefaults()
        defaults.set(Data("oops".utf8), forKey: AppShortcutManager.defaultsKey)
        XCTAssertTrue(manager(defaults, FakeBackend()).shortcuts.isEmpty)
        let valid = shortcut()
        defaults.set(try JSONEncoder().encode([valid, shortcut("Bare", modifiers: [])]), forKey: AppShortcutManager.defaultsKey)
        XCTAssertEqual(manager(defaults, FakeBackend()).shortcuts, [valid])
    }

    func testStartupConflictKeepsConfigurationAndRecoversOnSave() {
        let defaults = makeDefaults()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        let seed = manager(defaults, FakeBackend())
        items.forEach { XCTAssertNil(seed.save($0)) }
        let backend = FakeBackend()
        backend.failures = [items[0].combo: OSStatus(eventHotKeyExistsErr)]
        let manager = manager(defaults, backend)
        manager.start()
        XCTAssertEqual(manager.issues, [items[0].id: "⌃⌥E 已被其他应用占用，请换一个组合"])
        XCTAssertEqual(manager.shortcuts, items)
        XCTAssertEqual(Array(backend.active.values), [items[1].combo])
        backend.failures = [:]
        XCTAssertNil(manager.save(items[0]))
        XCTAssertTrue(manager.issues.isEmpty)
        XCTAssertEqual(backend.active.count, 2)
    }

    func testTargetResolutionPrefersValidPathThenUniqueMatch() {
        let workspace = FakeWorkspace()
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend, workspace)
        let switcher = AppSwitcher(workspace: workspace)
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        let (one, two) = (URL(fileURLWithPath: "/One/Target.app"), URL(fileURLWithPath: "/Two/Target.app"))
        workspace.installed = [one, two]
        XCTAssertEqual(switcher.resolve(item), URL(fileURLWithPath: "/Apps/Target.app"))
        workspace.bundles = ["/Apps/Target.app": "com.example.replaced", one.path: item.bundleID, two.path: item.bundleID]
        XCTAssertNil(switcher.resolve(item), "多个副本不得猜测")
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(manager.issues[item.id], "找不到该应用或有多个副本，请重新选择")
        workspace.installed = []
        XCTAssertNil(switcher.resolve(item))
        XCTAssertTrue(workspace.calls.isEmpty)
        workspace.installed = [one, URL(fileURLWithPath: "/Stale/Target.app")]
        XCTAssertEqual(switcher.resolve(item), one, "回退候选也须核对磁盘上的身份")
        XCTAssertTrue(backend.press(item.combo))
        workspace.finish()
        XCTAssertNil(manager.issues[item.id], "成功打开后清除旧提示")
        XCTAssertTrue(backend.press(item.combo))
        workspace.finish(CocoaError(.fileNoSuchFile))
        XCTAssertEqual(manager.issues[item.id]?.hasPrefix("打开失败："), true)
    }

    /// 真实 `.app` 目录：移走后读不到，同路径换成别的应用后读到新 ID。
    func testBundleIdentityIsReadFromDiskEveryTime() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nanoparrot-shortcut-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Target.app", isDirectory: true)
        func install(_ bundleID: String) throws {
            try fm.createDirectory(at: url.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let info = ["CFBundleIdentifier": bundleID, "CFBundlePackageType": "APPL"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Contents/Info.plist"))
        }
        let workspace = SystemWorkspace()
        try install("com.example.old")
        XCTAssertEqual(workspace.bundleID(at: url), "com.example.old")
        XCTAssertEqual(AppChoice.installed(running: [url]).first { $0.name == "Target" }?.bundleID, "com.example.old")
        try fm.moveItem(at: url, to: root.appendingPathComponent("Moved.app"))
        XCTAssertNil(workspace.bundleID(at: url))
        try install("com.example.new")
        XCTAssertEqual(workspace.bundleID(at: url), "com.example.new")
        XCTAssertEqual(AppChoice.installed(running: [url]).first { $0.name == "Target" }?.bundleID, "com.example.new")
    }

    // MARK: - 设置区

    /// 第一行正常，第二行注册冲突。
    private func sampleManager(_ defaults: UserDefaults, extra: Int = 0) -> AppShortcutManager {
        let backend = FakeBackend()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
            + AppShortcut.keys.prefix(extra).enumerated().map { shortcut("App\($0.offset)", key: Int($0.element.code), modifiers: [.command]) }
        let seed = manager(defaults, FakeBackend())
        items.forEach { XCTAssertNil(seed.save($0)) }
        backend.failures = [items[1].combo: OSStatus(eventHotKeyExistsErr)]
        let result = manager(defaults, backend)
        result.start()
        return result
    }

    private func host<Content: View>(_ content: Content, _ appearance: NSAppearance.Name = .darkAqua) -> NSView {
        let view = NSHostingView(rootView: content)
        view.appearance = NSAppearance(named: appearance)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testCollapsedEntryAddsNoHeightAndExpandedStateStaysCapped() {
        func measure(expanded: Bool, configure: (AppShortcutManager) -> Void) -> (natural: CGFloat, view: CGFloat) {
            let defaults = makeDefaults()
            let model = Monitor(defaults: defaults)
            let manager = sampleManager(defaults, extra: 20)
            configure(manager)
            let view = host(PopoverView(model: model, expanded: expanded, shortcuts: manager))
            XCTAssertEqual(view.fittingSize.width, PopoverView.popoverWidth, accuracy: 0.5)
            return (model.measuredContentHeight, view.fittingSize.height)
        }
        XCTAssertFalse(AppShortcutManager(defaults: makeDefaults()).isExpanded, "默认折叠")
        let baseline = measure(expanded: true) { manager in manager.shortcuts.forEach { manager.delete($0.id) } }
        let collapsed = measure(expanded: true) { _ in }
        let open = measure(expanded: true) { $0.isExpanded = true }
        // 默认五站的设置页已达封顶高度，增减要看未封顶的内容高度。
        XCTAssertEqual(collapsed.natural, baseline.natural, accuracy: 0.5, "收起时快捷键数量不影响高度")
        XCTAssertGreaterThan(open.natural, collapsed.natural)
        XCTAssertLessThanOrEqual(open.view, PopoverView.maxPopoverHeight + 0.5)
        XCTAssertEqual(
            measure(expanded: false) { $0.isExpanded = true }.view, measure(expanded: false) { _ in }.view,
            accuracy: 0.5, "主面板不受影响"
        )
    }

    /// 「软件更新」始终是最底行：滚到底后，底部一行在收起与展开时逐像素相同，其上方则换成快捷键面板。
    func testUpdateRowStaysAtBottomWhenExpanded() throws {
        func bottomRows(isExpanded: Bool) throws -> (colors: Set<Int>, update: [[Int]], above: [[Int]]) {
            let defaults = makeDefaults()
            let model = Monitor(defaults: defaults)
            let manager = sampleManager(defaults)
            manager.isExpanded = isExpanded
            let view = host(PopoverView(model: model, expanded: true, shortcuts: manager))
            XCTAssertEqual(view.bounds.height, PopoverView.maxPopoverHeight, accuracy: 0.5)
            try OffscreenPopover.scrollToBottom(view, naturalHeight: model.measuredContentHeight)
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: rep)
            // 「软件更新」行中线距底边 29pt、高 22pt；上方隔 6pt 是另一行。
            func rows(_ fromBottom: Range<Int>) -> [[Int]] {
                fromBottom.map { offset in
                    (0..<rep.pixelsWide).map { x in
                        var pixel = [0, 0, 0, 0]
                        rep.getPixel(&pixel, atX: x, y: rep.pixelsHigh - 1 - offset)
                        return pixel[0] << 16 | pixel[1] << 8 | pixel[2]
                    }
                }
            }
            let update = rows(0..<82)
            return (Set(update.joined()), update, rows(92..<136))
        }
        let collapsed = try bottomRows(isExpanded: false)
        let open = try bottomRows(isExpanded: true)
        XCTAssertGreaterThan(collapsed.colors.count, 20, "底行必须有实际内容")
        XCTAssertTrue(collapsed.update == open.update, "展开后「软件更新」仍须完整位于最底行")
        XCTAssertFalse(collapsed.above == open.above, "快捷键面板须在「软件更新」上方")
    }

    func testExpandingInRealPopoverConvergesWithoutOscillation() {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 240, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let anchor = NSView(frame: NSRect(x: 80, y: 10, width: 40, height: 24))
        window.contentView?.addSubview(anchor)
        window.orderBack(nil)
        defer { window.close() }

        let defaults = makeDefaults()
        let model = Monitor(defaults: defaults)
        let manager = sampleManager(defaults, extra: 20)
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        let controller = NSHostingController(rootView: PopoverView(model: model, expanded: true, shortcuts: manager))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = controller
        var callbacks = 0
        model.onContentSizeChange = { [weak controller, weak popover] size in
            callbacks += 1
            guard let controller, let popover else { return }
            PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
        }
        PopoverSizeSync.sync(controller: controller, popover: popover)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        defer { popover.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let collapsedHeight = popover.contentSize.height

        manager.isExpanded = true
        // 应用列表异步读取，等它落地后再检查稳定性。
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let (settledCallbacks, settledNatural) = (callbacks, model.measuredContentHeight)
        XCTAssertGreaterThan(settledNatural, PopoverView.maxPopoverHeight, "样本必须超过封顶高度")
        XCTAssertEqual(popover.contentSize.height, PopoverView.maxPopoverHeight, accuracy: 0.5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(callbacks, settledCallbacks)
        XCTAssertEqual(model.measuredContentHeight, settledNatural)

        manager.isExpanded = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(popover.contentSize.height, collapsedHeight, accuracy: 0.5)
    }

    /// 保存成功后表单保留刚用过的组合；未选应用时不得把它提示为重复。
    func testNoDuplicateWarningUntilAnAppIsSelected() {
        func height(savedKey: Int) -> CGFloat {
            let manager = manager(makeDefaults(), FakeBackend())
            XCTAssertNil(manager.save(shortcut(key: savedKey)))
            manager.isExpanded = true
            return host(AppShortcutSettingsSection(manager: manager).frame(width: 310)).fittingSize.height
        }
        // 表单默认组合是 ⌃⌥A；提示会多占一行。
        XCTAssertEqual(height(savedKey: kVK_ANSI_A), height(savedKey: kVK_ANSI_E), accuracy: 0.5)
    }

    func testExpandedSectionContrast() throws {
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let manager = sampleManager(makeDefaults())
            manager.isExpanded = true
            let content = VStack(alignment: .leading, spacing: 6) {
                AppShortcutDisclosure(manager: manager).frame(height: 17)
                AppShortcutSettingsSection(manager: manager)
            }
            let view = host(
                content.font(.system(size: 12)).controlSize(.small).padding(10).frame(width: 330).cardSurface()
                    .background { PopoverBackdrop() },
                appearance
            )
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2), pixelsHigh: Int(view.bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = view.bounds.size
            view.cacheDisplay(in: view.bounds, to: rep)
            if let directory = ProcessInfo.processInfo.environment["NANOPARROT_PREVIEW_DIR"] {
                try rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: directory).appendingPathComponent("shortcuts-\(name).png"))
            }
            // 入口 10…27，第一行 33…50，第二行 55…72，冲突提示 74 起；单位 pt。
            let regions: [(String, Range<Int>, Range<Int>)] = [
                ("入口", 24..<90, 12..<26), ("应用名", 34..<70, 35..<49), ("组合键", 255..<290, 35..<49),
                ("删除", 295..<319, 35..<49), ("冲突提示", 12..<200, 75..<86)
            ]
            for (label, xs, ys) in regions {
                var counts: [[Int]: Int] = [:]
                for y in (ys.lowerBound * 2)..<(ys.upperBound * 2) {
                    for x in (xs.lowerBound * 2)..<(xs.upperBound * 2) {
                        var pixel = [0, 0, 0, 0]
                        rep.getPixel(&pixel, atX: x, y: y)
                        counts[pixel, default: 0] += 1
                    }
                }
                let base = try XCTUnwrap(counts.max { $0.value < $1.value }).key
                let ratio = counts.keys.map { contrast($0, base) }.max() ?? 0
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) \(label)")
            }
        }
    }

    private func linearChannel(_ value: Int) -> Double {
        let scaled: Double = Double(value) / 255
        if scaled <= 0.04045 { return scaled / 12.92 }
        let base: Double = (scaled + 0.055) / 1.055
        return pow(base, 2.4)
    }

    private func luminance(_ pixel: [Int]) -> Double {
        let red: Double = 0.2126 * linearChannel(pixel[0])
        let green: Double = 0.7152 * linearChannel(pixel[1])
        let blue: Double = 0.0722 * linearChannel(pixel[2])
        return red + green + blue
    }

    private func contrast(_ a: [Int], _ b: [Int]) -> Double {
        let x: Double = luminance(a)
        let y: Double = luminance(b)
        let lighter: Double = max(x, y) + 0.05
        let darker: Double = min(x, y) + 0.05
        return lighter / darker
    }

    func testInstalledAppListIsUniqueSortedAndReadable() {
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        let apps = AppChoice.installed(running: [finder, finder])
        XCTAssertEqual(apps.filter { $0.bundleID == "com.apple.finder" }.count, 1)
        XCTAssertTrue(apps.contains { $0.bundleID == "com.apple.Terminal" }, "应包含「实用工具」子目录")
        XCTAssertEqual(Set(apps.map(\.path)).count, apps.count)
        XCTAssertEqual(Set(apps.map(\.name)).count, apps.count)
        XCTAssertEqual(apps.map(\.name), apps.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }
}
