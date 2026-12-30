import AppKit
import SwiftUI
import NanoParrotCore

enum SettingsTab: CaseIterable {
    case sites, shortcuts

    var title: String { self == .sites ? "站点与代理" : "应用快捷键" }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    @Published var tab = SettingsTab.sites
}

/// 只持有一个窗口，重复打开时前置并切页。内容随关闭释放、打开时重建，未保存的草稿不会留到下次。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let contentSize = NSSize(width: 540, height: 480)
    private static let heightRange: ClosedRange<CGFloat> = 320...1200

    let window: NSWindow
    let navigation = SettingsNavigation()
    private let model: Monitor
    private let shortcuts: AppShortcutManager
    private let activate: () -> Void

    /// `activate` 在窗口前置之前调用，负责收起弹窗并激活应用。
    init(model: Monitor, shortcuts: AppShortcutManager, activate: @escaping () -> Void) {
        self.model = model
        self.shortcuts = shortcuts
        self.activate = activate
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true
        )
        super.init()
        window.contentView = NSView(frame: NSRect(origin: .zero, size: Self.contentSize))
        window.title = "NanoParrot 设置"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: Self.contentSize.width, height: Self.heightRange.lowerBound)
        window.contentMaxSize = NSSize(width: Self.contentSize.width, height: Self.heightRange.upperBound)
        window.delegate = self
        window.center()
        // 辅助功能可在窗口未激活时触发录制；此时收不到按键，也等不到失焦，先前置窗口。
        shortcuts.recorder.onBegin = { [weak window] in
            guard let window, !window.isKeyWindow else { return }
            activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func show(_ tab: SettingsTab) {
        navigation.tab = tab
        if !window.isVisible {
            let content = NSHostingView(rootView: SettingsWindowView(model: model, shortcuts: shortcuts, navigation: navigation))
            content.sizingOptions = []
            // 宿主视图直接当 contentView 会在布局稳定后清掉窗口的尺寸限制，只能作为子视图挂在固定容器里。
            if let root = window.contentView {
                content.frame = root.bounds
                content.autoresizingMask = [.width, .height]
                root.addSubview(content)
            }
        }
        activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidResignKey(_ notification: Notification) { shortcuts.recorder.cancel() }

    func windowWillClose(_ notification: Notification) {
        shortcuts.recorder.cancel()
        window.contentView?.subviews.forEach { $0.removeFromSuperview() }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        var content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize))
        content.size.width = Self.contentSize.width
        content.size.height = min(max(content.height, Self.heightRange.lowerBound), Self.heightRange.upperBound)
        return sender.frameRect(forContentRect: content).size
    }
}

/// 菜单栏应用默认没有主菜单，输入框的编辑快捷键与 `⌘W` 都靠菜单项的键位分发；菜单本身不显示。
enum SettingsMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        // 首个子菜单固定被系统当作应用菜单。
        add("NanoParrot", to: main, [])
        add("编辑", to: main, [
            ("撤销", Selector(("undo:")), "z"), ("重做", Selector(("redo:")), "Z"),
            ("剪切", #selector(NSText.cut(_:)), "x"), ("拷贝", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")
        ])
        add("窗口", to: main, [("关闭", #selector(NSWindow.performClose(_:)), "w")])
        return main
    }

    private static func add(_ title: String, to main: NSMenu, _ items: [(String, Selector, String)]) {
        let menu = NSMenu(title: title)
        for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
        main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
    }
}

struct SettingsWindowView: View {
    let model: Monitor
    let shortcuts: AppShortcutManager
    @ObservedObject var navigation: SettingsNavigation
    var initialEditorMode: SiteEditorMode?

    var body: some View {
        VStack(spacing: 0) {
            SegmentedChoice(label: "设置页", options: SettingsTab.allCases, title: \.title, selection: $navigation.tab)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            Divider()
            // 两页同时保留，切换时不丢未保存的输入。
            ZStack {
                page(.sites) { SiteSettingsSection(model: model, initialEditorMode: initialEditorMode) }
                page(.shortcuts) { AppShortcutSettingsSection(manager: shortcuts).padding(12).cardSurface() }
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .frame(width: SettingsWindowController.contentSize.width)
        .background { PopoverBackdrop() }
        .onChange(of: navigation.tab) { shortcuts.recorder.cancel() }
    }

    private func page<Content: View>(_ tab: SettingsTab, @ViewBuilder content: () -> Content) -> some View {
        let selected = navigation.tab == tab
        return ScrollView(.vertical) { content().padding(16) }
            .opacity(selected ? 1 : 0)
            .zIndex(selected ? 1 : 0)
            .disabled(!selected)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
    }
}

enum SiteEditorMode: Equatable {
    case adding
    case editing(String)
}

private struct SiteSettingsSection: View {
    @ObservedObject var model: Monitor
    @State private var mode: ProxyChoice
    @State private var host: String
    @State private var port: String
    @State private var editorMode: SiteEditorMode?
    @State private var draftName = ""
    @State private var draftURL = ""
    @State private var draftPolicy = ProbeRoutePolicy.proxy
    @State private var siteError = ""

    init(model: Monitor, initialEditorMode: SiteEditorMode? = nil) {
        self.model = model
        let prefs = model.defaults
        _mode = State(initialValue: ProxyChoice(rawValue: prefs.string(forKey: "proxyMode") ?? "") ?? .systemAuto)
        _host = State(initialValue: prefs.string(forKey: "proxyHost") ?? "")
        let rawPort = prefs.string(forKey: "proxyPort") ?? ""
        _port = State(initialValue: rawPort == "0" ? "" : rawPort)
        _editorMode = State(initialValue: initialEditorMode)
        if case .editing(let id) = initialEditorMode,
           let target = model.sites.first(where: { $0.id == id }) {
            _draftName = State(initialValue: target.name)
            _draftURL = State(initialValue: target.url)
            _draftPolicy = State(initialValue: target.routePolicy)
        } else if initialEditorMode == .adding {
            _draftURL = State(initialValue: "https://")
        }
    }

    private var validProxy: Bool {
        NetworkProber.validProxySettings(manual: mode == .manual, host: host, port: port)
    }

    var body: some View {
        VStack(spacing: 12) {
            probeSitesSection.padding(12).cardSurface()
            proxySection.padding(12).cardSurface()
        }
        .onAppear(perform: consumeAddSiteRequest)
        .onChange(of: model.addSiteRequest) { consumeAddSiteRequest() }
    }

    private var proxySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsRow("系统代理") {
                SegmentedChoice(label: "系统代理", options: ProxyChoice.allCases, title: \.rawValue, selection: $mode)
            }
            if mode == .manual {
                SettingsRow("代理地址") {
                    BoxedField(prompt: "HTTP 代理主机", text: $host)
                    BoxedField(prompt: "端口", text: $port).frame(width: 70)
                }
            }
            HStack {
                if !validProxy { SettingsNotice("请检查代理主机和端口") }
                Spacer()
                Button("应用探测设置", action: applyProxy).disabled(!validProxy)
            }
        }
    }

    private func applyProxy() {
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefs = model.defaults
        prefs.set(mode.rawValue, forKey: "proxyMode")
        if mode == .manual {
            prefs.set(host, forKey: "proxyHost")
            prefs.set(Int(port), forKey: "proxyPort")
        }
        model.refresh(manual: true)
    }

    private var probeSitesSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            SettingsRow("内网") {
                Text("自动网关" + (model.gatewayReading.address.map { " · \($0)" } ?? ""))
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                Spacer(minLength: 4)
                InlineActionChip(title: "恢复默认站点", enabled: true, action: restoreDefaultSites)
            }
            .frame(height: settingsControlHeight)

            if ProbeSiteStore.hasUnreadableSites(defaults: model.defaults) {
                SettingsNotice("站点配置无法读取，暂用默认站点。原配置仍保留，修改站点或点「恢复默认站点」后会被替换。")
            }

            ForEach([Layer.direct, .proxy], id: \.self) { siteGroup($0) }

            if editorMode != nil {
                siteEditorForm
            } else if !siteError.isEmpty {
                SettingsNotice(siteError)
            }
        }
    }

    @ViewBuilder
    private func siteGroup(_ layer: Layer) -> some View {
        if let policy = layer.routePolicy {
            let sites = model.sites.filter { $0.routePolicy == policy }
            SettingsRow(layer.label) {
                InlineActionChip(
                    title: "+ 新增站点", enabled: ProbeSiteStore.canAddSite(to: policy, in: model.sites)
                ) { beginAddSite(policy) }
                Spacer(minLength: 4)
                Text("\(sites.count)/\(ProbeSiteStore.maxSitesPerLayer)")
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText.color)
            }
            .frame(height: 20)
            ForEach(sites) { siteRow($0) }
        }
    }

    private func consumeAddSiteRequest() {
        guard let policy = model.addSiteRequest else { return }
        model.addSiteRequest = nil
        beginAddSite(policy)
    }

    private func siteRow(_ site: ProbeSite) -> some View {
        let enabledCount = model.sites.filter(\.isEnabled).count
        let canDelete = model.sites.count > 1 && !(site.isEnabled && enabledCount <= 1)
        return HStack(spacing: 5) {
            Button {
                toggleSiteEnabled(site)
            } label: {
                Image(systemName: site.isEnabled ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle((site.isEnabled ? Palette.blueText : Palette.secondaryText).color)
                    .frame(width: 14, height: 17)
            }
            .buttonStyle(.plain)
            .help(site.isEnabled ? "点击停用站点" : "点击启用站点")
            .accessibilityLabel("\(site.name) 启用状态")

            Text(site.name)
                .font(.caption)
                .fontWeight(.medium)
                .foregroundStyle(site.isEnabled ? Color.primary : Palette.secondaryText.color)
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)

            Text(site.url)
                .font(.caption)
                .foregroundStyle(Palette.secondaryText.color)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(site.url)

            Button("编辑") { beginEditSite(site) }
                .buttonStyle(.plain).font(.caption).foregroundStyle(Palette.blueText.color)
            Button("删除") { deleteSite(site) }
                .buttonStyle(.plain).font(.caption)
                .foregroundStyle((canDelete ? Palette.redText : Palette.secondaryText).color)
        }
        .frame(height: 17)
    }

    private var siteEditorForm: some View {
        VStack(alignment: .leading, spacing: 5) {
            SettingsRow("站点名称") { BoxedField(prompt: "1–12 个字符", text: $draftName) }
            SettingsRow("探测地址") { BoxedField(prompt: "https://example.com", text: $draftURL) }
            SettingsRow("探测通道") {
                SegmentedChoice(label: "探测通道", options: ProbeRoutePolicy.allCases, title: \.formLabel, selection: $draftPolicy)
            }
            if !siteError.isEmpty { SettingsNotice(siteError) }
            HStack(spacing: 6) {
                Spacer()
                InlineActionChip(title: "取消", enabled: true) { editorMode = nil; siteError = "" }
                InlineActionChip(title: "保存", enabled: true, prominent: true, action: saveSiteForm)
            }
        }
        .padding(.top, 2)
    }

    private func beginAddSite(_ policy: ProbeRoutePolicy) {
        draftName = ""
        draftURL = "https://"
        draftPolicy = policy
        siteError = ""
        editorMode = .adding
    }

    private func beginEditSite(_ site: ProbeSite) {
        draftName = site.name
        draftURL = site.url
        draftPolicy = site.routePolicy
        siteError = ""
        editorMode = .editing(site.id)
    }

    private func toggleSiteEnabled(_ site: ProbeSite) {
        switch ProbeSiteStore.setSiteEnabled(id: site.id, isEnabled: !site.isEnabled, defaults: model.defaults) {
        case .success(let updated):
            siteError = ""
            model.applyUpdatedSites(updated)
        case .failure(let err):
            siteError = err.localizedDescription
        }
    }

    private func deleteSite(_ site: ProbeSite) {
        switch ProbeSiteStore.deleteSite(id: site.id, defaults: model.defaults) {
        case .success(let updated):
            if editorMode == .editing(site.id) {
                editorMode = nil
            }
            siteError = ""
            model.applyUpdatedSites(updated)
        case .failure(let err):
            siteError = err.localizedDescription
        }
    }

    private func restoreDefaultSites() {
        let restored = ProbeSiteStore.resetToDefaults(defaults: model.defaults)
        editorMode = nil
        siteError = ""
        model.applyUpdatedSites(restored)
    }

    private func saveSiteForm() {
        guard let currentMode = editorMode else { return }
        let result: Result<[ProbeSite], ProbeSiteValidationError>
        switch currentMode {
        case .adding:
            result = ProbeSiteStore.addSite(
                name: draftName,
                url: draftURL,
                routePolicy: draftPolicy,
                isEnabled: true,
                defaults: model.defaults
            )
        case .editing(let id):
            result = ProbeSiteStore.updateSite(
                id: id,
                name: draftName,
                url: draftURL,
                routePolicy: draftPolicy,
                defaults: model.defaults
            )
        }
        switch result {
        case .success(let updated):
            editorMode = nil
            siteError = ""
            model.applyUpdatedSites(updated)
        case .failure(let err):
            siteError = err.localizedDescription
        }
    }
}
