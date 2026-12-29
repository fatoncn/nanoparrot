import SwiftUI
import Charts
import ServiceManagement
import NanoParrotCore

private func ms(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: value < 10 ? "%.1fms" : "%.0fms", value)
}

private struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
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
    @State private var contentHeight: CGFloat = 0
    @State private var lastReportedHeight: CGFloat = 0
    private let initialEditorMode: SiteEditorMode?
    private let shortcuts: AppShortcutManager

    init(
        model: Monitor, expanded: Bool = false, initialEditorMode: SiteEditorMode? = nil, shortcuts: AppShortcutManager? = nil
    ) {
        self.model = model
        self.shortcuts = shortcuts ?? AppShortcutManager(defaults: model.defaults)
        _expanded = State(initialValue: expanded)
        self.initialEditorMode = initialEditorMode
    }

    var body: some View {
        let isOverflowing = contentHeight > Self.maxPopoverHeight + 0.5
        let clampedFrameHeight: CGFloat? = contentHeight > 0
            ? min(max(contentHeight, 1), Self.maxPopoverHeight)
            : nil

        ScrollView(.vertical, showsIndicators: isOverflowing) {
            popoverContent
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: PopoverContentHeightKey.self, value: proxy.size.height)
                    }
                }
        }
        .scrollDisabled(!isOverflowing)
        .scrollContentBackground(.hidden)
        .frame(width: Self.popoverWidth, height: clampedFrameHeight)
        .frame(maxHeight: Self.maxPopoverHeight)
        .background { PopoverBackdrop() }
        .onPreferenceChange(PopoverContentHeightKey.self) { measured in
            guard measured > 0 else { return }
            model.measuredContentHeight = measured
            if abs(contentHeight - measured) > 0.5 {
                contentHeight = measured
            }
            let clamped = min(max(measured, 1), Self.maxPopoverHeight)
            if abs(lastReportedHeight - clamped) > 0.5 {
                lastReportedHeight = clamped
                model.onContentSizeChange?(CGSize(width: Self.popoverWidth, height: clamped))
            }
        }
    }

    private var popoverContent: some View {
        VStack(spacing: 9) {
            SystemCard(metrics: model.metrics, defaults: model.defaults)
            NetworkSection(model: model) { policy in
                model.addSiteRequest = policy
                expanded = true
            }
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
            if expanded { SettingsStrip(model: model, shortcuts: shortcuts, initialEditorMode: initialEditorMode) }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: Self.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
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
    let onAddSite: (ProbeRoutePolicy) -> Void

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                VerdictBadge(readings: model.readings, gateway: model.gatewayReading, metrics: model.metrics)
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

            HStack(spacing: 6) {
                ForEach(Layer.allCases, id: \.self) { layerTab($0) }
            }
            .fixedSize(horizontal: false, vertical: true)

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

            TrendsChart(model: model, onAddSite: onAddSite)
        }
    }

    private func layerTab(_ layer: Layer) -> some View {
        let selected = model.selectedLayer == layer
        let status = model.layerStatus(layer)
        let issue = status.severity.issueTone
        let title = selected && model.chartPageCount > 1
            ? "\(layer.label) \(model.currentChartPage + 1)/\(model.chartPageCount)" : layer.label
        return Button { model.selectedLayer = layer } label: {
            HStack(spacing: 4) {
                if let issue { Circle().fill(issue.color).frame(width: 6, height: 6) }
                Text(title)
                    .fontWeight(selected ? .semibold : .medium)
                    .foregroundStyle(selected ? Palette.selectedText.color : .primary)
                Text(status.text)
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
        .help(layer == .gateway ? (model.gatewayReading.note ?? "") : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension Severity {
    var issueTone: Tone? {
        switch self {
        case .critical: Palette.redText
        case .warning: Palette.orangeText
        case .healthy: nil
        }
    }
}

struct VerdictBadge: View {
    let readings: [SiteReading]
    var gateway = GatewayReading.pending
    @ObservedObject var metrics: LiveMetrics

    var body: some View {
        let status = NetworkStatus(readings, gateway: gateway, system: metrics.systemAlert)
        let style: BadgeStyle = if status.isPending { .pending } else {
            switch status.verdict.severity {
            case .healthy: .healthy
            case .warning: .warning
            case .critical: .critical
            }
        }
        Text(status.badgeText)
            .fontWeight(.semibold)
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .foregroundStyle(style.text.color)
            .background {
                Capsule().fill(style.border.color)
                Capsule().inset(by: 1).fill(style.fill.color)
            }
            .help(status.tooltip)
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
    /// 图表与摘要表共用的一行：一个站点（或网关）对应一条折线。
    private struct Line: Identifiable {
        let id: String
        let name: String
        let detail: String
        let status: LayerStatus
        let series: SlotSeries?
        let styleIndex: Int

        var tone: Tone { Palette.series[styleIndex % Palette.series.count] }
        /// 颜色之外再用线型区分，照顾色觉差异。
        var stroke: StrokeStyle {
            let dashes: [[CGFloat]] = [[], [7, 3], [2, 2.5], [8, 3, 2, 3]]
            return StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: dashes[styleIndex % dashes.count])
        }
    }

    @ObservedObject var model: Monitor
    var onAddSite: (ProbeRoutePolicy) -> Void = { _ in }

    var body: some View {
        let lines = visibleLines
        if lines.isEmpty {
            emptyLayer
        } else {
            VStack(spacing: 5) {
                if model.historyError {
                    placeholder("本地历史读写失败")
                } else if lines.allSatisfy({ $0.series?.buckets.isEmpty ?? true }) {
                    placeholder("此时段暂无采样")
                } else {
                    plot(lines)
                }
                legend(lines)
            }
        }
    }

    private var visibleLines: [Line] {
        func series(_ slot: Int) -> SlotSeries? { model.series.first { $0.slot == slot } }
        if model.selectedLayer == .gateway {
            let gateway = model.gatewayReading
            return [Line(
                id: "gateway",
                name: gateway.address.map { "网关 \($0)" } ?? "网关",
                detail: detail(target: gateway.address ?? gateway.note ?? "识别中", gateway.measurement),
                status: gateway.status, series: series(GatewayReading.storageSlot), styleIndex: 0
            )]
        }
        let sites = model.enabledSites(in: model.selectedLayer)
        return sites.enumerated()
            .dropFirst(model.currentChartPage * Monitor.chartPageSize)
            .prefix(Monitor.chartPageSize)
            .map { index, site in
                let reading = model.reading(for: site.id)
                return Line(
                    id: site.id, name: site.name,
                    detail: detail(target: reading?.target ?? "探测中", reading?.measurement, until: reading?.rateLimitedUntil),
                    status: reading?.status ?? .pending, series: series(site.storageSlot), styleIndex: index
                )
            }
    }

    private func detail(target: String, _ measurement: NanoParrotCore.Measurement?, until: Date? = nil) -> String {
        var parts = [target]
        if let until {
            let day: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(until) ? .omitted : .abbreviated
            parts.append("站点限流，\(until.formatted(date: day, time: .shortened)) 后恢复探测")
        }
        if let measurement {
            parts.append("抖动 ±\(ms(measurement.jitterMs))")
            parts.append(String(format: "近1分丢包 %.0f%%", measurement.loss))
        }
        return parts.joined(separator: " · ")
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(Palette.secondaryText.color)
            .frame(maxWidth: .infinity)
            .frame(height: 100)
    }

    @ViewBuilder
    private var emptyLayer: some View {
        if let policy = model.selectedLayer.routePolicy {
            let hasDisabled = model.sites.contains { $0.routePolicy == policy }
            VStack(spacing: 8) {
                Text(hasDisabled ? "\(model.selectedLayer.label)站点均已停用，可在设置中启用" : "\(model.selectedLayer.label)层还没有探测站点")
                    .foregroundStyle(Palette.secondaryText.color)
                if ProbeSiteStore.canAddSite(to: policy, in: model.sites) {
                    InlineActionChip(title: "+ 新增站点", enabled: true) { onAddSite(policy) }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 100)
        }
    }

    private func plot(_ lines: [Line]) -> some View {
        let span = Double(model.window.rawValue)
        let start = model.end.addingTimeInterval(-span)
        let xTicks = [0.18, 0.50, 0.82].map { start.addingTimeInterval(span * $0) }
        let plotted = lines.map { (line: $0, points: ChartPoint.points(from: $0.series?.buckets ?? [], window: model.window)) }
        let scale = ChartScale.niceUpperBound(peak: plotted.flatMap(\.points).map(\.value).max() ?? 0)

        return Chart {
            ForEach(plotted, id: \.line.id) { line, points in
                ForEach(points, id: \.date) { point in
                    if point.isIsolated {
                        PointMark(x: .value("时间", point.date), y: .value("均值", point.value))
                            .foregroundStyle(line.tone.color)
                            .symbolSize(8)
                    } else {
                        LineMark(
                            x: .value("时间", point.date), y: .value("均值", point.value),
                            series: .value("折线", "\(line.id)#\(point.segment)")
                        )
                        .foregroundStyle(line.tone.color)
                        .lineStyle(line.stroke)
                    }
                }
                .accessibilityLabel(line.name)
            }
        }
        .chartLegend(.hidden)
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
            AxisMarks(position: .leading, values: ChartScale.yAxisValues(scale: scale)) {
                AxisGridLine().foregroundStyle(Palette.gridLine.color)
                AxisValueLabel(anchor: .trailing).foregroundStyle(Palette.secondaryText.color)
            }
        }
        .frame(height: 96)
        .padding(.top, 4)
    }

    private static let columnWidth: CGFloat = 46

    private func legend(_ lines: [Line]) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 0) {
                Text("站点")
                if model.chartPageCount > 1 { pager.padding(.leading, 6) }
                Spacer(minLength: 0)
                ForEach(["当前", "均值", "P95", "丢包"], id: \.self) { title in
                    Text(title).frame(width: Self.columnWidth, alignment: .trailing)
                }
            }
            .foregroundStyle(Palette.secondaryText.color)
            .frame(height: 14)
            .help("P95 按每约 15 秒一行的区间均值计算")
            ForEach(lines) { legendRow($0) }
        }
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
    }

    private var pager: some View {
        HStack(spacing: 2) {
            pageButton("chevron.left", label: "上一页", offset: -1)
            Text("\(model.currentChartPage + 1)/\(model.chartPageCount)")
            pageButton("chevron.right", label: "下一页", offset: 1)
        }
    }

    private func pageButton(_ symbol: String, label: String, offset: Int) -> some View {
        Button { model.turnChartPage(by: offset) } label: {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .semibold))
                .frame(width: 18, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func legendRow(_ line: Line) -> some View {
        let loss = line.series?.loss
        let lossText = loss.map { String(format: "%.1f%%", $0) } ?? "—"
        let lossTone = (loss ?? 0) >= 20 ? Palette.redText : ((loss ?? 0) > 0 ? Palette.orangeText : Palette.secondaryText)
        return HStack(spacing: 0) {
            Path { path in
                path.move(to: CGPoint(x: 1, y: 8))
                path.addLine(to: CGPoint(x: 17, y: 8))
            }
            .stroke(line.tone.color, style: line.stroke)
            .frame(width: 18, height: 16)
            Text(line.name).padding(.leading, 5).truncationMode(.middle)
            Spacer(minLength: 0)
            Group {
                Text(line.status.text)
                    .foregroundStyle(line.status.severity.issueTone?.color ?? .primary)
                Text(ms(line.series?.average))
                Text(ms(line.series?.p95))
                Text(lossText).foregroundStyle(lossTone.color)
            }
            .minimumScaleFactor(0.8)
            .frame(width: Self.columnWidth, alignment: .trailing)
        }
        .frame(height: 16)
        .contentShape(Rectangle())
        .help("\(line.name) · \(line.detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.name)
        .accessibilityValue(
            "当前 \(line.status.text)，均值 \(ms(line.series?.average))，P95 \(ms(line.series?.p95))，丢包 \(lossText)，\(line.detail)"
        )
    }
}

enum SiteEditorMode: Equatable {
    case adding
    case editing(String)
}

private struct SettingsStrip: View {
    @ObservedObject var model: Monitor
    let shortcuts: AppShortcutManager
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

    init(model: Monitor, shortcuts: AppShortcutManager, initialEditorMode: SiteEditorMode? = nil) {
        self.model = model
        self.shortcuts = shortcuts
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
                AppShortcutDisclosure(manager: shortcuts)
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
            AppShortcutSettingsSection(manager: shortcuts)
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
        VStack(alignment: .leading, spacing: 4) {
            row("内网") {
                HStack(spacing: 6) {
                    Text("自动网关" + (model.gatewayReading.address.map { " · \($0)" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(Palette.secondaryText.color)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    InlineActionChip(title: "恢复默认站点", enabled: true, action: restoreDefaultSites)
                }
                .frame(height: settingsControlHeight)
            }

            if ProbeSiteStore.hasUnreadableSites(defaults: model.defaults) {
                Text("站点配置无法读取，暂用默认站点。原配置仍保留，修改站点或点「恢复默认站点」后会被替换。")
                    .font(.caption).foregroundStyle(Palette.orangeText.color).fixedSize(horizontal: false, vertical: true)
            }

            ForEach([Layer.direct, .proxy], id: \.self) { siteGroup($0) }

            if editorMode != nil {
                siteEditorForm
            } else if !siteError.isEmpty {
                Text(siteError).font(.caption).foregroundStyle(Palette.orangeText.color).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: consumeAddSiteRequest)
        .onChange(of: model.addSiteRequest) { consumeAddSiteRequest() }
    }

    @ViewBuilder
    private func siteGroup(_ layer: Layer) -> some View {
        if let policy = layer.routePolicy {
            let sites = model.sites.filter { $0.routePolicy == policy }
            row(layer.label) {
                InlineActionChip(
                    title: "+ 新增站点", enabled: ProbeSiteStore.canAddSite(to: policy, in: model.sites)
                ) { beginAddSite(policy) }
                Spacer(minLength: 4)
                Text("\(sites.count)/\(ProbeSiteStore.maxSitesPerLayer)")
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryText.color)
            }
            .frame(height: 20)
            VStack(spacing: 3) { ForEach(sites) { siteRow($0) } }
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
                .frame(width: 64, alignment: .leading)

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
        case .failed(let text, let fallbackURL, let retryUpdate):
            HStack(spacing: 6) {
                Text(text)
                    .foregroundStyle(Palette.orangeText.color)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(text)
                Spacer(minLength: 4)
                if let fallbackURL {
                    Button("下载页") { model.onOpenUpdateURL?(fallbackURL) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.secondaryText.color)
                }
                Button("重试") { model.retryUpdate(retryUpdate) }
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

struct InlineActionChip: View {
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
