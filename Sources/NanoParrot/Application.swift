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
    case failed(String, fallbackURL: URL?)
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
        let target = (candidate.width > 0 && candidate.height > 0) ? candidate : fitting
        guard target.width > 0, target.height > 0 else { return }
        if controller.preferredContentSize != target {
            controller.preferredContentSize = target
        }
        if popover.contentSize != target {
            popover.contentSize = target
        }
    }
}

@MainActor
final class Monitor: ObservableObject {
    let metrics: LiveMetrics
    let defaults: UserDefaults
    @Published var sites: [ProbeSite]
    @Published var readings: [SiteReading] = []
    @Published var busy = false
    @Published var historyError = false
    @Published var buckets: [Bucket] = []
    @Published var end = Date()
    @Published var selectedSiteID: String {
        didSet {
            if oldValue != selectedSiteID, canQueryHistory {
                loadChart()
            }
        }
    }
    @Published var window = HistoryWindow.quarter {
        didSet {
            if oldValue != window, canQueryHistory {
                loadChart()
            }
        }
    }
    @Published var updateState: UpdateUIState = .idle
    var visible = false
    var onUpdate: (() -> Void)?
    var onContentSizeChange: ((CGSize) -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onInstallUpdate: ((AvailableUpdate) -> Void)?
    var onOpenUpdateURL: ((URL) -> Void)?
    private let prober: NetworkProber
    private var history: HistoryStore?
    private var isStarted = false
    private var chartRequest = 0
    private var probeGeneration = 0
    private var pendingManualRefresh = false
    private var pendingWakeRefresh = false
    private var hasRecordedInitial = false
    private var lastRecordAt = Date.distantPast

    init(
        metrics: LiveMetrics? = nil,
        defaults: UserDefaults = .standard,
        prober: NetworkProber = NetworkProber(),
        history: HistoryStore? = nil
    ) {
        self.metrics = metrics ?? LiveMetrics()
        self.defaults = defaults
        self.prober = prober
        self.history = history
        let loaded = ProbeSiteStore.loadSites(defaults: defaults)
        self.sites = loaded
        self.selectedSiteID = loaded.first(where: \.isEnabled)?.id ?? ProbeSite.defaultSites[0].id
    }

    private var canQueryHistory: Bool {
        isStarted || visible || history != nil
    }

    var enabledSites: [ProbeSite] {
        let active = sites.filter(\.isEnabled)
        return active.isEmpty ? ProbeSite.defaultSites : active
    }

    var selectedSite: ProbeSite {
        if let matched = sites.first(where: { $0.id == selectedSiteID && $0.isEnabled }) {
            return matched
        }
        return enabledSites[0]
    }

    func reading(for siteID: String) -> SiteReading? {
        readings.first(where: { $0.site.id == siteID })
    }

    func applyUpdatedSites(_ updated: [ProbeSite]) {
        sites = updated
        if !updated.contains(where: { $0.id == selectedSiteID && $0.isEnabled }) {
            selectedSiteID = enabledSites[0].id
        } else if canQueryHistory {
            loadChart()
        }
        readings = readings.filter { item in
            updated.contains(where: { $0.id == item.site.id && $0.isEnabled })
        }
        onUpdate?()
        if isStarted {
            refresh(manual: true)
        }
    }

    func start() {
        isStarted = true
        sites = ProbeSiteStore.loadSites(defaults: defaults)
        if !sites.contains(where: { $0.id == selectedSiteID && $0.isEnabled }) {
            selectedSiteID = enabledSites[0].id
        }
        do { _ = try ensureHistory() } catch { historyFailure("open", error) }
        refresh()
        repeatEvery(NetworkProber.probeIntervalSeconds) { self.refresh() }
        repeatEvery(3600) {
            Task {
                do { try await self.history?.prune() } catch { self.historyFailure("prune", error) }
            }
        }
    }

    func handleWake() {
        probeGeneration &+= 1
        metrics.resetAfterWake()
        refresh(manual: true, wake: true)
    }

    private func ensureHistory() throws -> HistoryStore {
        if let history { return history }
        let store = try HistoryStore()
        history = store
        return store
    }

    func repeatEvery(_ interval: Double, action: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in action() }
        }
        timer.fireDate = Date().addingTimeInterval(interval)
        timer.tolerance = interval * 0.05
        RunLoop.main.add(timer, forMode: .common)
    }

    func refresh(manual: Bool = false, wake: Bool = false) {
        guard !busy else {
            if wake { pendingWakeRefresh = true }
            else if manual { pendingManualRefresh = true }
            return
        }
        busy = true
        let activeSites = ProbeSiteStore.loadSites(defaults: defaults)
        if sites != activeSites {
            sites = activeSites
            if !activeSites.contains(where: { $0.id == selectedSiteID && $0.isEnabled }) {
                selectedSiteID = enabledSites[0].id
            }
        }
        let choice = ProxyChoice(rawValue: defaults.string(forKey: "proxyMode") ?? "") ?? .systemAuto
        let proxy: ProxyMode = switch choice {
        case .systemAuto: .systemAuto
        case .disabled: .disabled
        case .manual: .manual(defaults.string(forKey: "proxyHost") ?? "", defaults.integer(forKey: "proxyPort"))
        }
        let generation = probeGeneration
        let startedAt = Date()
        Task {
            let sampled = await prober.probe(
                sites: activeSites,
                proxy: proxy,
                refresh: manual || wake,
                wake: wake
            )
            let now = Date()
            if NetworkProber.isProbeInterruptedBySleep(
                generation: generation,
                currentGeneration: probeGeneration,
                wake: wake,
                startedAt: startedAt,
                now: now
            ) {
                await prober.discardPendingInterval()
                busy = false
                pendingWakeRefresh = false
                pendingManualRefresh = false
                refresh(manual: true, wake: true)
                return
            }
            readings = sampled
            onUpdate?()
            let shouldRecord = NetworkProber.shouldRecordHistory(
                manual: manual,
                wake: wake,
                hasRecordedInitial: hasRecordedInitial,
                now: now,
                lastRecordAt: lastRecordAt
            )
            if shouldRecord {
                hasRecordedInitial = true
                lastRecordAt = now
                let drained = await prober.drainIntervalReadings()
                let payload = drained.isEmpty ? readings : drained
                do {
                    let store = try ensureHistory()
                    try await store.record(payload, at: now)
                } catch {
                    historyFailure(history == nil ? "open" : "record", error)
                }
            }
            busy = false
            if visible && shouldRecord { loadChart() }
            if pendingWakeRefresh {
                pendingWakeRefresh = false
                pendingManualRefresh = false
                refresh(manual: true, wake: true)
            } else if pendingManualRefresh {
                pendingManualRefresh = false
                refresh(manual: true)
            }
        }
    }

    private func historyFailure(_ operation: String, _ error: Error) {
        let code = (error as? HistoryStore.Failure)?.code ?? Int32((error as NSError).code)
        NSLog("module=NanoParrot component=history operation=%@ status=failed code=%d", operation, code)
        historyError = true
    }

    func loadChart() {
        chartRequest += 1
        let request = chartRequest
        let slot = selectedSite.storageSlot
        let targetWindow = window
        let now = Date()
        Task {
            do {
                let store = try ensureHistory()
                let data = try await store.buckets(slot: slot, window: targetWindow, now: now)
                guard chartRequest == request else { return }
                buckets = data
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
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let healthyFrames = AppDelegate.nodFrames(.healthy)
    private let warningFrames = AppDelegate.nodFrames(.warning)
    private let criticalFrames = AppDelegate.nodFrames(.critical)
    private let blinkFrames = AppDelegate.nodFrames(.healthy, blink: true)
    private var animator = NodAnimator(now: ProcessInfo.processInfo.systemUptime)
    private var animation: Timer?
    private var checkingUpdate = false
    private var isUpdating = false
    private var sigtermSource: DispatchSourceSignal?
    private var wakeObserver: NSObjectProtocol?
    private var globalClickMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        SelfUpdater.scheduleStartupCleanup()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: PopoverView(model: monitor))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = controller
        PopoverSizeSync.sync(controller: controller, popover: popover)
        monitor.onUpdate = { [weak self] in self?.syncStatus() }
        monitor.onContentSizeChange = { [weak self] size in self?.syncPopoverSize(preferred: size) }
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
        syncStatus()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkForUpdatesIfNeeded() }
        monitor.repeatEvery(86_400) { self.checkForUpdatesIfNeeded() }
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        sigtermSource = source
    }

    private func openValidatedReleaseURL(_ url: URL) {
        guard let valid = UpdateChecker.validatedReleaseURL(url.absoluteString) else { return }
        NSWorkspace.shared.open(valid)
    }

    private func checkForUpdatesIfNeeded() {
        guard !checkingUpdate, !isUpdating, UpdateChecker.shouldCheck() else { return }
        guard let current = UpdateChecker.bundleVersion() else { return }
        checkingUpdate = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let update = await UpdateChecker.fetchAvailableUpdate(current: current) else {
                self.checkingUpdate = false
                return
            }
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    defer { self.checkingUpdate = false }
                    let now = Date()
                    guard !self.isUpdating,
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
    }

    private func checkForUpdatesManually() {
        guard !checkingUpdate, !isUpdating, UpdateChecker.shouldCheck(ignoreCooldown: true) else { return }
        checkingUpdate = true
        monitor.updateState = .checking
        let current = UpdateChecker.currentVersion()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await UpdateChecker.fetchUpdateOutcome(current: current)
            self.checkingUpdate = false
            guard !self.isUpdating else { return }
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
        guard !isUpdating else { return }
        guard SelfUpdater.canSelfUpdate(), let current = UpdateChecker.bundleVersion() else {
            let failure = SelfUpdater.Failure.unreadableCurrentVersion
            monitor.updateState = .failed(failure.localizedDescription, fallbackURL: update.url)
            if fromModalAlert {
                presentUpdateFailureAlert(failure: failure, fallbackURL: update.url)
            }
            return
        }

        isUpdating = true
        monitor.updateState = .updating(SelfUpdater.Stage.downloading.statusText)
        let environment = SelfUpdater.ExecutionEnvironment(
            targetAppURL: Bundle.main.bundleURL,
            currentVersion: current,
            terminateApp: { @MainActor in
                NSApp.terminate(nil)
            }
        )

        let monitor = self.monitor
        Task { [weak self] in
            do {
                _ = try await SelfUpdater.performUpdate(update: update, environment: environment) { stage in
                    Task { @MainActor [weak monitor] in
                        monitor?.updateState = .updating(stage.statusText)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isUpdating = false
                    let failure = error as? SelfUpdater.Failure
                    let message = failure?.localizedDescription ?? "自动更新失败，请前往下载页"
                    self.monitor.updateState = .failed(message, fallbackURL: update.url)
                    NSLog(
                        "module=NanoParrot component=self_updater operation=update status=failed error=%@",
                        message
                    )
                    if fromModalAlert || failure?.isPermissionDenied == true {
                        self.presentUpdateFailureAlert(failure: failure, fallbackURL: update.url)
                    }
                }
            }
        }
    }

    private func presentUpdateFailureAlert(failure: SelfUpdater.Failure?, fallbackURL: URL) {
        if popover.isShown { closePopover() }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        if failure?.isPermissionDenied == true {
            alert.messageText = "无法自动替换 NanoParrot"
            alert.informativeText = "当前应用所在目录不可写，或被 macOS「App 管理」权限拦截。当前应用会继续运行；可点击「前往下载页」下载 .pkg 安装包更新，或在「系统设置 → 隐私与安全性 → App 管理」中授权 NanoParrot 后重试。"
        } else {
            alert.messageText = "自动更新失败"
            alert.informativeText = "\(failure?.localizedDescription ?? "更新过程中发生错误")。当前应用会继续运行，可点击「前往下载页」手动下载 .pkg 安装包。"
        }
        alert.addButton(withTitle: "前往下载页")
        alert.addButton(withTitle: "关闭")
        if alert.runModal() == .alertFirstButtonReturn {
            openValidatedReleaseURL(fallbackURL)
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
        let verdict = NetworkVerdict(monitor.readings, system: system)
        updateTitle(system: system)
        let tip = verdict.detail.isEmpty ? "NanoParrot" : verdict.detail
        if item.button?.toolTip != tip { item.button?.toolTip = tip }
        if animator.setSeverity(verdict.severity) { showFrame() }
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
        if let culpritID = NetworkVerdict(monitor.readings, system: monitor.metrics.systemAlert).culpritSiteID,
           monitor.selectedSiteID != culpritID {
            monitor.selectedSiteID = culpritID
        } else {
            monitor.loadChart()
        }
        syncPopoverSize()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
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
        if popover.isShown {
            DispatchQueue.main.async { [weak self, weak controller] in
                guard let self, let controller, self.popover.isShown else { return }
                PopoverSizeSync.sync(controller: controller, popover: self.popover)
            }
        }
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
