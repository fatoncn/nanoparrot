import AppKit
import Carbon.HIToolbox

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

    /// 物理 ANSI 键位，按 A–Z、0–9 排列。
    static let keys: [(label: String, code: UInt32)] = zip(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
        [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
         29, 18, 19, 20, 21, 23, 22, 26, 28, 25]
    ).map { (String($0), $1) }

    var combo: KeyCombo {
        KeyCombo(keyCode: keyCode, carbonModifiers: modifiers.reduce(0) { $0 | $1.carbonFlag })
    }
    var label: String {
        ShortcutModifier.allCases.filter(modifiers.contains).map(\.symbol).joined()
            + (Self.keys.first { $0.code == keyCode }?.label ?? "?")
    }
    var isValid: Bool {
        modifiers.contains { $0 != .shift } && Self.keys.contains { $0.code == keyCode }
    }
}

// MARK: - 切换

@MainActor
protocol RunningAppControlling {
    var processIdentifier: pid_t { get }
    var bundleIdentifier: String? { get }
    var isHidden: Bool { get }
    @discardableResult func hide() -> Bool
    @discardableResult func unhide() -> Bool
}

extension NSRunningApplication: RunningAppControlling {}

@MainActor
protocol WorkspaceControlling {
    var frontmostApp: RunningAppControlling? { get }
    func runningApp(bundleID: String) -> RunningAppControlling?
    func bundleID(at url: URL) -> String?
    func installedURLs(bundleID: String) -> [URL]
    func open(_ url: URL, completion: @escaping @MainActor (Error?) -> Void)
}

struct SystemWorkspace: WorkspaceControlling {
    var frontmostApp: RunningAppControlling? { NSWorkspace.shared.frontmostApplication }
    func runningApp(bundleID: String) -> RunningAppControlling? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }
    /// `Bundle` 会缓存已删除的应用，须先确认路径仍存在。
    func bundleID(at url: URL) -> String? {
        FileManager.default.fileExists(atPath: url.path) ? Bundle(url: url)?.bundleIdentifier : nil
    }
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
}

@MainActor
protocol WindowVisibilityChecking {
    func hasOnScreenStandardWindow(pid: pid_t) -> Bool
}

struct OnScreenWindowChecker: WindowVisibilityChecking {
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

struct AppSwitchError: LocalizedError, Equatable {
    let errorDescription: String?
    static let notFound = AppSwitchError(errorDescription: "找不到该应用，请重新选择")
    static let ambiguous = AppSwitchError(errorDescription: "找到多个同名副本，请重新选择")
}

@MainActor
final class AppSwitcher {
    private let workspace: WorkspaceControlling
    private let windows: WindowVisibilityChecking
    private var opening: Set<String> = []

    init(workspace: WorkspaceControlling? = nil, windows: WindowVisibilityChecking? = nil) {
        self.workspace = workspace ?? SystemWorkspace()
        self.windows = windows ?? OnScreenWindowChecker()
    }

    /// 只有「在最前且当前屏幕确有可见窗口」才隐藏。窗口全部最小化或在别的桌面时，系统仍可能把目标报告为最前，此时应当打开。
    func toggle(_ shortcut: AppShortcut, completion: @escaping @MainActor (Error?) -> Void) {
        let bundleID = shortcut.bundleID
        let frontmost = workspace.frontmostApp.flatMap { $0.bundleIdentifier == bundleID ? $0 : nil }
        if let frontmost, !frontmost.isHidden, windows.hasOnScreenStandardWindow(pid: frontmost.processIdentifier) {
            frontmost.hide()
            return completion(nil)
        }
        guard !opening.contains(bundleID) else { return }
        switch resolve(shortcut) {
        case .failure(let error):
            completion(error)
        case .success(let url):
            opening.insert(bundleID)
            if let running = frontmost ?? workspace.runningApp(bundleID: bundleID), running.isHidden { running.unhide() }
            workspace.open(url) { [weak self] error in
                self?.opening.remove(bundleID)
                completion(error)
            }
        }
    }

    func resolve(_ shortcut: AppShortcut) -> Result<URL, AppSwitchError> {
        if let path = shortcut.appURLPath {
            let url = URL(fileURLWithPath: path)
            if workspace.bundleID(at: url) == shortcut.bundleID { return .success(url) }
        }
        let candidates = workspace.installedURLs(bundleID: shortcut.bundleID)
        guard let only = candidates.first else { return .failure(.notFound) }
        return candidates.count == 1 ? .success(only) : .failure(.ambiguous)
    }
}

// MARK: - 配置

@MainActor
final class AppShortcutManager: ObservableObject {
    static let defaultsKey = "appShortcuts.v1"

    @Published private(set) var shortcuts: [AppShortcut]
    @Published private(set) var issues: [UUID: String] = [:]
    @Published var isExpanded = false
    private let defaults: UserDefaults
    private let hotKeys: AppHotKeys
    private let switcher: AppSwitcher

    /// 只读取配置；`start()` 之前不注册任何快捷键。
    init(defaults: UserDefaults = .standard, hotKeys: AppHotKeys? = nil, switcher: AppSwitcher? = nil) {
        self.defaults = defaults
        self.hotKeys = hotKeys ?? AppHotKeys()
        self.switcher = switcher ?? AppSwitcher()
        shortcuts = []
        if let data = defaults.data(forKey: Self.defaultsKey) {
            do { shortcuts = try JSONDecoder().decode([AppShortcut].self, from: data).filter(\.isValid) }
            catch { Self.log("load", error) }
        }
        self.hotKeys.onPress = { [weak self] in self?.trigger($0) }
    }

    func start() { shortcuts.forEach { register($0) } }
    func stop() { hotKeys.removeAll() }

    func problem(with candidate: AppShortcut) -> String? {
        guard candidate.isValid else { return "至少选择 ⌃、⌥、⌘ 之一，并搭配字母或数字" }
        return shortcuts.first { $0.id != candidate.id && $0.combo == candidate.combo }
            .map { "\(candidate.label) 已用于「\($0.displayName)」" }
    }

    /// 按 `id` 新增或替换。失败时返回原因，已有配置和快捷键保持不变。
    func save(_ candidate: AppShortcut) -> String? {
        if let problem = problem(with: candidate) { return problem }
        if let failure = hotKeys.set(candidate.combo, for: candidate.id) { return Self.text(failure, candidate) }
        if let index = shortcuts.firstIndex(where: { $0.id == candidate.id }) {
            shortcuts[index] = candidate
        } else {
            shortcuts.append(candidate)
        }
        issues[candidate.id] = nil
        persist()
        return nil
    }

    func delete(_ id: UUID) {
        hotKeys.remove(id)
        shortcuts.removeAll { $0.id == id }
        issues[id] = nil
        persist()
    }

    /// 注册失败或上次打开失败后，清除提示并重新注册；已注册的不受影响。
    func retry(_ shortcut: AppShortcut) { register(shortcut) }

    private func register(_ shortcut: AppShortcut) {
        issues[shortcut.id] = nil
        guard let failure = hotKeys.set(shortcut.combo, for: shortcut.id) else { return }
        issues[shortcut.id] = Self.text(failure, shortcut)
        Self.log("register", failure)
    }

    private func trigger(_ id: UUID) {
        guard let shortcut = shortcuts.first(where: { $0.id == id }) else { return }
        switcher.toggle(shortcut) { [weak self] error in
            guard let self, self.shortcuts.contains(where: { $0.id == id }) else { return }
            let text = error.map { ($0 as? AppSwitchError)?.errorDescription ?? "打开失败：\($0.localizedDescription)" }
            if self.issues[id] != text { self.issues[id] = text }
            if let error { Self.log("open", error) }
        }
    }

    private func persist() {
        if shortcuts.isEmpty { return defaults.removeObject(forKey: Self.defaultsKey) }
        do { defaults.set(try JSONEncoder().encode(shortcuts), forKey: Self.defaultsKey) }
        catch { Self.log("save", error) }
    }

    private static func text(_ failure: HotKeyFailure, _ shortcut: AppShortcut) -> String {
        switch failure {
        case .occupied: "\(shortcut.label) 已被其他应用占用，请换一个组合"
        case .system(let status): "\(shortcut.label) 注册失败（OSStatus \(status)）"
        }
    }

    private static func log(_ operation: String, _ error: Error) {
        NSLog("module=NanoParrot component=app_shortcuts operation=%@ status=failed error=%@", operation, String(describing: error))
    }
}
