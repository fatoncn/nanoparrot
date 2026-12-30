import AppKit
import Carbon.HIToolbox
import Combine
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

    /// 私有通知中心加固定的当前值，不读取真实前台应用。
    @MainActor
    private final class FakeFrontmost {
        private(set) var bundleID: String?
        let center = NotificationCenter()

        init(_ bundleID: String? = "com.apple.finder") { self.bundleID = bundleID }

        var source: FrontmostAppSource { FrontmostAppSource(center: center, current: { self.bundleID }) }

        /// 只改当前值，不发通知。
        func setSilently(_ bundleID: String?) { self.bundleID = bundleID }

        func activate(_ bundleID: String?) {
            self.bundleID = bundleID
            center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        }
    }

    private final class FakeRunningApp: NSRunningApplication, @unchecked Sendable {
        override var bundleIdentifier: String? { "com.apple.ScreenSharing" }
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

    private func manager(
        _ defaults: UserDefaults, _ backend: FakeBackend, _ workspace: FakeWorkspace? = nil, front: FakeFrontmost? = nil
    ) -> AppShortcutManager {
        let workspace = workspace ?? FakeWorkspace()
        return AppShortcutManager(
            defaults: defaults, hotKeys: AppHotKeys(backend: backend),
            switcher: AppSwitcher(workspace: workspace), frontmost: (front ?? FakeFrontmost()).source
        )
    }

    // MARK: - 组合键

    func testKeyTableMatchesANSIKeyCodesAndLabels() {
        let expected = [
            kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
            kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
            kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z,
            kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
            50, 27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 49, 36, 48, 123, 124, 126, 125,
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111
        ].map(UInt32.init)
        XCTAssertEqual(AppShortcut.keys.map(\.code), expected)
        XCTAssertEqual(
            AppShortcut.keys.map(\.label).joined(),
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789`-=[]\\;',./Space↩⇥←→↑↓F1F2F3F4F5F6F7F8F9F10F11F12"
        )
        XCTAssertEqual(Set(AppShortcut.keys.map(\.code)).count, AppShortcut.keys.count)
        XCTAssertEqual(shortcut().label, "⌃⌥E")
        let all = shortcut(key: kVK_ANSI_7, modifiers: [.command, .shift, .option, .control])
        XCTAssertEqual(all.label, "⌃⌥⇧⌘7")
        XCTAssertEqual(all.combo.carbonModifiers, UInt32(controlKey | optionKey | shiftKey | cmdKey))
    }

    func testValidationRequiresPrimaryModifierAndSupportedKey() {
        for modifier in [ShortcutModifier.command, .option, .control] {
            XCTAssertTrue(shortcut(modifiers: [modifier]).isValid)
            XCTAssertTrue(shortcut(modifiers: [modifier, .shift]).isValid)
        }
        XCTAssertFalse(shortcut(modifiers: []).isValid)
        XCTAssertFalse(shortcut(modifiers: [.shift]).isValid)
        XCTAssertTrue(shortcut(key: kVK_Space).isValid)
        XCTAssertTrue(shortcut(key: kVK_F1).isValid)
        XCTAssertFalse(shortcut(key: kVK_F1, modifiers: []).isValid)
        for key in [kVK_F13, kVK_Escape, kVK_Delete, kVK_ANSI_Keypad1] { XCTAssertFalse(shortcut(key: key).isValid) }

        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        manager.start()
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
        manager.start()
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
        manager.start()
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
        manager.start()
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
        manager.start()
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
        manager.start()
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

    // MARK: - 远程桌面让路

    private let screenSharing = "com.apple.ScreenSharing"

    /// 两个已注册的快捷键；预先写入配置，再由 `start()` 注册。
    private func yieldFixture(
        front: FakeFrontmost
    ) -> (manager: AppShortcutManager, backend: FakeBackend, defaults: UserDefaults, items: [AppShortcut]) {
        let defaults = makeDefaults()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        let seed = manager(defaults, FakeBackend())
        items.forEach { XCTAssertNil(seed.save($0)) }
        let backend = FakeBackend()
        let manager = manager(defaults, backend, front: front)
        manager.start()
        return (manager, backend, defaults, items)
    }

    private func assertActive(
        _ backend: FakeBackend, _ items: [AppShortcut], _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            backend.active.values.map(\.keyCode).sorted(), items.map(\.keyCode).sorted(), message, file: file, line: line
        )
    }

    func testRemoteDesktopBundleIDsMatchExactlyIgnoringCase() {
        for id in [
            "com.apple.ScreenSharing", "com.apple.screensharing", "COM.APPLE.SCREENSHARING", "com.apple.RemoteDesktop",
            "com.microsoft.rdc.macos", "com.rustdesk.rustdesk", "com.carriez.RustDesk", "tv.parsec.www", "com.parsec.www",
            "com.moonlight-stream.Moonlight", "com.realvnc.vncviewer", "com.edovia.screens5.mac", "com.edovia.screens4.mac",
            "com.edovia.screens.mac", "com.teamviewer.TeamViewer", "com.philandro.anydesk", "com.jumpdesktop.mac",
            "com.p5sys.jump.mac.viewer.web", "com.teradici.pcoipclient", "com.vmware.horizon", "com.omnissa.horizon.client.mac",
            "com.citrix.XenAppViewer", "com.nomachine.nxdock", "com.parallels.desktop.console", "com.vmware.fusion",
            "com.utmapp.UTM", "org.virtualbox.app.VirtualBoxVM"
        ] { XCTAssertTrue(RemoteDesktopApps.contains(id), id) }
        for id in [nil, "", "com.apple.finder", "com.fatoncn.nanoparrot", "com.apple.ScreenSharing.helper", "apple.screensharing"] {
            XCTAssertFalse(RemoteDesktopApps.contains(id), id ?? "nil")
        }
    }

    /// 各发行版实际使用的 ID：App Store 版 Jump Desktop、Screens 5、NoMachine 会话窗口、Parallels 独立虚拟机进程。
    func testShippingVariantBundleIDsAreRecognized() {
        for id in [
            "com.p5sys.jump.mac.viewer", "com.edovia.screens.5", "com.nomachine.nxplayer", "com.parallels.vm",
            "com.p5sys.Jump.Mac.Viewer", "com.edovia.Screens.5", "com.nomachine.NXPlayer", "com.Parallels.VM"
        ] { XCTAssertTrue(RemoteDesktopApps.contains(id), id) }
    }

    func testRemoteDesktopInFrontReleasesKeysAndLeavingRestoresThem() {
        let front = FakeFrontmost()
        let (manager, backend, _, items) = yieldFixture(front: front)
        assertActive(backend, items)
        let remotes = [screenSharing, "COM.APPLE.screensharing", "com.microsoft.rdc.macos", "com.parallels.desktop.console"]
        for (index, remote) in remotes.enumerated() {
            front.activate(remote)
            assertActive(backend, [], remote)
            XCTAssertEqual(backend.removals, index + 1, "没有快捷键时连 handler 一起移除")
            XCTAssertFalse(backend.press(items[0].combo))
            let local = index.isMultiple(of: 2) ? "com.apple.finder" : "com.fatoncn.nanoparrot"
            front.activate(local)
            assertActive(backend, items, local)
        }
        XCTAssertEqual(manager.shortcuts, items)
        XCTAssertEqual(manager.shortcuts.map(\.appURLPath), ["/Apps/Target.app", "/Apps/Other.app"], "应用路径完整保留")

        let count = backend.log.count
        front.activate("com.apple.Safari")
        front.activate(nil)
        XCTAssertEqual(backend.log.count, count, "普通应用之间切换不重新注册")
        front.activate(screenSharing)
        let suspended = backend.log.count
        front.activate("com.vmware.fusion")
        XCTAssertEqual(backend.log.count, suspended, "两个远程应用之间切换保持挂起")
    }

    func testRestoredKeyStillOpensTheSavedCopy() {
        let front = FakeFrontmost()
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace, front: front)
        manager.start()
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        front.activate(screenSharing)
        front.activate("com.apple.finder")
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(workspace.calls, ["open /Apps/Target.app"])
    }

    func testStartingWithRemoteDesktopInFrontRegistersOnlyAfterLeaving() {
        let front = FakeFrontmost(screenSharing)
        let (manager, backend, _, items) = yieldFixture(front: front)
        XCTAssertTrue(backend.log.isEmpty)
        XCTAssertEqual(backend.installs, 0)
        front.activate("com.apple.finder")
        assertActive(backend, items)
        XCTAssertTrue(manager.unregistered.isEmpty)
    }

    /// `start()` 之前与 `stop()` 之后，前台切换都不得注册。
    func testFrontmostChangesOutsideLifetimeNeverRegister() {
        let front = FakeFrontmost(screenSharing)
        let (first, backend, defaults, _) = yieldFixture(front: front)
        first.stop()
        front.activate("com.apple.finder")
        XCTAssertTrue(backend.log.isEmpty)

        let idleFront = FakeFrontmost(screenSharing)
        let idleBackend = FakeBackend()
        let idle = manager(defaults, idleBackend, front: idleFront)
        idleFront.activate("com.apple.finder")
        XCTAssertTrue(idleBackend.log.isEmpty)
        XCTAssertEqual(idle.shortcuts.count, 2)
    }

    /// 保存不等于启动：`start()` 之前、`stop()` 之后保存都只落盘，随后切换前台或结束录制也不注册。
    func testSavingOutsideLifetimeOnlyPersists() {
        for stopped in [false, true] {
            let front = FakeFrontmost()
            let defaults = makeDefaults()
            let backend = FakeBackend()
            let manager = manager(defaults, backend, front: front)
            if stopped {
                manager.start()
                manager.stop()
            }
            let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
            items.forEach { XCTAssertNil(manager.save($0)) }
            front.activate(screenSharing)
            front.activate("com.apple.finder")
            manager.recorder.toggle(row(manager))
            manager.recorder.cancel()
            XCTAssertTrue(backend.log.isEmpty, "stopped=\(stopped)")
            XCTAssertEqual(backend.installs, 0)
            XCTAssertEqual(self.manager(defaults, FakeBackend()).shortcuts, items, "配置已落盘")
            manager.start()
            assertActive(backend, items, "启动后才注册")
        }
    }

    func testYieldSwitchDefaultsOnAppliesImmediatelyAndPersists() {
        let front = FakeFrontmost()
        let (manager, backend, defaults, items) = yieldFixture(front: front)
        XCTAssertNil(defaults.object(forKey: AppShortcutManager.yieldDefaultsKey), "老用户没有写过该键")
        XCTAssertTrue(manager.yieldInRemoteDesktop)
        front.activate(screenSharing)
        assertActive(backend, [])
        manager.setYieldInRemoteDesktop(false)
        assertActive(backend, items, "关闭后立即恢复")
        XCTAssertFalse(self.manager(defaults, FakeBackend()).yieldInRemoteDesktop, "重建后保留")
        manager.setYieldInRemoteDesktop(true)
        assertActive(backend, [], "重新开启后立即挂起")
        XCTAssertTrue(self.manager(defaults, FakeBackend()).yieldInRemoteDesktop)

        manager.setYieldInRemoteDesktop(false)
        front.activate("com.apple.finder")
        front.activate(screenSharing)
        assertActive(backend, items, "关闭时切到远程桌面不挂起")
    }

    /// 录制与远程桌面两个原因交错：任一仍成立就保持挂起。
    func testRecordingAndRemoteDesktopReasonsDoNotOverrideEachOther() {
        let front = FakeFrontmost()
        let (manager, backend, _, items) = yieldFixture(front: front)
        let recorder = manager.recorder
        recorder.toggle(row(manager))
        front.activate(screenSharing)
        recorder.cancel()
        XCTAssertNil(recorder.target)
        assertActive(backend, [], "录制结束但远程桌面仍在前台")
        front.activate("com.apple.finder")
        assertActive(backend, items)

        front.activate(screenSharing)
        recorder.toggle(row(manager))
        front.activate("com.fatoncn.nanoparrot")
        assertActive(backend, [], "离开远程桌面但仍在录制")
        manager.setYieldInRemoteDesktop(false)
        assertActive(backend, [], "关闭开关不影响录制挂起")
        recorder.cancel()
        assertActive(backend, items)
    }

    func testEditsWhileYieldingAreSavedButRegisteredOnlyAfterLeaving() {
        let front = FakeFrontmost()
        let (manager, backend, defaults, items) = yieldFixture(front: front)
        front.activate(screenSharing)
        let count = backend.log.count
        func assertStored(_ expected: [AppShortcut], _ step: String) {
            XCTAssertEqual(manager.shortcuts, expected, step)
            XCTAssertEqual(self.manager(defaults, FakeBackend()).shortcuts, expected, step)
            XCTAssertEqual(backend.log.count, count, "\(step)：不得触达系统注册")
        }
        let added = shortcut("Added", key: kVK_ANSI_N)
        XCTAssertNil(manager.save(added))
        assertStored(items + [added], "新增")
        manager.recorder.toggle(row(manager))
        manager.recorder.handle(.record(keyCode: UInt32(kVK_F5), modifiers: [.option]))
        var edited = items[0]
        (edited.keyCode, edited.modifiers) = (UInt32(kVK_F5), [.option])
        assertStored([edited, items[1], added], "录制改键")
        manager.delete(items[1].id)
        assertStored([edited, added], "删除")
        XCTAssertNotNil(manager.save(shortcut("Clash", key: kVK_ANSI_N)), "重复组合照常拒绝")

        backend.failures = [added.combo: OSStatus(eventHotKeyExistsErr)]
        front.activate("com.apple.finder")
        assertActive(backend, [edited])
        XCTAssertEqual(manager.unregistered, [added.id], "恢复时发现被占用，标出并可重试")
        backend.failures = [:]
        manager.retry(added)
        assertActive(backend, [edited, added])
    }

    func testFrontmostSourcePrefersNotifiedAppAndStopsWhenReleased() {
        let front = FakeFrontmost("com.apple.finder")
        var received: [String?] = []
        var token: AnyCancellable? = front.source.observe { received.append($0) }
        XCTAssertNotNil(token)
        let name = NSWorkspace.didActivateApplicationNotification
        front.center.post(name: name, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: FakeRunningApp()])
        front.center.post(name: name, object: nil)
        XCTAssertEqual(received, ["com.apple.ScreenSharing", "com.apple.finder"])
        token = nil
        front.center.post(name: name, object: nil)
        XCTAssertEqual(received.count, 2, "释放后不再接收通知")
    }

    /// 通知从后台线程发出时，仍在主线程更新挂起状态；释放后不再触发。
    func testBackgroundThreadNotificationIsHandledOnMainThread() async {
        let front = FakeFrontmost()
        let (manager, backend, _, items) = yieldFixture(front: front)
        var threads: [Bool] = []
        var token: AnyCancellable? = front.source.observe { _ in threads.append(Thread.isMainThread) }
        XCTAssertNotNil(token)
        front.setSilently(screenSharing)
        await postInBackground(front.center)
        assertActive(backend, [], "后台通知同样触发挂起")
        front.setSilently("com.apple.finder")
        await postInBackground(front.center)
        assertActive(backend, items)
        XCTAssertEqual(threads, [true, true])

        token = nil
        await postInBackground(front.center)
        XCTAssertEqual(threads.count, 2, "释放后不再触发")
        XCTAssertTrue(manager.unregistered.isEmpty)
    }

    /// 发送方会等主队列处理完才返回，所以主线程必须让出而不能阻塞。
    private func postInBackground(_ center: NotificationCenter) async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                XCTAssertFalse(Thread.isMainThread)
                center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
                DispatchQueue.main.async { done.resume() }
            }
        }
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

    /// 系统的 `hide()` 成功时也会返回 false，不得据此报错；隐藏还会清掉该条目之前的打开错误。
    func testHideNeverReportsAnIssueAndClearsEarlierOpenFailure() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace)
        manager.start()
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        XCTAssertTrue(backend.press(item.combo))
        workspace.finish(CocoaError(.fileNoSuchFile))
        XCTAssertEqual(manager.issues[item.id]?.hasPrefix("打开失败"), true, "打开失败仍须提示")

        let app = FakeApp("/Apps/Target.app") { [unowned workspace] in workspace.record($0) }
        workspace.frontmostApp = app
        workspace.hasWindow = true
        for succeeds in [false, true] {
            app.hideSucceeds = succeeds
            XCTAssertTrue(backend.press(item.combo))
            XCTAssertNil(manager.issues[item.id])
        }
        XCTAssertEqual(workspace.calls, ["open /Apps/Target.app", "hide", "hide"])
    }

    func testStaleOpenResultDoesNotOverwriteNewerAction() {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace)
        manager.start()
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        XCTAssertTrue(backend.press(item.combo))

        // 窗口已出现，但打开回调还没到；此时已改为隐藏，迟到的打开错误作废。
        let app = FakeApp("/Apps/Target.app") { [unowned workspace] in workspace.record($0) }
        workspace.frontmostApp = app
        workspace.hasWindow = true
        XCTAssertTrue(backend.press(item.combo))
        workspace.finish(CocoaError(.fileNoSuchFile))
        XCTAssertNil(manager.issues[item.id])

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
        manager.start()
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

    /// 快捷键列表只在设置窗口里，数量不影响主面板高度。
    func testShortcutCountDoesNotAffectPopoverHeight() {
        func height(extra: Int?) -> CGFloat {
            let defaults = makeDefaults()
            let model = Monitor(defaults: defaults)
            let manager = extra.map { sampleManager(defaults, extra: $0) } ?? manager(defaults, FakeBackend())
            return host(PopoverView(model: model, expanded: true, shortcuts: manager)).fittingSize.height
        }
        XCTAssertEqual(height(extra: 20), height(extra: nil), accuracy: 0.5)
    }

    /// 启动时被占用的快捷键可直接重试；打开、隐藏失败不属于注册失败，不提供重试。
    func testRetryRegistersKeyThatFailedAtStartup() {
        let defaults = makeDefaults()
        let item = shortcut()
        XCTAssertNil(manager(defaults, FakeBackend()).save(item))
        let backend = FakeBackend()
        backend.failures = [item.combo: OSStatus(eventHotKeyExistsErr)]
        let restarted = manager(defaults, backend)
        restarted.start()
        XCTAssertEqual(restarted.unregistered, [item.id])

        restarted.retry(item)
        XCTAssertEqual(restarted.unregistered, [item.id], "仍被占用时保留重试入口")
        XCTAssertNotNil(restarted.issues[item.id])
        backend.failures = [:]
        restarted.retry(item)
        XCTAssertTrue(restarted.unregistered.isEmpty)
        XCTAssertNil(restarted.issues[item.id])
        XCTAssertEqual(restarted.shortcuts, [item])
    }

    /// 已绑定行、录制态、冲突提示与搜索空态里的每段文字；坐标取自固定宽度 330 的版式。
    func testShortcutSectionContrast() throws {
        let apps = [AppChoice(bundleID: "com.example.free", path: "/Apps/Free.app", name: "Free")]
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            func check(_ manager: AppShortcutManager, query: String = "", _ regions: [(String, Range<Int>, Range<Int>)]) throws {
                let content = AppShortcutSettingsSection(manager: manager, apps: apps, query: query)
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
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent("shortcuts-\(name)-\(regions[0].0).png"))
                }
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
            // 开关 10…25，两行说明 27…53，搜索框 61…83，第一行 91…111，第二行 117…137，冲突提示 139 起，添加列表 170 起；单位 pt。
            let idle = sampleManager(makeDefaults())
            try check(idle, [
                ("开关", 28..<250, 11..<24), ("开关说明", 12..<310, 28..<39), ("搜索占位", 18..<200, 65..<79),
                ("应用名", 34..<70, 94..<108), ("组合键", 262..<288, 95..<107), ("删除", 295..<319, 94..<108),
                ("重试", 268..<291, 120..<134), ("冲突提示", 12..<200, 140..<151), ("录入入口", 245..<312, 174..<186)
            ])
            let recording = sampleManager(makeDefaults())
            recording.recorder.toggle(ShortcutRow.rows(shortcuts: recording.shortcuts, apps: apps).bound[0])
            defer { recording.recorder.cancel() }
            try check(recording, [("录制中", 215..<282, 95..<107)])
            try check(idle, query: "无匹配", [("空态", 100..<230, 113..<133), ("清空按钮", 298..<312, 65..<79)])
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
        XCTAssertTrue(apps.filter { $0.matches("terminal") }.contains { $0.bundleID == "com.apple.Terminal" }, "英文文件名不随系统语言变化")
        XCTAssertEqual(AppChoice.defaultDirectories.last?.path, NSHomeDirectory() + "/Applications")
    }

    // MARK: - 搜索

    func testScanCoversInjectedUserDirectoryAndOneNestedLevel() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nanoparrot-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        func install(_ path: String, _ info: [String: String]) throws {
            let contents = root.appendingPathComponent(path).appendingPathComponent("Contents", isDirectory: true)
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        try install("Applications/Alpha.app", [
            "CFBundleIdentifier": "com.example.alpha", "CFBundleName": "ShortName", "CFBundleDisplayName": "Long Title"
        ])
        try install("Applications/Web Apps/Beta.app", ["CFBundleIdentifier": "com.example.beta"])
        try install("Applications/a/b/TooDeep.app", ["CFBundleIdentifier": "com.example.deep"])
        try install("Applications/NoID.app", ["CFBundleName": "NoID"])
        let apps = AppChoice.installed(running: [], directories: [root.appendingPathComponent("Applications"), root.appendingPathComponent("Missing")])
        XCTAssertEqual(apps.map(\.bundleID), ["com.example.alpha", "com.example.beta"])
        let alpha = try XCTUnwrap(apps.first)
        XCTAssertEqual(alpha.bundleFileName, "Alpha")
        XCTAssertEqual(alpha.infoNames, ["ShortName", "Long Title"])
        for query in ["alpha", "shortname", "long t"] { XCTAssertEqual(apps.filter { $0.matches(query) }.map(\.name), ["Alpha"], query) }
    }

    private let sampleApps = [
        AppChoice(
            bundleID: "com.apple.Terminal", path: "/Apps/Utilities/Terminal.app", name: "终端",
            bundleFileName: "Terminal", infoNames: ["Terminal"]
        ),
        AppChoice(bundleID: "com.apple.Notes", path: "/Apps/Notes.app", name: "备忘录", bundleFileName: "Notes"),
        AppChoice(bundleID: "com.example.target", path: "/Apps/Target.app", name: "目标", bundleFileName: "Target", infoNames: ["Tgt"])
    ]

    func testSearchMatchesLocalizedNameFileNameInfoNameAndBundleID() {
        func found(_ query: String) -> [String] { sampleApps.filter { $0.matches(query) }.map(\.name) }
        XCTAssertEqual(found("终端"), ["终端"])
        XCTAssertEqual(found("  tErMi \n"), ["终端"])
        XCTAssertEqual(found("备忘"), ["备忘录"])
        XCTAssertEqual(found("notes"), ["备忘录"])
        XCTAssertEqual(found("TGT"), ["目标"])
        XCTAssertEqual(found("com.APPLE"), ["终端", "备忘录"])
        XCTAssertEqual(found(" "), ["终端", "备忘录", "目标"])
        XCTAssertEqual(found("不存在"), [])
        // 只有文件名含关键词。
        let word = AppChoice(
            bundleID: "org.company.one", path: "/Apps/Word.app", name: "文字", bundleFileName: "Word", infoNames: ["Office"]
        )
        XCTAssertTrue(word.matches("word"))
    }

    func testRowsPutBoundAppsFirstAndKeepUninstalledOnes() {
        let gone = shortcut("Gone", key: kVK_ANSI_G)
        let all = ShortcutRow.rows(shortcuts: [shortcut(), gone], apps: sampleApps)
        XCTAssertEqual(all.bound.map(\.name), ["Target", "Gone"])
        XCTAssertEqual(all.unbound.map(\.name), ["终端", "备忘录"], "已绑定的不再出现在添加列表")
        func bound(_ query: String) -> [String] { ShortcutRow.rows(shortcuts: [shortcut(), gone], apps: sampleApps, query: query).bound.map(\.name) }
        XCTAssertEqual(bound("目标"), ["Target"], "已绑定的也按当前应用名匹配")
        XCTAssertEqual(bound("gone"), ["Gone"])
        XCTAssertEqual(bound("com.example"), ["Target", "Gone"])
        XCTAssertEqual(bound("终端"), [])
    }

    func testRowIgnoresAnotherAppAtTheSavedPath() throws {
        let item = shortcut()
        let intruder = AppChoice(bundleID: "org.example.intruder", path: "/Apps/Target.app", name: "闯入者", bundleFileName: "Target")
        func bound(_ apps: [AppChoice], _ query: String = "") -> [ShortcutRow] {
            ShortcutRow.rows(shortcuts: [item], apps: apps, query: query).bound
        }
        XCTAssertEqual(bound([intruder], item.bundleID).map(\.name), ["Target"], "按原 Bundle ID 仍能搜到")
        XCTAssertTrue(bound([intruder], "intruder").isEmpty)
        XCTAssertTrue(bound([intruder], "闯入者").isEmpty)
        XCTAssertEqual(ShortcutRow.rows(shortcuts: [item], apps: [intruder], query: "intruder").unbound.map(\.name), ["闯入者"])
        let fallback = try XCTUnwrap(bound([intruder]).first)
        XCTAssertEqual(fallback.app.path, "", "不显示别的应用的图标")
        XCTAssertEqual(fallback.shortcut, item, "保存的路径不变")

        // 唯一的同 ID 副本可采用；多于一份时不猜测。
        let copies = ["/One/Target.app", "/Two/Target.app"].map { AppChoice(bundleID: item.bundleID, path: $0, name: $0) }
        XCTAssertEqual(bound([intruder, copies[0]]).first?.app.path, copies[0].path)
        XCTAssertEqual(bound([intruder] + copies).first?.app.path, "")
        // 应用已卸载。
        XCTAssertEqual(bound([], "com.example.TARGET").map(\.app.path), [""])
    }

    /// 所选应用仍在磁盘上、只是不在扫描目录里：保留所选路径，不改认另一副本。
    func testRowKeepsValidSavedPathOutsideScannedDirectories() throws {
        let path = "/System/Library/CoreServices/Finder.app"
        var item = shortcut()
        item.bundleID = "com.apple.finder"
        item.appURLPath = path
        let other = AppChoice(bundleID: item.bundleID, path: "/Other/Finder.app", name: "Finder")
        XCTAssertEqual(ShortcutRow.rows(shortcuts: [item], apps: [other]).bound.map(\.app.path), [path])
    }

    // MARK: - 录制判定

    private func interpret(_ key: Int, _ flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> ShortcutKeyRecorder.Action {
        ShortcutKeyRecorder.interpret(type: .keyDown, keyCode: UInt16(key), flags: flags, isRepeat: isRepeat)
    }

    func testInterpretRecordsEverySupportedKey() {
        for key in AppShortcut.keys {
            XCTAssertEqual(
                interpret(Int(key.code), [.control, .option]), .record(keyCode: key.code, modifiers: [.control, .option]), key.label
            )
        }
        // 功能键与方向键自带 `.function` / `.numericPad`，大写锁定也不影响判定。
        XCTAssertEqual(
            interpret(kVK_LeftArrow, [.command, .shift, .function, .numericPad, .capsLock]),
            .record(keyCode: UInt32(kVK_LeftArrow), modifiers: [.shift, .command])
        )
        XCTAssertEqual(shortcut(key: kVK_Space).label, "⌃⌥Space")
        XCTAssertEqual(shortcut(key: kVK_F12, modifiers: [.command]).label, "⌘F12")
        XCTAssertEqual(shortcut(key: kVK_ANSI_Backslash).label, "⌃⌥\\")
    }

    func testInterpretRejectsBareUnsupportedAndReservedKeys() {
        for flags in [NSEvent.ModifierFlags(), .shift, .capsLock, .function] {
            XCTAssertEqual(interpret(kVK_ANSI_T, flags), .reject("快捷键需至少包含 ⌃、⌥ 或 ⌘ 之一"))
        }
        for key in [kVK_F13, kVK_ANSI_Keypad1, kVK_Escape, kVK_Delete] {
            XCTAssertEqual(interpret(key, .control), .reject("不支持这个按键，请换一个"))
        }
        let reserved: [(Int, NSEvent.ModifierFlags)] = [
            (kVK_ANSI_W, .command), (kVK_ANSI_Q, .command), (kVK_ANSI_H, .command), (kVK_ANSI_M, .command),
            (kVK_ANSI_H, [.command, .option]), (kVK_ANSI_Q, [.command, .shift]), (kVK_ANSI_Q, [.command, .control]),
            (kVK_Tab, .command), (kVK_Space, .command), (kVK_ANSI_V, .command), (kVK_ANSI_Comma, .command)
        ]
        for (key, flags) in reserved {
            guard case .reject(let reason) = interpret(key, flags) else { XCTFail("\(key) 应被拒绝"); continue }
            XCTAssertTrue(reason.contains("系统保留快捷键"), reason)
        }
        let allowed: [(Int, NSEvent.ModifierFlags)] = [
            (kVK_ANSI_W, .control), (kVK_ANSI_Q, [.control, .option, .command]), (kVK_ANSI_V, [.command, .option])
        ]
        for (key, flags) in allowed {
            guard case .record = interpret(key, flags) else { XCTFail("\(key) 应可录制"); continue }
        }
    }

    func testInterpretCancelsPreviewsAndIgnoresRepeat() {
        for key in [kVK_Escape, kVK_Delete, kVK_ForwardDelete] {
            XCTAssertEqual(interpret(key), .cancel)
            XCTAssertEqual(interpret(key, [.shift, .function]), .cancel)
        }
        XCTAssertEqual(interpret(kVK_ANSI_T, .control, isRepeat: true), .ignore)
        XCTAssertEqual(interpret(kVK_Escape, isRepeat: true), .ignore)
        func changed(_ flags: NSEvent.ModifierFlags) -> ShortcutKeyRecorder.Action {
            ShortcutKeyRecorder.interpret(type: .flagsChanged, keyCode: UInt16(kVK_Control), flags: flags)
        }
        XCTAssertEqual(changed([.command, .option, .control]), .preview([.control, .option, .command]))
        XCTAssertEqual(changed([]), .preview([]))
        XCTAssertEqual(ShortcutKeyRecorder.interpret(type: .keyUp, keyCode: 0, flags: .control), .ignore)
    }

    // MARK: - 录制流程

    private func row(_ manager: AppShortcutManager, _ index: Int = 0) -> ShortcutRow {
        ShortcutRow.rows(shortcuts: manager.shortcuts, apps: sampleApps).bound[index]
    }

    func testRecordingSuspendsHotKeysAndSavesInPlace() {
        let defaults = makeDefaults()
        let backend = FakeBackend()
        let manager = manager(defaults, backend)
        manager.start()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        items.forEach { XCTAssertNil(manager.save($0)) }
        let recorder = manager.recorder

        recorder.toggle(row(manager))
        XCTAssertTrue(backend.active.isEmpty, "录制期间全部挂起")
        XCTAssertEqual(backend.removals, 1)
        XCTAssertFalse(backend.press(items[0].combo))
        XCTAssertTrue(recorder.handle(.preview([.control])))
        XCTAssertEqual(recorder.preview, [.control])
        XCTAssertTrue(recorder.handle(.ignore))
        XCTAssertTrue(recorder.handle(.reject("x")))
        XCTAssertEqual(recorder.notice?.text, "x")
        XCTAssertNotNil(recorder.target, "拒绝后继续等待按键")
        XCTAssertTrue(backend.active.isEmpty)

        XCTAssertTrue(recorder.handle(.record(keyCode: UInt32(kVK_F5), modifiers: [.option])))
        XCTAssertNil(recorder.target)
        XCTAssertNil(recorder.notice)
        XCTAssertEqual(manager.shortcuts.map(\.id), items.map(\.id), "原地改键")
        XCTAssertEqual(manager.shortcuts[0].label, "⌥F5")
        XCTAssertEqual(Set(backend.active.values), Set(manager.shortcuts.map(\.combo)))
        XCTAssertEqual(backend.active.count, 2)
        XCTAssertEqual(self.manager(defaults, FakeBackend()).shortcuts, manager.shortcuts, "已落盘")
        XCTAssertFalse(recorder.handle(.cancel), "非录制态不拦截按键")

        // 未绑定的应用：新增一条。
        recorder.toggle(ShortcutRow(app: sampleApps[0]))
        recorder.handle(.record(keyCode: UInt32(kVK_ANSI_T), modifiers: [.control, .option]))
        XCTAssertEqual(manager.shortcuts.last?.bundleID, "com.apple.Terminal")
        XCTAssertEqual(manager.shortcuts.last?.displayName, "终端")
        XCTAssertEqual(backend.active.count, 3)
    }

    /// `⌘Z` 与 `⇧⌘Z` 是撤销和重做，录制时拒绝；已保存的旧记录仍可加载并注册。
    func testUndoAndRedoAreRejectedWhileRecordingButStoredOnesStillLoad() {
        let defaults = makeDefaults()
        let backend = FakeBackend()
        let manager = manager(defaults, backend)
        manager.start()
        XCTAssertNil(manager.save(shortcut()))
        let stored = defaults.data(forKey: AppShortcutManager.defaultsKey)
        manager.recorder.toggle(row(manager))
        for (flags, label) in [(NSEvent.ModifierFlags.command, "⌘Z"), ([.command, .shift], "⇧⌘Z")] {
            let action = interpret(kVK_ANSI_Z, flags)
            XCTAssertEqual(action, .reject("\(label) 是系统保留快捷键，请换一个组合"))
            manager.recorder.handle(action)
            XCTAssertNotNil(manager.recorder.target, "拒绝后保持录制")
            XCTAssertEqual(manager.recorder.notice?.text.hasPrefix(label), true)
        }
        XCTAssertTrue(backend.active.isEmpty)
        XCTAssertEqual(defaults.data(forKey: AppShortcutManager.defaultsKey), stored)
        manager.recorder.cancel()
        XCTAssertEqual(interpret(kVK_ANSI_Z, [.command, .option]), .record(keyCode: UInt32(kVK_ANSI_Z), modifiers: [.option, .command]))

        let redo = shortcut("Other", key: kVK_ANSI_Z, modifiers: [.shift, .command])
        XCTAssertNil(manager.save(redo))
        let restarted = self.manager(defaults, FakeBackend())
        restarted.start()
        XCTAssertEqual(restarted.shortcuts.last, redo)
        XCTAssertTrue(restarted.unregistered.isEmpty)
    }

    func testRecordingConflictsKeepEveryWorkingKey() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        manager.start()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        items.forEach { XCTAssertNil(manager.save($0)) }
        let taken = shortcut(key: kVK_ANSI_R).combo
        backend.failures = [taken: OSStatus(eventHotKeyExistsErr)]
        for (combo, message) in [(items[1].combo, "⌃⌥O 已用于「Other」"), (taken, "⌃⌥R 已被其他应用占用，请换一个组合")] {
            manager.recorder.toggle(row(manager))
            XCTAssertNil(manager.recorder.notice, "新一次录制清除旧提示")
            manager.recorder.handle(.record(keyCode: combo.keyCode, modifiers: [.control, .option]))
            XCTAssertNil(manager.recorder.target)
            XCTAssertEqual(manager.recorder.notice?.text, message)
            XCTAssertEqual(manager.recorder.notice?.target, items[0].id.uuidString)
            XCTAssertEqual(manager.shortcuts, items)
            XCTAssertEqual(Set(backend.active.values), Set(items.map(\.combo)))
        }
    }

    /// 同一应用的两份副本：在添加列表里选另一份即原地改指向，不新增记录；失败时原绑定不变。
    func testRecordingAnotherCopyRetargetsTheSameRecord() throws {
        let defaults = makeDefaults()
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(defaults, backend, workspace)
        manager.start()
        let (a, b) = ("/Apps/Target.app", "/Copy/Target.app")
        workspace.bundles[b] = "com.example.target"
        let copies = [a, b].map { AppChoice(bundleID: "com.example.target", path: $0, name: "Target（\($0)）") }
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        items.forEach { XCTAssertNil(manager.save($0)) }
        func rows() -> (bound: [ShortcutRow], unbound: [ShortcutRow]) { ShortcutRow.rows(shortcuts: manager.shortcuts, apps: copies) }
        func record(_ key: Int) throws {
            manager.recorder.toggle(try XCTUnwrap(rows().unbound.first))
            XCTAssertTrue(backend.active.isEmpty)
            manager.recorder.handle(.record(keyCode: UInt32(key), modifiers: [.control, .option]))
        }
        XCTAssertEqual(rows().unbound.map(\.app.path), [b], "已占用的副本只出现一次")

        let stored = defaults.data(forKey: AppShortcutManager.defaultsKey)
        backend.failures = [shortcut(key: kVK_ANSI_R).combo: OSStatus(eventHotKeyExistsErr)]
        for key in [kVK_ANSI_O, kVK_ANSI_R] {
            try record(key)
            XCTAssertEqual(manager.recorder.notice?.target, b, "提示显示在所点的那一行")
            XCTAssertEqual(manager.shortcuts, items)
            XCTAssertEqual(defaults.data(forKey: AppShortcutManager.defaultsKey), stored)
            XCTAssertEqual(Set(backend.active.values), Set(items.map(\.combo)))
        }

        try record(kVK_ANSI_E)
        XCTAssertNil(manager.recorder.notice, "沿用原组合键不与自己冲突")
        XCTAssertEqual(manager.shortcuts.map(\.id), items.map(\.id))
        XCTAssertEqual(manager.shortcuts[0].appURLPath, b)
        XCTAssertEqual(manager.shortcuts[0].displayName, copies[1].name)
        XCTAssertEqual(rows().unbound.map(\.app.path), [a], "原副本回到添加列表")
        XCTAssertEqual(Set(backend.active.values), Set(items.map(\.combo)))
        XCTAssertTrue(backend.press(items[0].combo))
        XCTAssertEqual(workspace.calls, ["open \(b)"])
        XCTAssertEqual(self.manager(defaults, FakeBackend()).shortcuts, manager.shortcuts, "已落盘")
    }

    func testMissingTargetWithTwoCandidatesCanBeReselected() throws {
        let backend = FakeBackend()
        let workspace = FakeWorkspace()
        let manager = manager(makeDefaults(), backend, workspace)
        manager.start()
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        let paths = ["/One/Target.app", "/Two/Target.app"]
        workspace.bundles = Dictionary(uniqueKeysWithValues: paths.map { ($0, item.bundleID) })
        workspace.installed = paths.map { URL(fileURLWithPath: $0) }
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(manager.issues[item.id], "找不到该应用或有多个副本，请重新选择")

        let apps = paths.map { AppChoice(bundleID: item.bundleID, path: $0, name: $0) }
        let rows = ShortcutRow.rows(shortcuts: manager.shortcuts, apps: apps)
        XCTAssertEqual(rows.bound.map(\.name), ["Target"])
        XCTAssertEqual(rows.unbound.map(\.app.path), paths, "两份候选都可选")
        manager.recorder.toggle(rows.unbound[1])
        manager.recorder.handle(.record(keyCode: item.keyCode, modifiers: item.modifiers))
        XCTAssertEqual(manager.shortcuts.map(\.id), [item.id])
        XCTAssertEqual(manager.shortcuts[0].appURLPath, paths[1])
        XCTAssertNil(manager.issues[item.id])
        XCTAssertTrue(backend.press(item.combo))
        XCTAssertEqual(workspace.calls, ["open \(paths[1])"])
    }

    func testCancelSwitchRowAndStopAreIdempotent() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        manager.start()
        let items = [shortcut(), shortcut("Other", key: kVK_ANSI_O)]
        items.forEach { XCTAssertNil(manager.save($0)) }
        let recorder = manager.recorder
        func assertRestored(_ step: String) {
            XCTAssertNil(recorder.target, step)
            XCTAssertNil(recorder.notice, step)
            XCTAssertEqual(manager.shortcuts, items, step)
            XCTAssertEqual(backend.active.values.map(\.keyCode).sorted(), items.map(\.keyCode).sorted(), step)
        }
        recorder.toggle(row(manager))
        recorder.toggle(row(manager, 1))
        XCTAssertEqual(recorder.target, items[1].id.uuidString, "同一时刻只录制一行")
        XCTAssertTrue(backend.active.isEmpty)
        recorder.toggle(row(manager, 1))
        assertRestored("再次点击")
        recorder.toggle(row(manager))
        recorder.handle(.cancel)
        assertRestored("Esc")
        let count = backend.log.count
        recorder.cancel()
        manager.resumeHotKeys()
        XCTAssertEqual(backend.log.count, count, "重复恢复不再注册")

        recorder.toggle(row(manager))
        manager.stop()
        recorder.cancel()
        XCTAssertTrue(backend.active.isEmpty, "退出应用后不再恢复")
    }

    /// 录制期间组合被别的应用抢走：恢复时标出来并可重试；启动时失败、恢复时成功的则清除提示。
    func testResumeReportsLostKeysAndClearsRecoveredOnes() {
        let backend = FakeBackend()
        let manager = manager(makeDefaults(), backend)
        manager.start()
        let item = shortcut()
        XCTAssertNil(manager.save(item))
        manager.recorder.toggle(row(manager))
        backend.failures = [item.combo: OSStatus(eventHotKeyExistsErr)]
        manager.recorder.cancel()
        XCTAssertEqual(manager.unregistered, [item.id])
        XCTAssertNotNil(manager.issues[item.id])
        backend.failures = [:]
        manager.recorder.toggle(row(manager))
        manager.recorder.cancel()
        XCTAssertTrue(manager.unregistered.isEmpty)
        XCTAssertNil(manager.issues[item.id])
        XCTAssertEqual(Array(backend.active.values), [item.combo])
    }

    /// v0.2.6 写入的原始 JSON，字段与键码固定写出，不经当前代码生成。
    func testStoredV026RecordsLoadUnchanged() throws {
        let defaults = makeDefaults()
        let json = #"[{"id":"6B1F3C52-0B0E-4B6A-9E0B-2D1B7C1C5A01","bundleID":"com.apple.Terminal","displayName":"终端","# +
            #""appURLPath":"/System/Applications/Utilities/Terminal.app","keyCode":17,"modifiers":["control","option"]},"# +
            #"{"id":"6B1F3C52-0B0E-4B6A-9E0B-2D1B7C1C5A02","bundleID":"com.example.w","displayName":"W","keyCode":13,"modifiers":["command"]}]"#
        defaults.set(Data(json.utf8), forKey: AppShortcutManager.defaultsKey)
        let backend = FakeBackend()
        let manager = manager(defaults, backend)
        manager.start()
        XCTAssertEqual(manager.shortcuts.map(\.label), ["⌃⌥T", "⌘W"], "已保存的保留组合照常可用")
        XCTAssertEqual(manager.shortcuts.map(\.id.uuidString.last), ["1", "2"])
        XCTAssertEqual(backend.active.count, 2)
        XCTAssertEqual(defaults.data(forKey: AppShortcutManager.defaultsKey), Data(json.utf8), "读取不改写存量数据")
    }
}
