import AppKit
import SwiftUI

struct AppChoice: Hashable, Identifiable, Sendable {
    let bundleID: String
    let path: String
    var name: String
    var id: String { path }

    /// 正在运行的普通应用，加上系统与用户应用目录（含一层子目录，如「实用工具」）中的应用。
    static func installed(running: [URL]) -> [AppChoice] {
        let fm = FileManager.default
        func contents(_ url: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
        }
        let top = ["/Applications", "/System/Applications"].flatMap { contents(URL(fileURLWithPath: $0)) }
        let nested = top.filter { $0.pathExtension != "app" && $0.hasDirectoryPath }.flatMap(contents)
        var byPath: [String: AppChoice] = [:]
        for url in running + top + nested where url.pathExtension == "app" {
            let path = url.resolvingSymlinksInPath().path
            guard byPath[path] == nil, let bundleID = Bundle(url: url)?.bundleIdentifier,
                  bundleID != Bundle.main.bundleIdentifier else { continue }
            let name = fm.displayName(atPath: path)
            byPath[path] = AppChoice(bundleID: bundleID, path: path, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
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
}

/// 折叠入口，与「登录时启动」同行，收起时不增加设置区高度。
struct AppShortcutDisclosure: View {
    @ObservedObject var manager: AppShortcutManager

    var body: some View {
        Button { manager.isExpanded.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: manager.isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 9)
                Text("应用快捷键").lineLimit(1).fixedSize()
            }
            .foregroundStyle((manager.issues.isEmpty ? Palette.secondaryText : Palette.orangeText).color)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(manager.isExpanded ? "已展开" : "已收起")
    }
}

struct AppShortcutSettingsSection: View {
    @ObservedObject var manager: AppShortcutManager
    @State private var apps: [AppChoice] = []
    @State private var selectedPath = ""
    @State private var modifiers: Set<ShortcutModifier> = [.control, .option]
    @State private var keyCode = AppShortcut.keys[0].code
    @State private var saveError = ""

    var body: some View {
        if manager.isExpanded {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(manager.shortcuts) { shortcutRow($0) }
                editor
            }
            .task {
                let running = NSWorkspace.shared.runningApplications
                    .filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
                apps = await Task.detached { AppChoice.installed(running: running) }.value
            }
        }
    }

    /// 同一应用再次保存即改键，沿用原记录。
    private var draft: AppShortcut? {
        guard let app = apps.first(where: { $0.path == selectedPath }) else { return nil }
        return AppShortcut(
            id: manager.shortcuts.first { $0.bundleID == app.bundleID }?.id ?? UUID(),
            bundleID: app.bundleID, displayName: app.name, appURLPath: app.path, keyCode: keyCode,
            modifiers: ShortcutModifier.allCases.filter(modifiers.contains)
        )
    }

    private var editor: some View {
        let draft = draft
        // 未选应用时也校验组合键本身。
        let problem = manager.problem(with: draft ?? AppShortcut(
            bundleID: "", displayName: "", keyCode: keyCode, modifiers: Array(modifiers)
        ))
        let replaces = draft.map { draft in manager.shortcuts.contains { $0.id == draft.id } } ?? false
        let message = problem ?? saveError
        return VStack(alignment: .leading, spacing: 5) {
            Picker("应用", selection: $selectedPath) {
                Text(apps.isEmpty ? "正在读取应用…" : "选择应用").tag("")
                ForEach(apps) { Text($0.name).tag($0.path) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 5) {
                ForEach(ShortcutModifier.allCases, id: \.self, content: modifierChip)
                Picker("主键", selection: $keyCode) {
                    ForEach(AppShortcut.keys, id: \.code) { Text($0.label).tag($0.code) }
                }
                .labelsHidden()
                .frame(width: 62)
                Spacer(minLength: 4)
                InlineActionChip(title: replaces ? "更新" : "添加", enabled: draft != nil && problem == nil, prominent: draft != nil && problem == nil) {
                    guard let draft else { return }
                    saveError = manager.save(draft) ?? ""
                    if saveError.isEmpty { selectedPath = "" }
                }
            }
            if !message.isEmpty { issueText(message) }
        }
        .onChange(of: keyCode) { saveError = "" }
        .onChange(of: modifiers) { saveError = "" }
    }

    private func modifierChip(_ modifier: ShortcutModifier) -> some View {
        let selected = modifiers.contains(modifier)
        return Button { modifiers.formSymmetricDifference([modifier]) } label: {
            Text(modifier.symbol)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                .frame(width: 30, height: 20)
                .segmentSurface(selected: selected, cornerRadius: 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(modifier.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shortcutRow(_ shortcut: AppShortcut) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: shortcut.appURLPath ?? ""))
                    .resizable()
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Text(shortcut.displayName).font(.caption).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(shortcut.label).font(.caption).foregroundStyle(Palette.secondaryText.color)
                if manager.issues[shortcut.id] != nil {
                    Button("重试") { manager.retry(shortcut) }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.blueText.color)
                }
                Button("删除") { manager.delete(shortcut.id) }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.redText.color)
            }
            .frame(height: 17)
            if let issue = manager.issues[shortcut.id] { issueText(issue) }
        }
    }

    private func issueText(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(Palette.orangeText.color).fixedSize(horizontal: false, vertical: true)
    }
}
