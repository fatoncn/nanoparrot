import AppKit
import SwiftUI
import NanoParrotCore

enum ProxyChoice: String, CaseIterable {
    case systemAuto = "自动", manual = "手动", disabled = "关闭"
}

enum UpdateUIState: Equatable {
    case idle
    case checking
    case upToDate
    case available(AvailableUpdate, canSelfUpdate: Bool)
    case updating(String)
    /// `retryUpdate` is the update whose installation failed; `nil` means the check itself failed.
    case failed(String, fallbackURL: URL?, retryUpdate: AvailableUpdate? = nil)
}

@MainActor
final class LiveMetrics: ObservableObject {
    private(set) var current: SystemMetrics
    private let diskSampler = DiskSampler()
    private(set) var expandedMetrics: Set<String> = []
    private(set) var isPopoverVisible = false
    private var lastProcessSampleAt = -Double.infinity
    private var cpuWarmupTask: Task<Void, Never>?

    init(current: SystemMetrics = SystemMetrics()) { self.current = current }

    var cpu: Double { current.cpu }
    var cpuUser: Double { current.cpuUser }
    var cpuSystem: Double { current.cpuSystem }
    var cpuIdle: Double { current.cpuIdle }
    var loadAverage: (Double, Double, Double) { current.loadAverage }
    var topCPUProcesses: [ProcessUsage] { current.topCPUProcesses }
    var cpuProcessesReady: Bool { current.cpuProcessesReady }
    var download: Double { current.download }
    var upload: Double { current.upload }
    var memoryUsed: UInt64 { current.memoryUsed }
    var memoryTotal: UInt64 { current.memoryTotal }
    var memoryApp: UInt64 { current.memoryApp }
    var memoryWired: UInt64 { current.memoryWired }
    var memoryCompressed: UInt64 { current.memoryCompressed }
    var memoryCache: UInt64 { current.memoryCache }
    var swapUsed: UInt64 { current.swapUsed }
    var swapTotal: UInt64 { current.swapTotal }
    var memoryPressure: Int { current.memoryPressure }
    var memoryPressurePercent: Int { current.memoryPressurePercent }
    var memoryPressureSummary: String { current.memoryPressureSummary }
    var memoryUsage: Double { current.memoryUsage }
    var topMemoryProcesses: [ProcessUsage] { current.topMemoryProcesses }
    var diskUsed: UInt64 { current.diskUsed }
    var diskAvailable: UInt64 { current.diskAvailable }
    var diskStrictAvailable: UInt64 { current.diskStrictAvailable }
    var diskPurgeable: UInt64 { current.diskPurgeable }
    var diskTotal: UInt64 { current.diskTotal }
    var diskUsage: Double { current.diskUsage }
    var externalVolumes: [VolumeUsage] { current.externalVolumes }
    var systemAlert: SystemAlert? { current.systemAlert }

    func sample(publish: Bool, recordAlert: Bool = true) {
        if publish { objectWillChange.send() }
        current.sample(recordAlert: recordAlert)
        refreshDisk(ifOlderThan: 15)
        guard publish else { return }
        let incCPU = expandedMetrics.contains("cpu")
        let incMem = expandedMetrics.contains("memory")
        if (incCPU || incMem) && ProcessInfo.processInfo.systemUptime - lastProcessSampleAt >= 1.95 {
            sampleProcessesNow()
        }
    }

    func setExpandedMetrics(_ updated: Set<String>) {
        guard updated != expandedMetrics else { return }
        let added = updated.subtracting(expandedMetrics)
        expandedMetrics = updated
        var didSend = false
        func willMutate() {
            if isPopoverVisible && !didSend {
                objectWillChange.send()
                didSend = true
            }
        }
        if !updated.contains("cpu") {
            cpuWarmupTask?.cancel()
            cpuWarmupTask = nil
            willMutate()
            current.clearCPUBaseline()
        }
        if !updated.contains("memory") && !current.topMemoryProcesses.isEmpty {
            willMutate()
            current.clearMemoryProcesses()
        }
        guard isPopoverVisible else { return }
        syncExpandedSampling(targets: added, didSend: didSend)
    }

    func onPopoverOpened() {
        isPopoverVisible = true
        objectWillChange.send()
        syncExpandedSampling(targets: expandedMetrics, didSend: true)
    }

    func onPopoverClosed() {
        isPopoverVisible = false
        cpuWarmupTask?.cancel()
        cpuWarmupTask = nil
        lastProcessSampleAt = -Double.infinity
        current.clearProcessBaseline()
    }

    func resetAfterWake() {
        cpuWarmupTask?.cancel()
        cpuWarmupTask = nil
        lastProcessSampleAt = -Double.infinity
        current.resetAfterWake()
    }

    func notify() {
        objectWillChange.send()
    }

    private func syncExpandedSampling(targets: Set<String>, didSend: Bool) {
        if targets.contains("disk") { refreshDisk(ifOlderThan: 3) }
        if targets.contains("cpu") || targets.contains("memory") {
            if !didSend { objectWillChange.send() }
            sampleProcessesNow()
            if targets.contains("cpu") && !current.cpuProcessesReady {
                scheduleCPUWarmup()
            }
        }
    }

    private func refreshDisk(ifOlderThan age: TimeInterval) {
        diskSampler.refresh(ifOlderThan: age) { [weak self] snapshot in
            guard let self else { return }
            if self.isPopoverVisible { self.objectWillChange.send() }
            self.current.applyDisk(snapshot)
        }
    }

    private func sampleProcessesNow() {
        lastProcessSampleAt = ProcessInfo.processInfo.systemUptime
        var appNames: [Int32: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if app.processIdentifier > 0, let name = app.localizedName, !name.isEmpty {
                appNames[app.processIdentifier] = SystemMetrics.processDisplayName(
                    bundleIdentifier: app.bundleIdentifier, localizedName: name
                )
            }
        }
        current.sampleProcesses(
            includeCPU: expandedMetrics.contains("cpu"),
            includeMemory: expandedMetrics.contains("memory"),
            appNames: appNames
        )
    }

    private func scheduleCPUWarmup() {
        cpuWarmupTask?.cancel()
        cpuWarmupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, self.isPopoverVisible, self.expandedMetrics.contains("cpu") else { return }
            self.objectWillChange.send()
            self.sampleProcessesNow()
        }
    }
}

@MainActor
enum PopoverSizeSync {
    static func sync(controller: NSViewController, popover: NSPopover, preferredSize: CGSize? = nil) {
        controller.view.layoutSubtreeIfNeeded()
        let fitting = controller.view.fittingSize
        let candidate = preferredSize ?? fitting
        let rawTarget = (candidate.width > 0 && candidate.height > 0) ? candidate : fitting
        guard rawTarget.width > 0, rawTarget.height > 0 else { return }
        let target = CGSize(
            width: rawTarget.width,
            height: min(rawTarget.height, PopoverView.maxPopoverHeight)
        )
        if abs(controller.preferredContentSize.width - target.width) > 0.5
            || abs(controller.preferredContentSize.height - target.height) > 0.5 {
            controller.preferredContentSize = target
        }
        if abs(popover.contentSize.width - target.width) > 0.5
            || abs(popover.contentSize.height - target.height) > 0.5 {
            let wasAnimating = popover.animates
            popover.animates = false
            defer { popover.animates = wasAnimating }
            popover.contentSize = target
        }
    }
}

@MainActor
final class Monitor: ObservableObject {
    private struct InFlightProbe {
        let token: Int
        let context: SiteContextKey
        let generation: Int
        let epoch: Int
        let task: Task<Void, Never>
    }

    let metrics: LiveMetrics
    let defaults: UserDefaults
    @Published var sites: [ProbeSite]
    @Published var readings: [SiteReading] = []
    @Published var busy = false
    @Published var historyError = false
    @Published var gatewayReading = GatewayReading.pending
    /// 当前层各站点的分桶与统计，按槽位对应。
    @Published var series: [SlotSeries] = []
    @Published var end = Date()
    @Published var selectedLayer = Layer.direct {
        didSet {
            guard oldValue != selectedLayer else { return }
            chartPage = 0
            if canQueryHistory { loadChart() }
        }
    }
    @Published var chartPage = 0
    /// 图表空态请求为某层新增站点，由设置窗口取走后清空。
    @Published var addSiteRequest: ProbeRoutePolicy?
    @Published var window = HistoryWindow.quarter {
        didSet {
            if oldValue != window, canQueryHistory {
                loadChart()
            }
        }
    }
    @Published var updateState: UpdateUIState = .idle
    var visible = false {
        didSet {
            guard !visible else { return }
            cancelQuitConfirmation()
            // 隐藏即取消已排队的刷新，否则快速重开时会在重新加载之后再查一次。
            chartReloadTask?.cancel()
            chartReloadTask = nil
        }
    }
    /// 点过一次「退出」、正在等第二次点击确认。
    var isConfirmingQuit: Bool { quitDeadline != nil }
    /// 确认的截止时刻。主线程繁忙时超时任务可能晚于点击执行，能否退出以此为准。
    @Published private var quitDeadline: ContinuousClock.Instant?
    private let quitNow: () -> ContinuousClock.Instant
    private var quitConfirmationTimeout: Task<Void, Never>?
    static let quitConfirmationSeconds = 3.0
    var measuredContentHeight: CGFloat = 0
    var onUpdate: (() -> Void)?
    var onContentSizeChange: ((CGSize) -> Void)?
    var onOpenSettings: ((SettingsTab) -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onInstallUpdate: ((AvailableUpdate) -> Void)?
    var onOpenUpdateURL: ((URL) -> Void)?

    /// 第一次点击只进入待确认，限时内再次点击才执行 `quit`。
    func requestQuit(_ quit: () -> Void) {
        let now = quitNow()
        let confirmed = quitDeadline.map { now < $0 } ?? false
        cancelQuitConfirmation()
        if confirmed { return quit() }
        quitDeadline = now + .seconds(Self.quitConfirmationSeconds)
        quitConfirmationTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.quitConfirmationSeconds))
            guard !Task.isCancelled else { return }
            self?.cancelQuitConfirmation()
        }
    }

    func cancelQuitConfirmation() {
        quitConfirmationTimeout?.cancel()
        quitConfirmationTimeout = nil
        if quitDeadline != nil { quitDeadline = nil }
    }

    func retryUpdate(_ update: AvailableUpdate?) {
        if let update { onInstallUpdate?(update) } else { onCheckForUpdates?() }
    }

    private let prober: NetworkProber
    private let gatewayProber: GatewayProber
    private var gatewayTask: Task<Void, Never>?
    private var gatewayToken = 0
    private var chartReloadTask: Task<Void, Never>?
    private var history: HistoryStore?
    private var isStarted = false
    private var hasTriggeredProbe = false
    private var probeTimer: Timer?
    private var pruneTimer: Timer?
    private var scheduleEpoch = 0
    private var scheduleTask: Task<Void, Never>?
    private var chartRequest = 0
    private var chartLoadedAt = Date.distantPast
    /// 图表时间窗使用的时钟。
    private let chartNow: () -> Date
    private var nextTaskToken = 0
    private var inFlightTasks: [String: InFlightProbe] = [:]
    private var committedContexts: [String: SiteContextKey] = [:]
    private var hasRecordedInitialBySite: Set<String> = []
    private var lastRecordAtBySite: [String: Date] = [:]

    init(
        metrics: LiveMetrics? = nil,
        defaults: UserDefaults = .standard,
        prober: NetworkProber = NetworkProber(),
        gatewayProber: GatewayProber = GatewayProber(),
        history: HistoryStore? = nil,
        chartNow: @escaping () -> Date = { Date() },
        quitNow: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.metrics = metrics ?? LiveMetrics()
        self.defaults = defaults
        self.prober = prober
        self.gatewayProber = gatewayProber
        self.history = history
        self.chartNow = chartNow
        self.quitNow = quitNow
        let loaded = ProbeSiteStore.loadSites(defaults: defaults)
        self.sites = loaded
        self.readings = Self.placeholderReadings(for: loaded)
    }

    private static func placeholderReadings(for sites: [ProbeSite]) -> [SiteReading] {
        sites.filter(\.isEnabled).map {
            SiteReading(site: $0, target: "探测中", measurement: nil)
        }
    }

    private var canQueryHistory: Bool {
        isStarted || visible || history != nil
    }

    static let chartPageSize = 3

    func enabledSites(in layer: Layer) -> [ProbeSite] {
        sites.filter { $0.isEnabled && $0.layer == layer }
    }

    var chartPageCount: Int {
        max(1, (enabledSites(in: selectedLayer).count + Self.chartPageSize - 1) / Self.chartPageSize)
    }

    /// 站点停用后页数可能减少，读取时夹到有效范围。
    var currentChartPage: Int { min(chartPage, chartPageCount - 1) }

    func turnChartPage(by offset: Int) {
        chartPage = (currentChartPage + offset + chartPageCount) % chartPageCount
    }

    /// 切到指定站点所在的层与页。
    func focus(siteID: String) {
        guard let site = sites.first(where: { $0.id == siteID && $0.isEnabled }) else { return }
        selectedLayer = site.layer
        if let index = enabledSites(in: site.layer).firstIndex(of: site) {
            chartPage = index / Self.chartPageSize
        }
    }

    func layerStatus(_ layer: Layer) -> LayerStatus {
        layer == .gateway ? gatewayReading.status : LayerStatus(readings.filter { $0.site.layer == layer })
    }

    func reading(for siteID: String) -> SiteReading? {
        readings.first(where: { $0.site.id == siteID })
    }

    private func currentProxyMode() -> ProxyMode {
        let choice = ProxyChoice(rawValue: defaults.string(forKey: "proxyMode") ?? "") ?? .systemAuto
        return switch choice {
        case .systemAuto: .systemAuto
        case .disabled: .disabled
        case .manual: .manual(defaults.string(forKey: "proxyHost") ?? "", defaults.integer(forKey: "proxyPort"))
        }
    }

    private func cancelInFlightNotMatching(sites updated: [ProbeSite], proxy: ProxyMode? = nil) {
        for (siteID, entry) in Array(inFlightTasks) {
            let stillMatches: Bool
            if let site = updated.first(where: { $0.id == siteID && $0.isEnabled }),
               site.url == entry.context.url,
               site.routePolicy == entry.context.routePolicy {
                if let proxy, site.routePolicy == .proxy {
                    switch (proxy, entry.context.proxyConfiguration) {
                    case (.disabled, .direct):
                        stillMatches = true
                    case (.manual(let rawHost, let port), .httpProxy(let h, let p)):
                        stillMatches = rawHost.trimmingCharacters(in: .whitespacesAndNewlines) == h && port == p
                    case (.manual, .invalidManual):
                        stillMatches = !NetworkProber.validProxySettings(
                            manual: true,
                            host: defaults.string(forKey: "proxyHost") ?? "",
                            port: String(defaults.integer(forKey: "proxyPort"))
                        )
                    case (.systemAuto, .systemDefault), (.systemAuto, .httpProxy), (.systemAuto, .socksProxy):
                        stillMatches = true
                    default:
                        stillMatches = false
                    }
                } else {
                    stillMatches = true
                }
            } else {
                stillMatches = false
            }

            if !stillMatches {
                entry.task.cancel()
                inFlightTasks.removeValue(forKey: siteID)
                hasRecordedInitialBySite.remove(siteID)
                lastRecordAtBySite.removeValue(forKey: siteID)
            }
        }
        busy = !inFlightTasks.isEmpty
    }

    @discardableResult
    private func pruneReadingsToMatch(sites updated: [ProbeSite]) -> Bool {
        let enabledIDs = Set(updated.filter(\.isEnabled).map(\.id))
        committedContexts = committedContexts.filter { enabledIDs.contains($0.key) }
        hasRecordedInitialBySite = hasRecordedInitialBySite.filter { enabledIDs.contains($0) }
        lastRecordAtBySite = lastRecordAtBySite.filter { enabledIDs.contains($0.key) }

        var nextReadings: [SiteReading] = []
        nextReadings.reserveCapacity(updated.count)
        for site in updated where site.isEnabled {
            if let existing = readings.first(where: { $0.site.id == site.id }),
               existing.site.isEnabled,
               existing.site.url == site.url,
               existing.site.routePolicy == site.routePolicy {
                nextReadings.append(existing.updating(site: site))
            } else {
                committedContexts.removeValue(forKey: site.id)
                hasRecordedInitialBySite.remove(site.id)
                lastRecordAtBySite.removeValue(forKey: site.id)
                nextReadings.append(SiteReading(site: site, target: "探测中", measurement: nil))
            }
        }
        let changed = nextReadings != readings
        if changed {
            readings = nextReadings
        }
        return changed
    }

    private func upsertReading(_ reading: SiteReading) {
        var byID: [String: SiteReading] = Dictionary(
            uniqueKeysWithValues: readings.map { ($0.site.id, $0) }
        )
        byID[reading.site.id] = reading
        readings = sites.filter(\.isEnabled).map { site in
            byID[site.id] ?? SiteReading(site: site, target: "探测中", measurement: nil)
        }
    }

    func applyUpdatedSites(_ updated: [ProbeSite]) {
        sites = updated
        cancelInFlightNotMatching(sites: updated, proxy: currentProxyMode())
        pruneReadingsToMatch(sites: updated)
        if canQueryHistory { loadChart() }
        onUpdate?()
        if isStarted || hasTriggeredProbe {
            scheduleProbes(manual: false, wake: false)
        }
    }

    func start() {
        stop()
        isStarted = true
        do { _ = try ensureHistory() } catch { historyFailure("open", error) }
        sites = ProbeSiteStore.loadSites(defaults: defaults)
        refresh()
        probeTimer = repeatEvery(NetworkProber.probeIntervalSeconds) { self.refresh() }
        pruneTimer = repeatEvery(3600) {
            Task {
                do { try await self.history?.prune() } catch { self.historyFailure("prune", error) }
            }
        }
    }

    func stop() {
        isStarted = false
        hasTriggeredProbe = false
        scheduleEpoch &+= 1
        probeTimer?.invalidate()
        probeTimer = nil
        pruneTimer?.invalidate()
        pruneTimer = nil
        scheduleTask?.cancel()
        scheduleTask = nil
        for (_, entry) in inFlightTasks {
            entry.task.cancel()
        }
        inFlightTasks.removeAll()
        busy = false
        cancelGatewayProbe()
        chartReloadTask?.cancel()
        chartReloadTask = nil
    }

    func handleWake() {
        metrics.resetAfterWake()
        refresh(manual: true, wake: true)
    }

    private func ensureHistory() throws -> HistoryStore {
        let store = try history ?? HistoryStore()
        history = store
        // 槽位分配要避开库内旧历史，只能在打开历史库之后迁移；已迁移过时只核对槽位下限。
        ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: store.highestSlotAtOpen)
        return store
    }

    @discardableResult
    func repeatEvery(_ interval: Double, action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in action() }
        }
        timer.fireDate = Date().addingTimeInterval(interval)
        timer.tolerance = interval * 0.05
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    func refresh(manual: Bool = false, wake: Bool = false) {
        scheduleProbes(manual: manual, wake: wake)
        scheduleGatewayProbe(manual: manual, wake: wake)
        advanceStaleChart()
    }

    private func cancelGatewayProbe() {
        gatewayToken &+= 1
        gatewayTask?.cancel()
        gatewayTask = nil
    }

    /// 网关独立单飞：常规拍遇到在途探测就跳过，手动与唤醒取代旧探测。不等待也不阻塞 HTTP 站点。
    private func scheduleGatewayProbe(manual: Bool, wake: Bool) {
        if manual || wake { cancelGatewayProbe() }
        guard gatewayTask == nil else { return }
        if wake { gatewayReading = .pending }
        gatewayToken &+= 1
        let token = gatewayToken
        gatewayTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let result = await self.gatewayProber.probe(manual: manual, wake: wake)
            guard self.gatewayToken == token else { return }
            self.gatewayTask = nil
            let reading = result?.reading ?? .pending
            if self.gatewayReading != reading {
                self.gatewayReading = reading
                self.onUpdate?()
            }
            guard let measurement = result?.history else { return }
            do {
                let store = try self.ensureHistory()
                try await store.record(slots: [(GatewayReading.storageSlot, measurement)])
                self.chartDataChanged(in: .gateway)
            } catch {
                self.historyFailure(self.history == nil ? "open" : "record", error)
            }
        }
    }

    private func scheduleProbes(manual: Bool, wake: Bool) {
        hasTriggeredProbe = true

        let activeSites = ProbeSiteStore.loadSites(defaults: defaults)
        if sites != activeSites {
            sites = activeSites
        }
        let proxy = currentProxyMode()

        if wake {
            for (_, entry) in inFlightTasks {
                entry.task.cancel()
            }
            inFlightTasks.removeAll()
            committedContexts.removeAll()
            hasRecordedInitialBySite.removeAll()
            lastRecordAtBySite.removeAll()
            readings = Self.placeholderReadings(for: activeSites)
            onUpdate?()
        } else if manual {
            for (_, entry) in inFlightTasks {
                entry.task.cancel()
            }
            inFlightTasks.removeAll()
            if pruneReadingsToMatch(sites: activeSites) {
                onUpdate?()
            }
        } else {
            cancelInFlightNotMatching(sites: activeSites, proxy: proxy)
            if pruneReadingsToMatch(sites: activeSites) {
                onUpdate?()
            }
        }
        busy = !inFlightTasks.isEmpty

        scheduleTask?.cancel()
        let capturedScheduleEpoch = scheduleEpoch
        scheduleTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.scheduleEpoch == capturedScheduleEpoch else { return }
            let prepared = await self.prober.prepareTick(
                sites: activeSites,
                proxy: proxy,
                forceRestartAll: manual || wake,
                wake: wake
            )
            guard !Task.isCancelled, self.scheduleEpoch == capturedScheduleEpoch else { return }
            if prepared.didResetForWakeOrGap {
                for (_, entry) in self.inFlightTasks {
                    entry.task.cancel()
                }
                self.inFlightTasks.removeAll()
                self.committedContexts.removeAll()
                self.hasRecordedInitialBySite.removeAll()
                self.lastRecordAtBySite.removeAll()
                self.readings = Self.placeholderReadings(for: self.sites)
                self.onUpdate?()
            }

            // 清理与最新代次/配置签名不一致的旧在途任务
            for (siteID, entry) in Array(self.inFlightTasks) {
                if !prepared.activeSiteIDs.contains(siteID)
                    || entry.epoch != prepared.epoch
                    || entry.generation != prepared.generations[siteID]
                    || entry.context != prepared.contexts[siteID] {
                    entry.task.cancel()
                    self.inFlightTasks.removeValue(forKey: siteID)
                }
            }

            // 按站点同步 committedContexts：一旦完整配置签名（含 .systemAuto 底层 HTTP/SOCKS 变更）与先前不一致，
            // 立即将该站读数重置为「探测中」占位并清空首条落库标记，随后触发 onUpdate?()
            self.committedContexts = self.committedContexts.filter { prepared.activeSiteIDs.contains($0.key) }
            self.hasRecordedInitialBySite = self.hasRecordedInitialBySite.filter { prepared.activeSiteIDs.contains($0) }
            self.lastRecordAtBySite = self.lastRecordAtBySite.filter { prepared.activeSiteIDs.contains($0.key) }

            let existingByID = Dictionary(uniqueKeysWithValues: self.readings.map { ($0.site.id, $0) })
            var nextReadings: [SiteReading] = []
            var didResetAnySiteContext = false
            for site in self.sites where site.isEnabled {
                if let latestCtx = prepared.contexts[site.id],
                   site.url == latestCtx.url,
                   site.routePolicy == latestCtx.routePolicy {
                    if self.committedContexts[site.id] != latestCtx {
                        if self.committedContexts[site.id] != nil || existingByID[site.id]?.measurement != nil {
                            didResetAnySiteContext = true
                        }
                        self.committedContexts[site.id] = latestCtx
                        self.hasRecordedInitialBySite.remove(site.id)
                        self.lastRecordAtBySite.removeValue(forKey: site.id)
                        nextReadings.append(SiteReading(site: site, target: "探测中", measurement: nil))
                    } else if let existing = existingByID[site.id] {
                        nextReadings.append(existing.updating(site: site))
                    } else {
                        nextReadings.append(SiteReading(site: site, target: "探测中", measurement: nil))
                    }
                } else {
                    nextReadings.append(SiteReading(site: site, target: "探测中", measurement: nil))
                }
            }
            // 限流状态以探测器为准：唤醒重置后仍需显示，到期后随下一次探测清除。
            nextReadings = nextReadings.map { reading in
                guard let until = prepared.rateLimitedUntil[reading.id] else { return reading }
                return SiteReading(site: reading.site, target: reading.target, measurement: nil, rateLimitedUntil: until)
            }
            if nextReadings != self.readings || didResetAnySiteContext {
                self.readings = nextReadings
                self.onUpdate?()
            }

            for dispatch in prepared.dispatches {
                guard self.currentProxyMode() == proxy,
                      let currentSite = self.sites.first(where: { $0.id == dispatch.site.id && $0.isEnabled }),
                      currentSite.url == dispatch.context.url,
                      currentSite.routePolicy == dispatch.context.routePolicy else {
                    continue
                }
                if let existing = self.inFlightTasks[dispatch.site.id],
                   existing.epoch == dispatch.epoch,
                   existing.generation == dispatch.generation,
                   existing.context == dispatch.context {
                    // 慢站上一拍同代次探测仍在途：仅跳过该慢站自己的重叠拍，绝不阻塞其他快站
                    continue
                }

                self.nextTaskToken &+= 1
                let token = self.nextTaskToken
                let startedAt = Date()
                let forceRecord = manual || wake
                let siteTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    let report = await self.prober.runSingleProbe(dispatch)
                    guard !Task.isCancelled, self.scheduleEpoch == capturedScheduleEpoch else { return }
                    guard self.inFlightTasks[dispatch.site.id]?.token == token,
                          self.currentProxyMode() == proxy,
                          let activeSite = self.sites.first(where: { $0.id == dispatch.site.id && $0.isEnabled }),
                          activeSite.url == dispatch.context.url,
                          activeSite.routePolicy == dispatch.context.routePolicy else {
                        if self.inFlightTasks[dispatch.site.id]?.token == token {
                            self.inFlightTasks.removeValue(forKey: dispatch.site.id)
                            self.busy = !self.inFlightTasks.isEmpty
                        }
                        return
                    }

                    let now = Date()
                    let shouldRecord = NetworkProber.shouldRecordHistory(
                        manual: forceRecord,
                        wake: wake,
                        hasRecordedInitial: self.hasRecordedInitialBySite.contains(dispatch.site.id),
                        now: now,
                        lastRecordAt: self.lastRecordAtBySite[dispatch.site.id] ?? .distantPast
                    )

                    let commitResult = await self.prober.commitSiteProbe(
                        dispatch,
                        report: report,
                        startedAt: startedAt,
                        wake: wake,
                        shouldDrainHistory: shouldRecord
                    )
                    let stillOwned = (self.inFlightTasks[dispatch.site.id]?.token == token)
                    if stillOwned {
                        self.inFlightTasks.removeValue(forKey: dispatch.site.id)
                        self.busy = !self.inFlightTasks.isEmpty
                    }
                    guard !Task.isCancelled, self.scheduleEpoch == capturedScheduleEpoch else { return }

                    switch commitResult {
                    case .interruptedBySleep:
                        guard stillOwned else { return }
                        self.refresh(manual: true, wake: true)
                    case .stale:
                        guard stillOwned else { return }
                        self.committedContexts.removeValue(forKey: dispatch.site.id)
                        self.hasRecordedInitialBySite.remove(dispatch.site.id)
                        self.lastRecordAtBySite.removeValue(forKey: dispatch.site.id)
                        if let latestSite = self.sites.first(where: { $0.id == dispatch.site.id && $0.isEnabled }) {
                            let previous = self.reading(for: dispatch.site.id)
                            let placeholder = SiteReading(site: latestSite, target: "探测中", measurement: nil)
                            self.upsertReading(placeholder)
                            if previous != placeholder {
                                self.onUpdate?()
                            }
                        }
                        return
                    case .committed(let liveReading, let historyReading):
                        guard stillOwned,
                              self.currentProxyMode() == proxy,
                              self.committedContexts[dispatch.site.id] == dispatch.context,
                              let latestSite = self.sites.first(where: { $0.id == dispatch.site.id && $0.isEnabled }),
                              latestSite.url == dispatch.context.url,
                              latestSite.routePolicy == dispatch.context.routePolicy else {
                            return
                        }
                        self.upsertReading(liveReading.updating(site: latestSite))
                        self.onUpdate?()

                        if let historyReading {
                            self.hasRecordedInitialBySite.insert(dispatch.site.id)
                            self.lastRecordAtBySite[dispatch.site.id] = now
                            do {
                                let store = try self.ensureHistory()
                                // 打开历史库可能刚完成迁移，槽位以最新配置为准。
                                let slotSite = ProbeSiteStore.loadSites(defaults: self.defaults)
                                    .first { $0.id == latestSite.id } ?? latestSite
                                try await store.record([historyReading.updating(site: slotSite)], at: now)
                                self.chartDataChanged(in: latestSite.layer)
                            } catch {
                                self.historyFailure(self.history == nil ? "open" : "record", error)
                            }
                        }
                    }
                }

                self.inFlightTasks[dispatch.site.id] = InFlightProbe(
                    token: token,
                    context: dispatch.context,
                    generation: dispatch.generation,
                    epoch: dispatch.epoch,
                    task: siteTask
                )
            }
            self.busy = !self.inFlightTasks.isEmpty
        }
    }

    private func historyFailure(_ operation: String, _ error: Error) {
        let code = (error as? HistoryStore.Failure)?.code ?? Int32((error as NSError).code)
        NSLog("module=NanoParrot component=history operation=%@ status=failed code=%d", operation, code)
        historyError = true
    }

    /// 略长于约 15 秒的落库节奏，正常落库时由落库触发刷新，不会重复查询。
    static let chartStaleInterval: TimeInterval = 16

    /// 当前层没有新记录（无网关、整层限流等）时也要推进时间窗，否则旧样本会一直留在图表和统计里。
    private func advanceStaleChart() {
        let elapsed = chartNow().timeIntervalSince(chartLoadedAt)
        guard elapsed >= Self.chartStaleInterval || elapsed < 0 else { return }
        chartDataChanged(in: selectedLayer)
    }

    /// 同层站点几乎同时落库，合并成一次图表刷新。
    private func chartDataChanged(in layer: Layer) {
        guard visible, layer == selectedLayer, chartReloadTask == nil else { return }
        chartReloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !Task.isCancelled else { return }
            self.chartReloadTask = nil
            self.loadChart()
        }
    }

    /// 弹窗打开时先定位到告警站点；切层已触发加载时不再重复查询。
    func loadChartForOpening() {
        let request = chartRequest
        if let culpritID = NetworkVerdict(readings, system: nil).culpritSiteID {
            focus(siteID: culpritID)
        }
        if chartRequest == request { loadChart() }
    }

    func loadChart() {
        chartRequest += 1
        let request = chartRequest
        let targetWindow = window
        let layer = selectedLayer
        let now = chartNow()
        chartLoadedAt = now
        Task {
            do {
                let store = try ensureHistory()
                let slots = layer == .gateway
                    ? [GatewayReading.storageSlot] : enabledSites(in: layer).map(\.storageSlot)
                let data = try await store.series(slots: slots, window: targetWindow, now: now)
                guard chartRequest == request else { return }
                series = data
                end = now
                historyError = false
            } catch {
                guard chartRequest == request else { return }
                historyFailure(history == nil ? "open" : "query", error)
            }
        }
    }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    private let monitor = Monitor()
    private let shortcuts = AppShortcutManager()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private lazy var settingsWindow = SettingsWindowController(model: monitor, shortcuts: shortcuts) { [weak self] in
        self?.closePopover()
        self?.activateApp()
    }
    private let healthyFrames = AppDelegate.nodFrames(.healthy)
    private let warningFrames = AppDelegate.nodFrames(.warning)
    private let criticalFrames = AppDelegate.nodFrames(.critical)
    private let blinkFrames = AppDelegate.nodFrames(.healthy, blink: true)
    private var animator = NodAnimator(now: ProcessInfo.processInfo.systemUptime)
    private var animation: Timer?
    private var checkingUpdate = false
    private lazy var installer = UpdateInstallCoordinator(
        publish: { [monitor] in monitor.updateState = $0 },
        install: { update, onProgress in
            let environment = SelfUpdater.ExecutionEnvironment(
                targetAppURL: Bundle.main.bundleURL,
                currentVersion: UpdateChecker.bundleVersion(),
                terminateApp: { @MainActor in NSApp.terminate(nil) }
            )
            let handoff = try await SelfUpdater.performUpdate(
                update: update, environment: environment, onProgress: onProgress
            )
            await SelfUpdater.waitForHandoffToSettle(handoff)
        }
    )
    private var sigtermSource: DispatchSourceSignal?
    private var wakeObserver: NSObjectProtocol?
    private var globalClickMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        SelfUpdater.scheduleStartupCleanup()
        NSApp.mainMenu = SettingsMenu.make()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: PopoverView(model: monitor, shortcuts: shortcuts))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = controller
        PopoverSizeSync.sync(controller: controller, popover: popover)
        monitor.onUpdate = { [weak self] in self?.syncStatus() }
        monitor.onContentSizeChange = { [weak self] size in self?.syncPopoverSize(preferred: size) }
        monitor.onOpenSettings = { [weak self] tab in self?.settingsWindow.show(tab) }
        monitor.onCheckForUpdates = { [weak self] in self?.checkForUpdatesManually() }
        monitor.onInstallUpdate = { [weak self] update in self?.startSelfUpdate(update, fromModalAlert: false) }
        monitor.onOpenUpdateURL = { [weak self] url in self?.openValidatedReleaseURL(url) }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.monitor.handleWake() }
        }
        monitor.metrics.sample(publish: false, recordAlert: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.monitor.metrics.sample(publish: self.monitor.visible, recordAlert: false)
            self.preemptAnimationIfNeeded()
        }
        monitor.repeatEvery(1) {
            self.monitor.metrics.sample(publish: self.monitor.visible, recordAlert: true)
            self.syncStatus()
            self.preemptAnimationIfNeeded()
        }
        monitor.start()
        shortcuts.start()
        syncStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkForUpdatesIfNeeded() }
        monitor.repeatEvery(86_400) { self.checkForUpdatesIfNeeded() }
    }

    /// 关闭设置窗口后继续常驻菜单栏。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        shortcuts.stop()
    }

    private func installSignalHandlers() {
        sigtermSource = MainRunLoop.onSIGTERM { NSApp.terminate(nil) }
    }

    private func openValidatedReleaseURL(_ url: URL) {
        guard let valid = UpdateChecker.validatedReleaseURL(url.absoluteString) else { return }
        NSWorkspace.shared.open(valid)
    }

    private func checkForUpdatesIfNeeded() {
        guard !checkingUpdate, !installer.isUpdating, UpdateChecker.shouldCheck() else { return }
        guard let current = UpdateChecker.bundleVersion() else { return }
        checkingUpdate = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let update = await UpdateChecker.fetchAvailableUpdate(current: current) else {
                self.checkingUpdate = false
                return
            }
            MainRunLoop.present { [weak self] in
                guard let self else { return }
                defer { self.checkingUpdate = false }
                let now = Date()
                guard !self.installer.isUpdating,
                      UpdateChecker.shouldCheck(now: now),
                      let url = UpdateChecker.validatedReleaseURL(update.url.absoluteString) else { return }
                UpdateChecker.recordPrompt(at: now)
                let canInstall = update.canSelfUpdate && SelfUpdater.canSelfUpdate()
                self.monitor.updateState = .available(update, canSelfUpdate: canInstall)
                if self.popover.isShown { self.closePopover() }
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "发现 NanoParrot 新版本 v\(update.version)"
                if canInstall {
                    alert.informativeText = "当前版本 v\(current)。点击「立即更新并重启」将下载安装包并校验 Ed25519 签名后自动替换重启。（每 30 天最多提醒一次）"
                    alert.addButton(withTitle: "立即更新并重启")
                    alert.addButton(withTitle: "前往下载页")
                    alert.addButton(withTitle: "稍后")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn:
                        self.startSelfUpdate(update, fromModalAlert: true)
                    case .alertSecondButtonReturn:
                        NSWorkspace.shared.open(url)
                    default:
                        break
                    }
                } else {
                    alert.informativeText = "当前版本 v\(current)，可前往 GitHub Release 下载最新安装包。（每 30 天最多提醒一次）"
                    alert.addButton(withTitle: "前往下载页")
                    alert.addButton(withTitle: "稍后")
                    if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
                }
            }
        }
    }

    private func checkForUpdatesManually() {
        guard !checkingUpdate, !installer.isUpdating, UpdateChecker.shouldCheck(ignoreCooldown: true) else { return }
        checkingUpdate = true
        monitor.updateState = .checking
        let current = UpdateChecker.currentVersion()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await UpdateChecker.fetchUpdateOutcome(current: current)
            self.checkingUpdate = false
            guard !self.installer.isUpdating else { return }
            switch outcome {
            case .upToDate:
                self.monitor.updateState = .upToDate
            case .updateAvailable(let update):
                let canInstall = update.canSelfUpdate && SelfUpdater.canSelfUpdate()
                self.monitor.updateState = .available(update, canSelfUpdate: canInstall)
            case .failed:
                self.monitor.updateState = .failed("检查更新失败，请稍后重试", fallbackURL: nil)
            }
        }
    }

    private func startSelfUpdate(_ update: AvailableUpdate, fromModalAlert: Bool) {
        guard !installer.isUpdating else { return }
        guard SelfUpdater.canSelfUpdate() else {
            let failure = SelfUpdater.Failure.unreadableCurrentVersion
            monitor.updateState = .failed(failure.localizedDescription, fallbackURL: update.url, retryUpdate: update)
            if fromModalAlert {
                presentUpdateFailureAlert(failure: failure, fallbackURL: update.url)
            }
            return
        }
        installer.start(update) { [weak self] failure in
            if fromModalAlert || failure.isPermissionDenied {
                self?.presentUpdateFailureAlert(failure: failure, fallbackURL: update.url)
            }
        }
    }

    private func presentUpdateFailureAlert(failure: SelfUpdater.Failure, fallbackURL: URL) {
        MainRunLoop.present { [weak self] in
            guard let self else { return }
            if self.popover.isShown { self.closePopover() }
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            if failure.isPermissionDenied {
                alert.messageText = "无法自动替换 NanoParrot"
                alert.informativeText = "\(failure.localizedDescription)。当前应用会继续运行；可点击「前往下载页」下载 .pkg 安装包更新，或在「系统设置 → 隐私与安全性 → App 管理」中授权 NanoParrot 后，在弹窗「设置 → 软件更新」点击「重试」。"
            } else {
                alert.messageText = "自动更新失败"
                alert.informativeText = "\(failure.localizedDescription)。当前应用会继续运行，可在弹窗「设置 → 软件更新」点击「重试」，或点击「前往下载页」手动下载 .pkg 安装包。"
            }
            alert.addButton(withTitle: "前往下载页")
            alert.addButton(withTitle: "关闭")
            if alert.runModal() == .alertFirstButtonReturn {
                self.openValidatedReleaseURL(fallbackURL)
            }
        }
    }

    private static func nodFrames(_ severity: Severity, blink: Bool = false) -> [NSImage] {
        (0..<SystemMetrics.nodFrameCount).map { ParrotIconRenderer.image(frame: $0, severity: severity, blink: blink) }
    }

    private func preemptAnimationIfNeeded() {
        guard let delay = animator.preempt(now: ProcessInfo.processInfo.systemUptime, cpu: monitor.metrics.cpu)
        else { return }
        if delay <= 0 { animate() } else { scheduleAnimation(after: delay) }
    }

    private func updateTitle(system: SystemAlert?) {
        guard let button = item.button else { return }
        let mode = DisplayMode(rawValue: UserDefaults.standard.string(forKey: "display") ?? "") ?? .iconOnlyAlertOnIssue
        let title = mode.title(monitor.readings, download: monitor.metrics.download, system: system)
        let position: NSControl.ImagePosition = title.isEmpty ? .imageOnly : .imageLeading
        if button.title != title { button.title = title }
        if button.imagePosition != position { button.imagePosition = position }
    }

    private func syncStatus() {
        let system = monitor.metrics.systemAlert
        let status = NetworkStatus(monitor.readings, gateway: monitor.gatewayReading, system: system)
        updateTitle(system: system)
        if item.button?.toolTip != status.tooltip { item.button?.toolTip = status.tooltip }
        if animator.setSeverity(status.verdict.severity) { showFrame() }
        // 定时器从未启动或意外失效时在此恢复。
        if animation?.isValid != true { animate() }
    }

    private func showFrame() {
        let frames = switch animator.severity {
        case .critical: criticalFrames
        case .warning: warningFrames
        case .healthy, nil: animator.showingBlink ? blinkFrames : healthyFrames
        }
        item.button?.image = frames[animator.frame]
    }

    @objc private func animate() {
        let delay = animator.advance(now: ProcessInfo.processInfo.systemUptime, cpu: monitor.metrics.cpu)
        showFrame()
        scheduleAnimation(after: delay)
    }

    private func scheduleAnimation(after delay: TimeInterval) {
        animation?.invalidate()
        let timer = Timer(timeInterval: delay, target: self, selector: #selector(animate), userInfo: nil, repeats: false)
        timer.tolerance = min(0.05, delay * 0.1)
        animation = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func toggle() {
        if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = item.button, !popover.isShown else { return }
        removePopoverMonitors()
        monitor.visible = true
        monitor.metrics.onPopoverOpened()
        monitor.loadChartForOpening()
        syncPopoverSize()
        activateApp()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        syncPopoverSize()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                let mouse = NSEvent.mouseLocation
                if !NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(mouse) }) {
                    self.closePopover()
                }
            }
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown, !NSApp.isActive else { return }
                self.closePopover()
            }
        }
    }

    private func activateApp() {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
    }

    private func closePopover() {
        removePopoverMonitors()
        monitor.visible = false
        monitor.metrics.onPopoverClosed()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    private func syncPopoverSize(preferred: CGSize? = nil) {
        guard let controller = popover.contentViewController else { return }
        PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: preferred)
    }

    private func removePopoverMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !popover.isShown { showPopover() }
        return true
    }

    func popoverDidClose(_ notification: Notification) {
        removePopoverMonitors()
        monitor.visible = false
        monitor.metrics.onPopoverClosed()
    }
}
