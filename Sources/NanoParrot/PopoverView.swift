import SwiftUI
import Charts
import ServiceManagement
import NanoParrotCore

private func ms(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: value < 10 ? "%.1fms" : "%.0fms", value)
}

private struct PopoverSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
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
    static let popoverWidth: CGFloat = 358
    static let maxPopoverHeight: CGFloat = 608

    @ObservedObject var model: Monitor
    @State private var expanded: Bool
    private let initialEditorMode: SiteEditorMode?

    init(model: Monitor, expanded: Bool = false, initialEditorMode: SiteEditorMode? = nil) {
        self.model = model
        _expanded = State(initialValue: expanded)
        self.initialEditorMode = initialEditorMode
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            popoverContent
            VerticalPopoverScrollView(width: Self.popoverWidth, maxHeight: Self.maxPopoverHeight) {
                popoverContent
            }
            .frame(width: Self.popoverWidth, height: Self.maxPopoverHeight)
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: Self.maxPopoverHeight)
        .background {
            PopoverBackdrop()
            GeometryReader { proxy in
                Color.clear.preference(key: PopoverSizePreferenceKey.self, value: proxy.size)
            }
        }
        .onPreferenceChange(PopoverSizePreferenceKey.self) { size in
            guard size.width > 0, size.height > 0 else { return }
            model.onContentSizeChange?(size)
        }
    }

    private var popoverContent: some View {
        VStack(spacing: 9) {
            SystemCard(metrics: model.metrics, defaults: model.defaults)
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
            .frame(minHeight: 17)
            .fixedSize(horizontal: false, vertical: true)
            .overlay {
                Text("v\(Self.appVersion)")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondaryText.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 130)
                    .allowsHitTesting(false)
            }
            if expanded { SettingsStrip(model: model, initialEditorMode: initialEditorMode) }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: Self.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private final class AutoSizingHostingView<Content: View>: NSHostingView<Content> {
    var fixedWidth: CGFloat = PopoverView.popoverWidth
    var minViewportHeight: CGFloat = PopoverView.maxPopoverHeight
    private var isSyncingFrame = false

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        syncDocumentFrame()
    }

    override func layout() {
        super.layout()
        syncDocumentFrame()
    }

    func syncDocumentFrame() {
        guard !isSyncingFrame else { return }
        isSyncingFrame = true
        defer { isSyncingFrame = false }
        let fit = fittingSize
        guard fit.height > 0 else { return }
        let target = NSSize(width: fixedWidth, height: max(fit.height, minViewportHeight))
        if abs(frame.width - target.width) > 0.5 || abs(frame.height - target.height) > 0.5 {
            frame.size = target
            if let clipView = superview as? NSClipView,
               let scrollView = clipView.superview as? NSScrollView {
                let maxOffsetY = max(0, target.height - clipView.bounds.height)
                if clipView.bounds.origin.y > maxOffsetY {
                    clipView.scroll(to: NSPoint(x: 0, y: maxOffsetY))
                }
                scrollView.reflectScrolledClipView(clipView)
            }
        }
    }
}

private struct VerticalPopoverScrollView<Content: View>: NSViewRepresentable {
    let width: CGFloat
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: maxHeight))
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let hosting = AutoSizingHostingView(rootView: content())
        hosting.fixedWidth = width
        hosting.minViewportHeight = maxHeight
        let fit = hosting.fittingSize
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: max(fit.height, maxHeight))
        scrollView.documentView = hosting
        hosting.layoutSubtreeIfNeeded()
        hosting.syncDocumentFrame()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let hosting = scrollView.documentView as? AutoSizingHostingView<Content> else { return }
        hosting.fixedWidth = width
        hosting.minViewportHeight = maxHeight
        hosting.rootView = content()
        hosting.layoutSubtreeIfNeeded()
        hosting.syncDocumentFrame()
    }
}

private struct SystemCard: View {
    @ObservedObject var metrics: LiveMetrics
    @AppStorage private var expandedRaw: String

    init(metrics: LiveMetrics, defaults: UserDefaults = .standard) {
        self.metrics = metrics
        _expandedRaw = AppStorage(wrappedValue: "", "expandedMetrics", store: defaults)
    }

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
        VStack(spacing: 6) {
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
        .padding(.vertical, 8)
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
        let sites = model.enabledSites
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                VerdictBadge(readings: model.readings, metrics: model.metrics)
                Spacer(minLength: 0)
                ThroughputLabel(metrics: model.metrics)
                Button { model.refresh(manual: true) } label: {
                    Image(systemName: "arrow.clockwise")
                        .symbolEffect(.pulse, isActive: model.visible && model.busy)
                }
                .buttonStyle(.plain)
                .help("立即刷新")
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .fixedSize(horizontal: false, vertical: true)

            if sites.count <= 3 {
                HStack(spacing: 6) {
                    ForEach(sites) { siteTab($0, compactVertical: false) }
                }
            } else {
                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        ForEach(Array(sites.prefix(3))) { siteTab($0, compactVertical: true) }
                    }
                    HStack(spacing: 6) {
                        ForEach(Array(sites.dropFirst(3))) { siteTab($0, compactVertical: true) }
                    }
                }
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
            .fixedSize(horizontal: false, vertical: true)

            TrendsChart(model: model)
        }
    }

    private func siteTab(_ site: ProbeSite, compactVertical: Bool) -> some View {
        let selected = model.selectedSite.id == site.id
        let (statusText, issueSeverity) = model.reading(for: site.id)?.tabStatus() ?? ("…", .healthy)
        let issue: Tone? = switch issueSeverity {
        case .critical: Palette.redText
        case .warning: Palette.orangeText
        case .healthy: nil
        }
        return Button { model.selectedSiteID = site.id } label: {
            HStack(spacing: 4) {
                if let issue { Circle().fill(issue.color).frame(width: 6, height: 6) }
                Text(site.compactName)
                    .fontWeight(selected ? .semibold : .medium)
                    .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle((issue ?? (selected ? Palette.selectedText : Palette.secondaryText)).color)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, compactVertical ? 4 : 5)
            .padding(.horizontal, 6)
            .segmentSurface(selected: selected, cornerRadius: 8)
        }
        .buttonStyle(.plain)
    }

    private var selectedLayerStrip: some View {
        let reading = model.reading(for: model.selectedSite.id)
        return HStack(spacing: 6) {
            Text(reading?.target ?? "探测中")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(reading?.target ?? "")
            Spacer(minLength: 4)
            if let m = reading?.measurement {
                Text("±\(ms(m.jitterMs))")
                    .lineLimit(1)
                    .foregroundStyle(Palette.secondaryText.color)
                    .help("抖动（标准差）")
                Text(String(format: "近1分丢包 %.0f%%", m.loss))
                    .lineLimit(1)
                    .foregroundStyle((m.loss >= 20 ? Palette.redText : (m.loss > 0 ? Palette.orangeText : Palette.secondaryText)).color)
            }
        }
        .font(.caption)
        .padding(.vertical, 3)
        .frame(minHeight: 18)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct VerdictBadge: View {
    let readings: [SiteReading]
    @ObservedObject var metrics: LiveMetrics

    var body: some View {
        let verdict = NetworkVerdict(readings, system: metrics.systemAlert)
        let pending = NetworkVerdict.isPendingBootstrap(readings, system: metrics.systemAlert)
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
            Text("本地历史读写失败").frame(height: 88)
        } else if model.buckets.isEmpty {
            Text("此时段暂无采样").foregroundStyle(Palette.secondaryText.color).frame(height: 88)
        } else {
            plot
            summary
        }
    }

    private var plot: some View {
        let span = Double(model.window.rawValue)
        let start = model.end.addingTimeInterval(-span)
        let xTicks = [0.18, 0.50, 0.82].map { start.addingTimeInterval(span * $0) }
        let site = model.selectedSite
        let warningLimit = site.latencyLimitMs
        let peakLatency = max(
            model.buckets.compactMap(\.maximum).max() ?? 0,
            model.buckets.compactMap(\.average).max() ?? 0
        )
        let scale = ChartScale.niceUpperBound(peak: peakLatency, minScale: site.chartMinScale)
        let yTicks = ChartScale.yAxisValues(scale: scale)

        return Chart {
            if scale >= warningLimit {
                RuleMark(y: .value("告警阈值", warningLimit))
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
                if let latency = bucket.average, let peak = bucket.maximum, peak > latency * 1.05 {
                    RuleMark(
                        x: .value("时间", bucket.date),
                        yStart: .value("延迟", latency),
                        yEnd: .value("延迟", peak)
                    )
                    .foregroundStyle(Palette.blueText.color.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1.2))
                    PointMark(x: .value("时间", bucket.date), y: .value("延迟", peak))
                        .foregroundStyle(Palette.blueText.color.opacity(0.55))
                        .symbolSize(8)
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
            AxisMarks(position: .leading, values: yTicks) {
                AxisGridLine().foregroundStyle(Palette.gridLine.color)
                AxisValueLabel(anchor: .trailing).foregroundStyle(Palette.blueText.color)
            }
            AxisMarks(position: .trailing, values: [0.0, scale]) { value in
                let top = (value.as(Double.self) ?? 0) > 0
                AxisValueLabel(top ? "100%" : "0%", anchor: .leading).foregroundStyle(Palette.redText.color)
            }
        }
        .frame(height: 96)
        .padding(.top, 4)
    }

    private var summary: some View {
        let data = model.buckets
        let responses = data.reduce(0) { $0 + $1.responses }
        let total = data.reduce(0.0) { $0 + ($1.average ?? 0) * Double($1.responses) }
        let loss = data.reduce(0.0) { $0 + $1.loss * Double($1.samples) }
        let count = data.reduce(0) { $0 + $1.samples }
        return HStack {
            Text("区间均值 " + ms(responses > 0 ? total / Double(responses) : nil))
                .lineLimit(1)
                .foregroundStyle(Palette.blueText.color)
            Spacer()
            Text("最高 " + ms(data.compactMap(\.maximum).max()))
                .lineLimit(1)
            Spacer()
            Text(String(format: "区间丢包 %.1f%%", loss / Double(max(1, count))))
                .lineLimit(1)
                .foregroundStyle(Palette.redText.color)
        }
        .font(.caption)
        .padding(.vertical, 1)
        .fixedSize(horizontal: false, vertical: true)
    }
}

enum SiteEditorMode: Equatable {
    case adding
    case editing(String)
}

private struct SettingsStrip: View {
    @ObservedObject var model: Monitor
    @AppStorage private var display: DisplayMode
    @State private var mode: ProxyChoice
    @State private var host: String
    @State private var port: String
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""
    @State private var editorMode: SiteEditorMode?
    @State private var draftName = ""
    @State private var draftURL = ""
    @State private var draftPolicy = ProbeRoutePolicy.proxy
    @State private var siteError = ""

    init(model: Monitor, initialEditorMode: SiteEditorMode? = nil) {
        self.model = model
        let prefs = model.defaults
        _display = AppStorage(wrappedValue: .iconOnlyAlertOnIssue, "display", store: prefs)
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
        VStack(alignment: .leading, spacing: 6) {
            row("菜单栏") {
                SegmentedChoice(label: "菜单栏", options: DisplayMode.allCases, title: \.name, selection: $display)
            }
            .onChange(of: display) { model.onUpdate?() }

            probeSitesSection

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
                    let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
                    host = cleanHost
                    port = cleanPort
                    let prefs = model.defaults
                    prefs.set(mode.rawValue, forKey: "proxyMode")
                    if mode == .manual {
                        prefs.set(cleanHost, forKey: "proxyHost")
                        prefs.set(Int(cleanPort), forKey: "proxyPort")
                    }
                    model.refresh(manual: true)
                }.disabled(!validProxy)
            }
            row("软件更新") {
                updateControl
            }
            if !validProxy {
                Text("请检查代理主机和端口")
                    .font(.caption)
                    .foregroundStyle(Palette.orangeText.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .cardSurface()
    }

    private var probeSitesSection: some View {
        let sites = model.sites
        let canAdd = sites.count < ProbeSiteStore.maxSites
        return VStack(alignment: .leading, spacing: 4) {
            row("探测站点") {
                HStack(spacing: 6) {
                    InlineActionChip(title: "+ 新增站点", enabled: canAdd, action: beginAddSite)
                    Spacer(minLength: 4)
                    InlineActionChip(title: "恢复默认", enabled: true, action: restoreDefaultSites)
                }
                .frame(height: settingsControlHeight)
            }

            let list = VStack(spacing: 3) { ForEach(sites) { siteRow($0) } }
            if sites.count <= 3 {
                list
            } else {
                ScrollView(.vertical, showsIndicators: true) { list }.frame(height: 57)
            }

            if editorMode != nil {
                siteEditorForm
            } else if !siteError.isEmpty {
                Text(siteError).font(.caption).foregroundStyle(Palette.orangeText.color).fixedSize(horizontal: false, vertical: true)
            }
        }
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
                .frame(width: 52, alignment: .leading)

            Text(site.routePolicy.shortLabel)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle((site.routePolicy == .proxy ? Palette.selectedText : Palette.secondaryText).color)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .segmentSurface(selected: site.routePolicy == .proxy, cornerRadius: 4)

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
            row("站点名称") { BoxedField(prompt: "1–12 个字符", text: $draftName) }
            row("探测地址") { BoxedField(prompt: "https://example.com", text: $draftURL) }
            row("探测通道") {
                SegmentedChoice(label: "探测通道", options: ProbeRoutePolicy.allCases, title: \.formLabel, selection: $draftPolicy)
            }
            if !siteError.isEmpty {
                Text(siteError).font(.caption).foregroundStyle(Palette.orangeText.color).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Spacer()
                InlineActionChip(title: "取消", enabled: true) { editorMode = nil; siteError = "" }
                InlineActionChip(title: "保存", enabled: true, prominent: true, action: saveSiteForm)
            }
        }
        .padding(.top, 2)
    }

    private func beginAddSite() {
        guard model.sites.count < ProbeSiteStore.maxSites else {
            siteError = ProbeSiteValidationError.tooManySites.localizedDescription
            return
        }
        draftName = ""
        draftURL = "https://"
        draftPolicy = .proxy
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

private struct InlineActionChip: View {
    let title: String
    let enabled: Bool
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .fontWeight(prominent ? .semibold : .medium)
                .foregroundStyle(foregroundColor)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .segmentSurface(selected: prominent, cornerRadius: 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var foregroundColor: Color {
        if !enabled { return Palette.secondaryText.color }
        if prominent { return Palette.selectedText.color }
        return .primary
    }
}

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
