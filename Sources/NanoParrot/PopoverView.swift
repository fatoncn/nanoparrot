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
    private let shortcuts: AppShortcutManager
    private let onQuit: () -> Void

    init(
        model: Monitor, expanded: Bool = false, shortcuts: AppShortcutManager? = nil,
        onQuit: @escaping () -> Void = { NSApp.terminate(nil) }
    ) {
        self.model = model
        self.onQuit = onQuit
        self.shortcuts = shortcuts ?? AppShortcutManager(defaults: model.defaults)
        _expanded = State(initialValue: expanded)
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
                model.onOpenSettings?(.sites)
            }
            if expanded { SettingsStrip(model: model, shortcuts: shortcuts) }
            Divider()
            HStack {
                Button { expanded.toggle() } label: {
                    Label(expanded ? "收起设置" : "设置", systemImage: "gearshape")
                }
                Spacer()
                quitButton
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
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: Self.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear { model.cancelQuitConfirmation() }
    }

    /// 两种文案共用「退出 NanoParrot」的点击区域，原地再点一次即可确认。
    private var quitButton: some View {
        let confirming = model.isConfirmingQuit
        return Button { model.requestQuit(onQuit) } label: {
            Text("退出 NanoParrot")
                .opacity(confirming ? 0 : 1)
                .overlay(alignment: .trailing) {
                    if confirming {
                        Text("确认退出？").fontWeight(.semibold).foregroundStyle(Palette.redText.color)
                    }
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel(confirming ? "确认退出？" : "退出 NanoParrot")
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
                } else if !lines.contains(where: { $0.series?.buckets.contains { $0.samples > 0 } ?? false }) {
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
                Text(hasDisabled ? "\(model.selectedLayer.label)站点均已停用，可在「站点与代理」中启用" : "\(model.selectedLayer.label)层还没有探测站点")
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
        let lossBars = LossBar.bars(from: lines.compactMap(\.series?.buckets), window: model.window, end: model.end)

        return Chart {
            ForEach(lossBars, id: \.start) { lossMark($0, scale: scale) }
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
            if !lossBars.isEmpty {
                AxisMarks(position: .trailing, values: [0, scale]) { value in
                    AxisValueLabel(value.index == 0 ? "0%" : "100%", anchor: .leading)
                        .foregroundStyle(Palette.redText.color)
                }
            }
        }
        .frame(height: 96)
        .padding(.top, 4)
    }

    /// 100% 丢包恰好满高。
    private func lossMark(_ bar: LossBar, scale: Double) -> some ChartContent {
        let top: Double = bar.loss / 100 * scale
        let percent: String = String(format: "%.1f%%", bar.loss)
        return RectangleMark(
            xStart: .value("时间", bar.start), xEnd: .value("时间", bar.end),
            yStart: .value("丢包率", 0.0), yEnd: .value("丢包率", top)
        )
        .foregroundStyle(Palette.lossBar.color)
        .accessibilityLabel("丢包")
        .accessibilityValue(percent)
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

private struct SettingsStrip: View {
    @ObservedObject var model: Monitor
    @ObservedObject var shortcuts: AppShortcutManager
    @AppStorage private var display: DisplayMode
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""

    init(model: Monitor, shortcuts: AppShortcutManager) {
        self.model = model
        self.shortcuts = shortcuts
        _display = AppStorage(wrappedValue: .iconOnlyAlertOnIssue, "display", store: model.defaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsRow("菜单栏") {
                SegmentedChoice(label: "菜单栏", options: DisplayMode.allCases, title: \.name, selection: $display)
            }
            .onChange(of: display) { model.onUpdate?() }

            HStack(spacing: 6) {
                Toggle("登录时启动", isOn: Binding(get: { login }, set: setLogin))
                Spacer(minLength: 4)
                settingsButton(.sites, hasIssue: hasUnreadableSites)
                settingsButton(.shortcuts, hasIssue: !shortcuts.issues.isEmpty)
            }
            .frame(height: settingsControlHeight)
            if hasUnreadableSites { SettingsNotice("站点配置无法读取，请打开「站点与代理…」处理") }
            if !message.isEmpty { SettingsNotice(message, tone: Palette.secondaryText) }

            SettingsRow("软件更新") { updateControl }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .cardSurface()
    }

    private var hasUnreadableSites: Bool { ProbeSiteStore.hasUnreadableSites(defaults: model.defaults) }

    /// 对应页面有待处理的问题时文字变橙。
    private func settingsButton(_ tab: SettingsTab, hasIssue: Bool) -> some View {
        Button { model.onOpenSettings?(tab) } label: {
            Text("\(tab.title)…").foregroundStyle(hasIssue ? Palette.orangeText.color : .primary)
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
