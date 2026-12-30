import AppKit
import Carbon.HIToolbox
import Combine

enum ShortcutModifier: String, Codable, CaseIterable {
    case control, option, shift, command

    var symbol: String { ["⌃", "⌥", "⇧", "⌘"][Self.allCases.firstIndex(of: self)!] }
    var carbonFlag: UInt32 { UInt32([controlKey, optionKey, shiftKey, cmdKey][Self.allCases.firstIndex(of: self)!]) }
}

struct AppShortcut: Codable, Equatable, Identifiable {
    var id = UUID()
    var bundleID: String
    var displayName: String
    var appURLPath: String?
    var keyCode: UInt32
    var modifiers: [ShortcutModifier]

    static let modifierHint = "快捷键需至少包含 ⌃、⌥ 或 ⌘ 之一"
    static let keyHint = "不支持这个按键，请换一个"

    /// 物理 ANSI 键位：A–Z、0–9，其后是符号键、空白键、方向键与 F1–F12。
    static let keys: [(label: String, code: UInt32)] = zip(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
        [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
         29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
    ).map { (String($0), $1) } + [
        ("`", kVK_ANSI_Grave), ("-", kVK_ANSI_Minus), ("=", kVK_ANSI_Equal), ("[", kVK_ANSI_LeftBracket),
        ("]", kVK_ANSI_RightBracket), ("\\", kVK_ANSI_Backslash), (";", kVK_ANSI_Semicolon), ("'", kVK_ANSI_Quote),
        (",", kVK_ANSI_Comma), (".", kVK_ANSI_Period), ("/", kVK_ANSI_Slash),
        ("Space", kVK_Space), ("↩", kVK_Return), ("⇥", kVK_Tab),
        ("←", kVK_LeftArrow), ("→", kVK_RightArrow), ("↑", kVK_UpArrow), ("↓", kVK_DownArrow),
        ("F1", kVK_F1), ("F2", kVK_F2), ("F3", kVK_F3), ("F4", kVK_F4), ("F5", kVK_F5), ("F6", kVK_F6),
        ("F7", kVK_F7), ("F8", kVK_F8), ("F9", kVK_F9), ("F10", kVK_F10), ("F11", kVK_F11), ("F12", kVK_F12)
    ].map { ($0, UInt32($1)) }

    var combo: KeyCombo {
        KeyCombo(keyCode: keyCode, carbonModifiers: modifiers.reduce(0) { $0 | $1.carbonFlag })
    }
    var label: String {
        ShortcutModifier.allCases.filter(modifiers.contains).map(\.symbol).joined()
            + (Self.keys.first { $0.code == keyCode }?.label ?? "?")
    }
    var hasPrimaryModifier: Bool { modifiers.contains { $0 != .shift } }
    var isValid: Bool { hasPrimaryModifier && Self.keys.contains { $0.code == keyCode } }

    /// 窗口、退出与编辑类标准组合，全局占用会让所有应用失去这些操作。只在录制时拒绝，已保存的记录照常可用。
    var isReserved: Bool {
        guard modifiers.contains(.command) else { return false }
        switch Int(keyCode) {
        case kVK_ANSI_Q: return !(modifiers.contains(.control) && modifiers.contains(.option))
        case kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_Tab, kVK_ANSI_Grave: return !modifiers.contains(.control)
        case kVK_ANSI_X, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_A, kVK_ANSI_Comma, kVK_Space: return modifiers == [.command]
        case kVK_ANSI_Z: return Set(modifiers).isSubset(of: [.command, .shift])
        default: return false
        }
    }
}

// MARK: - 切换

extension URL {
    /// 每次读磁盘：`Bundle` 会按路径缓存，应用被删除或换成别的应用后仍返回旧 ID。
    var appInfo: [String: Any] { CFBundleCopyInfoDictionaryForURL(self as CFURL) as? [String: Any] ?? [:] }
    var appBundleID: String? { appInfo["CFBundleIdentifier"] as? String }
}

@MainActor
protocol RunningAppControlling {
    var processIdentifier: pid_t { get }
    var bundleURL: URL? { get }
    var isHidden: Bool { get }
    @discardableResult func hide() -> Bool
    @discardableResult func unhide() -> Bool
}

extension NSRunningApplication: RunningAppControlling {}

@MainActor
protocol WorkspaceControlling {
    var frontmostApp: RunningAppControlling? { get }
    func runningApps(bundleID: String) -> [RunningAppControlling]
    func hasOnScreenStandardWindow(pid: pid_t) -> Bool
    func bundleID(at url: URL) -> String?
    func installedURLs(bundleID: String) -> [URL]
    func open(_ url: URL, completion: @escaping @MainActor (Error?) -> Void)
}

struct SystemWorkspace: WorkspaceControlling {
    var frontmostApp: RunningAppControlling? { NSWorkspace.shared.frontmostApplication }
    func runningApps(bundleID: String) -> [RunningAppControlling] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    }
    func bundleID(at url: URL) -> String? { url.appBundleID }
    func installedURLs(bundleID: String) -> [URL] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
    }
    func open(_ url: URL, completion: @escaping @MainActor (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            Task { @MainActor in completion(error) }
        }
    }

    func hasOnScreenStandardWindow(pid: pid_t) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return Self.containsStandardWindow(windows as? [[CFString: Any]] ?? [], pid: pid)
    }

    /// 不读取窗口标题：标题受录屏权限保护，其余字段不需要授权。
    static func containsStandardWindow(_ windows: [[CFString: Any]], pid: pid_t) -> Bool {
        windows.contains { window in
            guard (window[kCGWindowOwnerPID] as? NSNumber)?.int32Value == pid, window[kCGWindowLayer] as? Int == 0,
                  (window[kCGWindowAlpha] as? Double ?? 0) > 0.01,
                  let bounds = window[kCGWindowBounds] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
            return rect.width >= 40 && rect.height >= 40
        }
    }
}

@MainActor
final class AppSwitcher {
    private let workspace: WorkspaceControlling
    private var opening: Set<String> = []
    /// 每个快捷键最近一次实际动作的序号；较早的打开回调据此作废，不覆盖更新的结果。
    private var generations: [UUID: UInt64] = [:]

    init(workspace: WorkspaceControlling? = nil) { self.workspace = workspace ?? SystemWorkspace() }

    /// 只有「在最前且当前屏幕确有可见窗口」才隐藏。窗口全部最小化或在别的桌面时，系统仍可能把目标报告为最前，此时应当打开。
    /// `completion` 收到找不到应用或打开失败的原因，其余为 nil；隐藏只发出请求，不报告结果。
    func toggle(_ shortcut: AppShortcut, completion: @escaping @MainActor (String?) -> Void) {
        guard let url = resolve(shortcut) else {
            beginAction(shortcut.id)
            return completion("找不到该应用或有多个副本，请重新选择")
        }
        // 同一应用可能装有多个副本，只操作所选路径的那一份。
        func isTarget(_ app: RunningAppControlling) -> Bool {
            app.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
        }
        let frontmost = workspace.frontmostApp.flatMap { isTarget($0) ? $0 : nil }
        if let frontmost, !frontmost.isHidden, workspace.hasOnScreenStandardWindow(pid: frontmost.processIdentifier) {
            beginAction(shortcut.id)
            // 返回值不代表结果：隐藏是异步的，实测成功隐藏时也返回 false。
            frontmost.hide()
            return completion(nil)
        }
        let bundleID = shortcut.bundleID
        guard opening.insert(bundleID).inserted else { return }
        let generation = beginAction(shortcut.id)
        if let running = frontmost ?? workspace.runningApps(bundleID: bundleID).first(where: isTarget), running.isHidden {
            running.unhide()
        }
        workspace.open(url) { [weak self] error in
            guard let self else { return }
            self.opening.remove(bundleID)
            guard self.generations[shortcut.id] == generation else { return }
            completion(error.map { "打开失败：\($0.localizedDescription)" })
        }
    }

    @discardableResult
    private func beginAction(_ id: UUID) -> UInt64 {
        let next = generations[id, default: 0] &+ 1
        generations[id] = next
        return next
    }

    /// 优先用所选路径；路径失效时只接受唯一的安装副本。
    func resolve(_ shortcut: AppShortcut) -> URL? {
        let bundleID = shortcut.bundleID
        if let url = shortcut.appURLPath.map({ URL(fileURLWithPath: $0) }), workspace.bundleID(at: url) == bundleID { return url }
        let candidates = workspace.installedURLs(bundleID: bundleID).filter { workspace.bundleID(at: $0) == bundleID }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

// MARK: - 远程桌面让路

enum RemoteDesktopApps {
    /// 一律小写，比对前先归一。
    private static let bundleIDs: Set<String> = [
        // 屏幕共享与远程桌面
        "com.apple.screensharing", "com.apple.remotedesktop", "com.microsoft.rdc.macos",
        "com.rustdesk.rustdesk", "com.carriez.rustdesk", "tv.parsec.www", "com.parsec.www",
        "com.moonlight-stream.moonlight", "com.realvnc.vncviewer",
        "com.edovia.screens.5", "com.edovia.screens5.mac", "com.edovia.screens4.mac", "com.edovia.screens.mac",
        "com.teamviewer.teamviewer", "com.philandro.anydesk",
        "com.jumpdesktop.mac", "com.p5sys.jump.mac.viewer", "com.p5sys.jump.mac.viewer.web",
        "com.teradici.pcoipclient", "com.vmware.horizon", "com.omnissa.horizon.client.mac",
        "com.citrix.xenappviewer", "com.nomachine.nxdock", "com.nomachine.nxplayer",
        // 桌面虚拟机
        "com.parallels.desktop.console", "com.parallels.vm", "com.vmware.fusion", "com.utmapp.utm", "org.virtualbox.app.virtualboxvm"
    ]

    static func contains(_ bundleID: String?) -> Bool { bundleID.map { bundleIDs.contains($0.lowercased()) } ?? false }
}

/// 前台应用的来源：读一次当前值，之后只靠系统通知更新，不轮询，也不需要权限。
@MainActor
struct FrontmostAppSource {
    var center = NSWorkspace.shared.notificationCenter
    var current: @MainActor () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

    /// 返回值释放时自动移除观察者。固定在主队列处理，通知从哪个线程发出都安全。
    func observe(_ onChange: @escaping @MainActor (String?) -> Void) -> AnyCancellable {
        let (center, current) = (center, current)
        let token = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            MainActor.assumeIsolated { onChange(bundleID ?? current()) }
        }
        return AnyCancellable { center.removeObserver(token) }
    }
}

// MARK: - 配置

@MainActor
final class AppShortcutManager: ObservableObject {
    static let defaultsKey = "appShortcuts.v1"
    static let yieldDefaultsKey = "appShortcuts.yieldInRemoteDesktop"

    @Published private(set) var shortcuts: [AppShortcut]
    @Published private(set) var issues: [UUID: String] = [:]
    /// 启动时注册失败、当前不生效的快捷键，可在设置中重试。
    @Published private(set) var unregistered: Set<UUID> = []
    private let defaults: UserDefaults
    private let hotKeys: AppHotKeys
    private let switcher: AppSwitcher
    /// 远程桌面或虚拟机在前台时让出快捷键，默认开启。
    @Published private(set) var yieldInRemoteDesktop: Bool
    private var frontmostBundleID: String?
    private var frontmostObserver: AnyCancellable?
    private var isRecordingShortcut = false
    /// 只由 `start()` / `stop()` 改写；此外的时间里保存、前台切换都不注册。
    private var isActive = false
    /// 挂起与否只由这几个条件算出，不单独存状态，各原因互不覆盖。
    private var shouldSuspendHotKeys: Bool {
        isRecordingShortcut || (yieldInRemoteDesktop && RemoteDesktopApps.contains(frontmostBundleID))
    }
    private(set) lazy var recorder = ShortcutRecorder(manager: self)

    /// 只读取配置；`start()` 之前不注册任何快捷键。
    init(
        defaults: UserDefaults = .standard, hotKeys: AppHotKeys? = nil, switcher: AppSwitcher? = nil,
        frontmost: FrontmostAppSource? = nil
    ) {
        let frontmost = frontmost ?? FrontmostAppSource()
        self.defaults = defaults
        self.hotKeys = hotKeys ?? AppHotKeys()
        self.switcher = switcher ?? AppSwitcher()
        yieldInRemoteDesktop = defaults.object(forKey: Self.yieldDefaultsKey) as? Bool ?? true
        frontmostBundleID = frontmost.current()
        shortcuts = []
        if let data = defaults.data(forKey: Self.defaultsKey) {
            do { shortcuts = try JSONDecoder().decode([AppShortcut].self, from: data).filter(\.isValid) }
            catch { Self.log("load", String(describing: error)) }
        }
        self.hotKeys.onPress = { [weak self] in self?.trigger($0) }
        frontmostObserver = frontmost.observe { [weak self] bundleID in
            self?.updateConditions { $0.frontmostBundleID = bundleID }
        }
    }

    func start() {
        isActive = true
        syncHotKeys()
    }

    func stop() {
        isActive = false
        isRecordingShortcut = false
        syncHotKeys()
    }

    /// 已注册的组合会被系统截走，录制窗口收不到，还会误切换应用；录制期间全部注销。
    func suspendHotKeys() { updateConditions { $0.isRecordingShortcut = true } }

    /// 只撤销录制这一个原因；远程桌面仍在前台时继续挂起。
    func resumeHotKeys() { updateConditions { $0.isRecordingShortcut = false } }

    func setYieldInRemoteDesktop(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.yieldDefaultsKey)
        updateConditions { $0.yieldInRemoteDesktop = enabled }
    }

    /// 结果没变时不重复注册，否则每次切换应用都会重试被占用的组合。
    private func updateConditions(_ change: (AppShortcutManager) -> Void) {
        let wasSuspended = shouldSuspendHotKeys
        change(self)
        if shouldSuspendHotKeys != wasSuspended { syncHotKeys() }
    }

    private func syncHotKeys() {
        guard isActive, !shouldSuspendHotKeys else { return hotKeys.removeAll() }
        for shortcut in shortcuts {
            guard let failure = register(shortcut) else {
                if unregistered.remove(shortcut.id) != nil { issues[shortcut.id] = nil }
                continue
            }
            issues[shortcut.id] = failure
            unregistered.insert(shortcut.id)
            Self.log("register", failure)
        }
    }

    func problem(with candidate: AppShortcut) -> String? {
        guard candidate.isValid else { return candidate.hasPrimaryModifier ? AppShortcut.keyHint : AppShortcut.modifierHint }
        return shortcuts.first { $0.id != candidate.id && $0.combo == candidate.combo }
            .map { "\(candidate.label) 已用于「\($0.displayName)」" }
    }

    /// 按 `id` 新增或替换。失败时返回原因，已有配置和快捷键保持不变。未启动或挂起期间只保存，之后再注册。
    func save(_ candidate: AppShortcut) -> String? {
        if let problem = problem(with: candidate) { return problem }
        if isActive, !shouldSuspendHotKeys, let failure = register(candidate) { return failure }
        if let index = shortcuts.firstIndex(where: { $0.id == candidate.id }) {
            shortcuts[index] = candidate
        } else {
            shortcuts.append(candidate)
        }
        issues[candidate.id] = nil
        unregistered.remove(candidate.id)
        persist()
        return nil
    }

    func retry(_ shortcut: AppShortcut) {
        if let failure = save(shortcut) { issues[shortcut.id] = failure }
    }

    func delete(_ id: UUID) {
        hotKeys.remove(id)
        shortcuts.removeAll { $0.id == id }
        issues[id] = nil
        unregistered.remove(id)
        persist()
    }

    private func register(_ shortcut: AppShortcut) -> String? {
        switch hotKeys.set(shortcut.combo, for: shortcut.id) {
        case noErr: nil
        case OSStatus(eventHotKeyExistsErr): "\(shortcut.label) 已被其他应用占用，请换一个组合"
        case let status: "\(shortcut.label) 注册失败（OSStatus \(status)）"
        }
    }

    private func trigger(_ id: UUID) {
        guard let shortcut = shortcuts.first(where: { $0.id == id }) else { return }
        switcher.toggle(shortcut) { [weak self] error in
            guard let self, self.shortcuts.contains(where: { $0.id == id }) else { return }
            if self.issues[id] != error { self.issues[id] = error }
            if let error { Self.log("switch", error) }
        }
    }

    private func persist() {
        defaults.set(shortcuts.isEmpty ? nil : try? JSONEncoder().encode(shortcuts), forKey: Self.defaultsKey)
    }

    private static func log(_ operation: String, _ error: String) {
        NSLog("module=NanoParrot component=app_shortcuts operation=%@ status=failed error=%@", operation, error)
    }
}
