import SwiftUI
import Charts
import ServiceManagement
import NanoParrotCore

private func ms(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: value < 10 ? "%.1fms" : "%.0fms", value)
}

struct PopoverView: View {
    static func appVersion(bundle: Bundle = .main) -> String {
        guard bundle.bundleIdentifier == SelfUpdater.expectedBundleIdentifier else {
            return UpdateChecker.fallbackVersion.description
        }
        for key in ["NanoParrotDisplayVersion", "CFBundleShortVersionString"] {
            if let raw = (bundle.object(forInfoDictionaryKey: key) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
        }
        return UpdateChecker.fallbackVersion.description
    }

    static let appVersion: String = appVersion(bundle: .main)

    @ObservedObject var model: Monitor
    @State private var expanded: Bool

    init(model: Monitor, expanded: Bool = false) {
        self.model = model
        _expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(spacing: 12) {
            SystemCard(metrics: model.metrics)
            NetworkSection(model: model)
            Divider()
            HStack {
                Button { expanded.toggle() } label: {
                    Label(expanded ? "收起设置" : "设置", systemImage: "gearshape")
                }
                Spacer()
                Button("退出 NanoParrot") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.secondaryText.color)
            .overlay {
                Text("v\(Self.appVersion)")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 130)
                    .allowsHitTesting(false)
            }
            if expanded { SettingsStrip(model: model) }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(14)
        .frame(width: 358)
        .fixedSize(horizontal: false, vertical: true)
        .background { PopoverBackdrop() }
    }
}

private struct SystemCard: View {
    @ObservedObject var metrics: LiveMetrics
    @AppStorage("expandedMetrics") private var expandedRaw = ""

    private var expandedSet: Set<String> {
        Set(expandedRaw.split(separator: ",").map(String.init))
    }

    private func toggle(_ key: String) {
        var next = expandedSet
        if !next.insert(key).inserted { next.remove(key) }
        withAnimation(.easeInOut(duration: 0.16)) {
            expandedRaw = ["cpu", "memory", "disk"].filter { next.contains($0) }.joined(separator: ",")
        }
    }

    var body: some View {
        let open = expandedSet
        VStack(spacing: 7) {
            metricHeader(
                key: "cpu", title: "CPU", isOpen: open.contains("cpu"),
                ratio: min(1, max(0, metrics.cpu / 100)),
                tint: metrics.cpu < 60 ? .blue : (metrics.cpu < 85 ? .orange : .red),
                value: "\(Int(metrics.cpu.rounded()))%"
            )
            if open.contains("cpu") { cpuDetail }

            metricHeader(
                key: "memory", title: "内存", isOpen: open.contains("memory"),
                ratio: metrics.memoryUsage,
                tint: metrics.memoryPressure >= 4 ? .red : (metrics.memoryPressure >= 2 ? .orange : .blue),
                value: SystemMetrics.formatMemory(used: metrics.memoryUsed, total: metrics.memoryTotal)
            )
            if open.contains("memory") { memoryDetail }

            metricHeader(
                key: "disk", title: "硬盘", isOpen: open.contains("disk"),
                ratio: metrics.diskUsage,
                tint: metrics.diskUsage < 0.8 ? .blue : (metrics.diskUsage < 0.9 ? .orange : .red),
                value: SystemMetrics.formatDisk(used: metrics.diskUsed, total: metrics.diskTotal)
            )
            .help("剩余可用 \(SystemMetrics.formatDiskAvailable(metrics.diskAvailable))")
            if open.contains("disk") { diskDetail }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .cardSurface()
        .onAppear { metrics.setExpandedMetrics(expandedSet) }
        .onChange(of: expandedRaw) { metrics.setExpandedMetrics(expandedSet) }
    }

    private func metricHeader(
        key: String, title: String, isOpen: Bool, ratio: Double, tint: Color, value: String
    ) -> some View {
        Button { toggle(key) } label: {
            HStack(spacing: 6) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Palette.secondaryText.color)
                    .frame(width: 9)
                Text(title).fontWeight(.medium).frame(width: 28, alignment: .leading)
                progressBar(ratio: ratio, tint: tint, height: 6)
                Text(value)
                    .font(.caption)
                    .frame(width: 108, alignment: .trailing)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func progressBar(ratio: Double, tint: Color, height: CGFloat) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.track.color)
                Capsule().fill(tint).frame(width: max(0, min(1, ratio)) * geo.size.width)
            }
        }
        .frame(height: height)
    }

    private var cpuDetail: some View {
        let load = metrics.loadAverage
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("用户 \(Int(metrics.cpuUser.rounded()))% · 系统 \(Int(metrics.cpuSystem.rounded()))% · 空闲 \(Int(metrics.cpuIdle.rounded()))%")
                Spacer(minLength: 4)
                Text(String(format: "负载 %.1f/%.1f/%.1f", load.0, load.1, load.2))
            }
            .foregroundStyle(Palette.secondaryText.color)
            .lineLimit(1)
            .minimumScaleFactor(0.85)

            if !metrics.cpuProcessesReady {
                Text("进程采样中…").foregroundStyle(Palette.secondaryText.color)
            } else if metrics.topCPUProcesses.isEmpty {
                Text("无高占用进程").foregroundStyle(Palette.secondaryText.color)
            } else {
                processRows(metrics.topCPUProcesses)
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 15)
        .padding(.bottom, 2)
    }

    private var memoryDetail: some View {
        let pressureTone = metrics.memoryPressure >= 4 ? Palette.redText :
            (metrics.memoryPressure >= 2 ? Palette.orangeText : Palette.secondaryText)
        return VStack(alignment: .leading, spacing: 4) {
            Text("应用 \(SystemMetrics.formatBytesCompact(metrics.memoryApp)) · 联动 \(SystemMetrics.formatBytesCompact(metrics.memoryWired)) · 压缩 \(SystemMetrics.formatBytesCompact(metrics.memoryCompressed))")
                .foregroundStyle(Palette.secondaryText.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            HStack(spacing: 4) {
                Text("缓存 \(SystemMetrics.formatBytesCompact(metrics.memoryCache)) · 交换 \(SystemMetrics.formatBytesCompact(metrics.swapUsed))")
                    .foregroundStyle(Palette.secondaryText.color)
                Spacer(minLength: 4)
                Text(metrics.memoryPressureSummary).foregroundStyle(pressureTone.color)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            if !metrics.topMemoryProcesses.isEmpty {
                processRows(metrics.topMemoryProcesses)
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 15)
        .padding(.bottom, 2)
    }

    private var diskDetail: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("空闲 \(SystemMetrics.formatDiskCompact(metrics.diskStrictAvailable)) · 可清除 \(SystemMetrics.formatDiskCompact(metrics.diskPurgeable)) · 可用 \(SystemMetrics.formatDiskCompact(metrics.diskAvailable))")
                .foregroundStyle(Palette.secondaryText.color)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            ForEach(metrics.externalVolumes) { vol in
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive").foregroundStyle(Palette.secondaryText.color)
                    Text(vol.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 76, alignment: .leading)
                    progressBar(
                        ratio: vol.usage,
                        tint: vol.usage < 0.8 ? .blue : (vol.usage < 0.9 ? .orange : .red),
                        height: 5
                    )
                    Text(SystemMetrics.formatDisk(used: vol.used, total: vol.total))
                        .frame(width: 98, alignment: .trailing)
                        .lineLimit(1)
                }
                .help("剩余可用 \(SystemMetrics.formatDiskAvailable(vol.available))")
            }
        }
        .font(.system(size: 11))
        .padding(.leading, 15)
        .padding(.bottom, 2)
    }

    private func processRows(_ items: [ProcessUsage]) -> some View {
        ForEach(items) { proc in
            HStack(spacing: 6) {
                Text(proc.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(proc.value)
            }
        }
    }
}

private struct NetworkSection: View {
    @ObservedObject var model: Monitor

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 6) {
                VerdictBadge(readings: model.readings, metrics: model.metrics)
                Spacer(minLength: 0)
                ThroughputLabel(metrics: model.metrics)
                Button { model.refresh(manual: true) } label: {
                    Image(systemName: "arrow.clockwise")
                        .symbolEffect(.pulse, isActive: model.visible && model.busy)
                }
                .disabled(model.busy)
                .buttonStyle(.plain)
                .help("立即刷新")
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)

            HStack(spacing: 6) {
                ForEach(Layer.allCases, id: \.self) { layerTab($0) }
            }

            selectedLayerStrip

            HStack(spacing: 6) {
                ForEach(HistoryWindow.allCases, id: \.self) { win in
                    let selected = model.window == win
                    Button { model.window = win } label: {
                        Text(win.name)
                            .font(.caption)
                            .fontWeight(selected ? .semibold : .regular)
                            .foregroundStyle((selected ? Palette.selectedText : Palette.secondaryText).color)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .segmentSurface(selected: selected, cornerRadius: 7)
                    }
                    .buttonStyle(.plain)
                }
            }

            TrendsChart(model: model)
        }
    }

    private func layerTab(_ item: Layer) -> some View {
        let selected = model.layer == item
        let (statusText, issueSeverity) = tabStatus(for: item)
        let issue: Tone? = switch issueSeverity {
        case .critical: Palette.redText
        case .warning: Palette.orangeText
        case .healthy: nil
        }
        return Button { model.layer = item } label: {
            HStack(spacing: 4) {
                if let issue { Circle().fill(issue.color).frame(width: 6, height: 6) }
                Text(item.label)
                    .fontWeight(selected ? .semibold : .medium)
                    .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle((issue ?? (selected ? Palette.selectedText : Palette.secondaryText)).color)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .segmentSurface(selected: selected, cornerRadius: 8)
        }
        .buttonStyle(.plain)
    }

    private func tabStatus(for item: Layer) -> (String, Severity) {
        guard let reading = model.readings[item] else { return ("…", .healthy) }
        switch reading {
        case .disabled: return ("关", .healthy)
        case .notConfigured: return ("未开", .healthy)
        case .active(_, let m):
            if m.disconnected { return ("断", .critical) }
            let degraded = m.loss >= 20 || (m.avgLatencyMs ?? 0) >= item.warningLimit
            let text = m.avgLatencyMs.map { "\(Int($0.rounded()))ms" } ?? "—"
            return (text, degraded ? .warning : .healthy)
        }
    }

    private var selectedLayerStrip: some View {
        let reading = model.readings[model.layer]
        return HStack(spacing: 6) {
            Text(reading?.target ?? "探测中")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(reading?.target ?? "")
            Spacer(minLength: 0)
            if let m = reading?.measurement {
                Text("±\(ms(m.jitterMs))").foregroundStyle(Palette.secondaryText.color).help("抖动（标准差）")
                Text(String(format: "近1分丢包 %.0f%%", m.loss))
                    .foregroundStyle((m.loss >= 20 ? Palette.redText : (m.loss > 0 ? Palette.orangeText : Palette.secondaryText)).color)
            }
        }
        .font(.caption)
    }
}

struct VerdictBadge: View {
    let readings: Samples
    @ObservedObject var metrics: LiveMetrics

    var body: some View {
        let verdict = NetworkVerdict(readings, system: metrics.systemAlert)
        let pending = readings.isEmpty && metrics.systemAlert == nil
        let style: BadgeStyle = if pending { .pending } else {
            switch verdict.severity {
            case .healthy: .healthy
            case .warning: .warning
            case .critical: .critical
            }
        }
        let label = pending ? "探测中" : (verdict.detail.isEmpty ? "网络正常" : verdict.detail)
        Text(label)
            .fontWeight(.semibold)
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .foregroundStyle(style.text.color)
            .background {
                // 两层实心胶囊叠出 1pt 边框：给 Capsule 描边会在两端画出多余的竖线。
                Capsule().fill(style.border.color)
                Capsule().inset(by: 1).fill(style.fill.color)
            }
    }
}

private struct ThroughputLabel: View {
    @ObservedObject var metrics: LiveMetrics

    var body: some View {
        Text("↓\(DisplayMode.speed(metrics.download)) ↑\(DisplayMode.speed(metrics.upload))")
            .foregroundStyle(Palette.secondaryText.color)
            .help("下载与上传速率（字节/秒）")
    }
}

struct TrendsChart: View {
    @ObservedObject var model: Monitor

    var body: some View {
        if model.historyError {
            Text("本地历史读写失败").frame(height: 110)
        } else if model.buckets.isEmpty {
            Text("此时段暂无采样").foregroundStyle(Palette.secondaryText.color).frame(height: 110)
        } else {
            plot
            summary
        }
    }

    private var plot: some View {
        let span = Double(model.window.rawValue)
        let start = model.end.addingTimeInterval(-span)
        let xTicks = [0.18, 0.50, 0.82].map { start.addingTimeInterval(span * $0) }
        let maxLatency = model.buckets.compactMap(\.average).max() ?? 0
        let scale = max(model.layer.chartMinScale, (maxLatency * 1.15).rounded(.up))
        return Chart {
            if scale >= model.layer.warningLimit {
                RuleMark(y: .value("告警阈值", model.layer.warningLimit))
                    .foregroundStyle(Color.orange.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            ForEach(model.buckets, id: \.date) { bucket in
                if bucket.loss > 0 {
                    BarMark(x: .value("时间", bucket.date), y: .value("丢包率", bucket.loss * scale / 100),
                            width: .fixed(2))
                        .foregroundStyle(.red.opacity(0.65))
                        .accessibilityValue("\(bucket.loss.formatted())%")
                }
                if let latency = bucket.average {
                    LineMark(x: .value("时间", bucket.date), y: .value("延迟", latency))
                        .foregroundStyle(.blue).lineStyle(StrokeStyle(lineWidth: 1.6))
                    PointMark(x: .value("时间", bucket.date), y: .value("延迟", latency))
                        .foregroundStyle(.blue).symbolSize(model.buckets.count < 6 ? 15 : 3)
                }
            }
        }
        .chartXScale(domain: start...model.end)
        .chartYScale(domain: 0...scale)
        .chartXAxis {
            AxisMarks(values: xTicks) { _ in
                AxisGridLine().foregroundStyle(Palette.gridLine.color)
                AxisTick().foregroundStyle(Palette.axisTick.color)
                if model.window == .week {
                    AxisValueLabel(format: .dateTime.month(.defaultDigits).day(), anchor: .top)
                        .foregroundStyle(Palette.secondaryText.color)
                } else {
                    AxisValueLabel(format: .dateTime.hour().minute(), anchor: .top)
                        .foregroundStyle(Palette.secondaryText.color)
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                AxisGridLine().foregroundStyle(Palette.gridLine.color)
                AxisValueLabel(anchor: .trailing).foregroundStyle(Palette.blueText.color)
            }
            AxisMarks(position: .trailing, values: [0.0, scale]) { value in
                let top = (value.as(Double.self) ?? 0) > 0
                AxisValueLabel(top ? "100%" : "0%", anchor: .leading).foregroundStyle(Palette.redText.color)
            }
        }
        .frame(height: 96)
    }

    private var summary: some View {
        let data = model.buckets
        let responses = data.reduce(0) { $0 + $1.responses }
        let total = data.reduce(0.0) { $0 + ($1.average ?? 0) * Double($1.responses) }
        let loss = data.reduce(0.0) { $0 + $1.loss * Double($1.samples) }
        let count = data.reduce(0) { $0 + $1.samples }
        return HStack {
            Text("区间均值 " + ms(responses > 0 ? total / Double(responses) : nil)).foregroundStyle(Palette.blueText.color)
            Spacer()
            Text("最高 " + ms(data.compactMap(\.maximum).max()))
            Spacer()
            Text(String(format: "区间丢包 %.1f%%", loss / Double(max(1, count)))).foregroundStyle(Palette.redText.color)
        }.font(.caption)
    }
}

private struct SettingsStrip: View {
    @ObservedObject var model: Monitor
    @AppStorage("display") private var display = DisplayMode.iconOnlyAlertOnIssue
    @State private var direct = UserDefaults.standard.string(forKey: "directHost") ?? NetworkProber.defaultHost
    @State private var mode = ProxyChoice(rawValue: UserDefaults.standard.string(forKey: "proxyMode") ?? "") ?? .systemAuto
    @State private var host = UserDefaults.standard.string(forKey: "proxyHost") ?? ""
    @State private var port = UserDefaults.standard.string(forKey: "proxyPort") ?? ""
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""

    private var valid: Bool {
        NetworkProber.validSettings(direct: direct, manual: mode == .manual, host: host, port: port)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("菜单栏") {
                SegmentedChoice(label: "菜单栏", options: DisplayMode.allCases, title: \.name, selection: $display)
            }
            .onChange(of: display) { model.onUpdate?() }
            row("直连目标") {
                BoxedField(prompt: "主机或 IPv4 地址", text: $direct)
            }
            row("系统代理") {
                SegmentedChoice(label: "系统代理", options: ProxyChoice.allCases, title: \.rawValue, selection: $mode)
            }
            if mode == .manual {
                row("代理地址") {
                    BoxedField(prompt: "HTTP 代理主机", text: $host)
                    BoxedField(prompt: "端口", text: $port).frame(width: 70)
                }
            }
            HStack {
                Toggle("登录时启动", isOn: Binding(get: { login }, set: setLogin))
                Spacer()
                Button("应用探测设置") {
                    let cleanDirect = direct.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
                    direct = cleanDirect
                    host = cleanHost
                    port = cleanPort
                    let prefs = UserDefaults.standard
                    prefs.set(cleanDirect, forKey: "directHost")
                    prefs.set(mode.rawValue, forKey: "proxyMode")
                    if mode == .manual {
                        prefs.set(cleanHost, forKey: "proxyHost")
                        prefs.set(Int(cleanPort), forKey: "proxyPort")
                    }
                    model.refresh(manual: true)
                }.disabled(!valid || model.busy)
            }
            row("软件更新") {
                updateControl
            }
            if !valid { Text("请检查主机和端口").foregroundStyle(Palette.orangeText.color) }
            if !message.isEmpty { Text(message).foregroundStyle(Palette.secondaryText.color) }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .cardSurface()
    }

    @ViewBuilder
    private var updateControl: some View {
        switch model.updateState {
        case .idle:
            HStack(spacing: 6) {
                Text("当前 v\(PopoverView.appVersion)")
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("检查更新") { model.onCheckForUpdates?() }
            }
            .frame(height: settingsControlHeight)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在检查…")
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: settingsControlHeight)
        case .upToDate:
            HStack(spacing: 6) {
                Text("已是最新版本")
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("检查更新") { model.onCheckForUpdates?() }
            }
            .frame(height: settingsControlHeight)
        case .available(let update, let canSelfUpdate):
            HStack(spacing: 6) {
                if canSelfUpdate {
                    Button("立即更新 v\(update.version.description)") { model.onInstallUpdate?(update) }
                        .buttonStyle(.borderedProminent)
                    Spacer(minLength: 4)
                    Button("下载页") { model.onOpenUpdateURL?(update.url) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.secondaryText.color)
                } else {
                    Text("发现 v\(update.version.description)")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("前往下载页") { model.onOpenUpdateURL?(update.url) }
                }
            }
            .frame(height: settingsControlHeight)
        case .updating(let status):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(status)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(height: settingsControlHeight)
        case .failed(let text, let fallbackURL):
            HStack(spacing: 6) {
                Text(text)
                    .foregroundStyle(Palette.orangeText.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(text)
                Spacer(minLength: 4)
                if let fallbackURL {
                    Button("下载页") { model.onOpenUpdateURL?(fallbackURL) }
                } else {
                    Button("重试") { model.onCheckForUpdates?() }
                }
            }
            .frame(height: settingsControlHeight)
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .foregroundStyle(Palette.secondaryText.color)
                .lineLimit(1)
                .frame(width: 54, alignment: .leading)
            content()
        }
    }

    private func setLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            message = service.status == .requiresApproval ? "请在系统设置的登录项中批准" : ""
        } catch {
            message = "无法更改登录项，请检查系统设置"
        }
        login = service.status == .enabled
    }
}

private let settingsControlHeight: CGFloat = 22

/// 等宽分段选择：原生 `.segmented` Picker 按内容宽度收缩并居中，无法与输入框左右对齐。
private struct SegmentedChoice<Option: Hashable>: View {
    let label: String
    let options: [Option]
    let title: (Option) -> String
    @Binding var selection: Option

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options, id: \.self) { option in
                let selected = selection == option
                Button { selection = option } label: {
                    Text(title(option))
                        .fontWeight(selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: settingsControlHeight)
                        .segmentSurface(selected: selected, cornerRadius: 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// 自绘描边输入框：`.roundedBorder` 的可见边界相对布局框有内缩，会与分段控件错开。
private struct BoxedField: View {
    let prompt: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        ZStack(alignment: .leading) {
            // 提示自绘：macOS 15 及更早会把 NSTextField 占位文字再减淡，对比度不足 4.5。
            // 聚焦即隐藏：输入法组词未上屏时 text 仍为空，否则提示会与组词文字重叠。
            if text.isEmpty && !focused {
                Text(prompt)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .accessibilityLabel(prompt)
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity)
        .frame(height: settingsControlHeight)
        .background {
            // 手势只挂在背景上：点内边距可聚焦，文本区的光标定位与选词仍归 NSTextField。
            shape.fill(Palette.field.color)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
        }
        .overlay {
            shape.strokeBorder(focused ? Color.accentColor : Palette.fieldBorder.color, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}
