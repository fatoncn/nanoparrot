import AppKit
import SwiftUI

struct AppChoice: Hashable, Identifiable, Sendable {
    let bundleID: String
    let path: String
    var name: String
    /// `.app` 包的文件名，通常是英文名。
    var bundleFileName = ""
    /// `CFBundleName` 与 `CFBundleDisplayName`，未经本地化。
    var infoNames: [String] = []
    var id: String { path }

    static let defaultDirectories = [
        URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    ]

    /// 正在运行的普通应用，加上系统与用户应用目录（含一层子目录，如「实用工具」）中的应用。
    static func installed(running: [URL], directories: [URL] = defaultDirectories) -> [AppChoice] {
        let fm = FileManager.default
        func contents(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        }
        let top = directories.flatMap(contents)
        let nested = top.filter { $0.pathExtension != "app" && $0.hasDirectoryPath }.flatMap(contents)
        var byPath: [String: AppChoice] = [:]
        for url in running + top + nested where url.pathExtension == "app" {
            let resolved = url.resolvingSymlinksInPath()
            let path = resolved.path
            guard byPath[path] == nil else { continue }
            let info = url.appInfo
            guard let bundleID = info["CFBundleIdentifier"] as? String, bundleID != Bundle.main.bundleIdentifier else { continue }
            let name = fm.displayName(atPath: path)
            byPath[path] = AppChoice(
                bundleID: bundleID, path: path, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name,
                bundleFileName: resolved.deletingPathExtension().lastPathComponent,
                infoNames: ["CFBundleName", "CFBundleDisplayName"].compactMap { info[$0] as? String }
            )
        }
        // 同名应用附上所在目录，便于区分多个副本。
        let names = Dictionary(grouping: byPath.values, by: \.name)
        return byPath.values.map { app in
            guard names[app.name, default: []].count > 1 else { return app }
            var copy = app
            copy.name += "（\(URL(fileURLWithPath: app.path).deletingLastPathComponent().path)）"
            return copy
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || ([name, bundleFileName, bundleID] + infoNames).contains { $0.localizedStandardContains(query) }
    }
}

/// 列表中的一行：已绑定的应用带快捷键记录，未绑定的没有。
struct ShortcutRow: Identifiable {
    let app: AppChoice
    var shortcut: AppShortcut?
    var id: String { shortcut?.id.uuidString ?? app.path }
    var name: String { shortcut?.displayName ?? app.name }

    /// 已绑定的在前；应用已卸载时仍保留记录，可按保存的名称搜索。
    static func rows(shortcuts: [AppShortcut], apps: [AppChoice], query: String = "") -> (bound: [ShortcutRow], unbound: [ShortcutRow]) {
        let bound = shortcuts.map { shortcut in
            var choice = target(of: shortcut, in: apps)
            choice.infoNames.append(shortcut.displayName)
            return ShortcutRow(app: choice, shortcut: shortcut)
        }
        // 只排除已被占用的那一份，同一应用的其他副本仍可改选。
        let used = Set(bound.map(\.app.path))
        let unbound = apps.filter { !used.contains($0.path) }.map { ShortcutRow(app: $0) }
        return (bound.filter { $0.app.matches(query) }, unbound.filter { $0.app.matches(query) })
    }

    /// 与 `AppSwitcher.resolve` 口径一致：所选路径须核对身份，失效时只接受唯一副本；都不成立时不带路径，以免显示别的应用的图标。
    private static func target(of shortcut: AppShortcut, in apps: [AppChoice]) -> AppChoice {
        let candidates = apps.filter { $0.bundleID == shortcut.bundleID }
        if let exact = candidates.first(where: { $0.path == shortcut.appURLPath }) { return exact }
        let saved = shortcut.appURLPath.flatMap { URL(fileURLWithPath: $0).appBundleID == shortcut.bundleID ? $0 : nil }
        if saved == nil, candidates.count == 1 { return candidates[0] }
        return AppChoice(bundleID: shortcut.bundleID, path: saved ?? "", name: shortcut.displayName)
    }
}

struct AppShortcutSettingsSection: View {
    @ObservedObject private var manager: AppShortcutManager
    @ObservedObject private var recorder: ShortcutRecorder
    @State private var apps: [AppChoice]?
    @State private var query: String
    @FocusState private var searching: Bool

    /// `apps` 与 `query` 仅供测试和预览注入；默认扫描本机应用。
    init(manager: AppShortcutManager, apps: [AppChoice]? = nil, query: String = "") {
        self.manager = manager
        recorder = manager.recorder
        _apps = State(initialValue: apps)
        _query = State(initialValue: query)
    }

    var body: some View {
        let isFiltering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let rows = ShortcutRow.rows(shortcuts: manager.shortcuts, apps: apps ?? [], query: query)
        return VStack(alignment: .leading, spacing: 8) {
            yieldToggle
            BoxedField(prompt: "搜索应用（支持中英文名称或 Bundle ID）…", text: $query, clearable: true)
                .focused($searching)
            if isFiltering {
                list(rows.bound + rows.unbound, empty: "未找到匹配的应用")
            } else {
                if !rows.bound.isEmpty {
                    VStack(alignment: .leading, spacing: 6) { ForEach(rows.bound, content: rowView) }
                    Divider()
                }
                list(rows.unbound, empty: "没有可添加的应用")
            }
        }
        .task {
            guard apps == nil else { return }
            let running = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
            apps = await Task.detached { AppChoice.installed(running: running) }.value
        }
        .onChange(of: searching) { if searching { recorder.cancel() } }
        .onChange(of: query) { recorder.cancel() }
        .onDisappear { recorder.cancel() }
    }

    private var yieldToggle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle("屏幕共享与远程桌面前台时自动暂停快捷键", isOn: Binding(
                get: { manager.yieldInRemoteDesktop }, set: manager.setYieldInRemoteDesktop
            ))
            Text("切到屏幕共享、远程桌面或虚拟机窗口时把快捷键让给远端系统，切回其他应用自动恢复")
                .font(.caption).foregroundStyle(Palette.secondaryText.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func list(_ rows: [ShortcutRow], empty: String) -> some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 6) {
                if rows.isEmpty {
                    Text(apps == nil ? "正在读取应用…" : empty)
                        .font(.caption).foregroundStyle(Palette.secondaryText.color)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                }
                ForEach(rows, content: rowView)
            }
        }
        .frame(height: 220)
    }

    private func rowView(_ row: ShortcutRow) -> some View {
        let notice = recorder.notice.flatMap { $0.target == row.id ? $0.text : nil }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: row.app.path))
                    .resizable()
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(row.name).font(.caption).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                recordChip(row)
                if let shortcut = row.shortcut { actions(shortcut) }
            }
            .frame(height: 20)
            if let text = notice ?? row.shortcut.flatMap({ manager.issues[$0.id] }) { SettingsNotice(text) }
        }
    }

    private func recordChip(_ row: ShortcutRow) -> some View {
        let recording = recorder.target == row.id
        let pressed = recorder.preview.map(\.symbol).joined()
        let title = recording ? (pressed.isEmpty ? "请按下快捷键…" : pressed + "…") : row.shortcut?.label ?? "点击录入快捷键"
        return InlineActionChip(title: title, enabled: true, prominent: recording) {
            // 先让搜索框失焦，之后再点它才能识别为退出录制。
            searching = false
            recorder.toggle(row)
        }
        .accessibilityLabel("\(row.name) 快捷键")
        .accessibilityValue(title)
    }

    @ViewBuilder
    private func actions(_ shortcut: AppShortcut) -> some View {
        if manager.unregistered.contains(shortcut.id) {
            Button("重试") {
                recorder.reset()
                manager.retry(shortcut)
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.blueText.color)
        }
        Button("删除") {
            recorder.reset()
            manager.delete(shortcut.id)
        }
        .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.redText.color)
    }
}
