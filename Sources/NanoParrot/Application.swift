import AppKit
import SwiftUI
import NanoParrotCore

enum ProxyChoice: String, CaseIterable {
    case systemAuto = "自动", manual = "手动", disabled = "关闭"
}

@MainActor
final class LiveMetrics: ObservableObject {
    private(set) var current = SystemMetrics()
    private(set) var expandedMetrics: Set<String> = []
    private(set) var isPopoverVisible = false
    private var lastProcessSampleAt = -Double.infinity
    private var cpuWarmupTask: Task<Void, Never>?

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
        var sent = didSend
        func willMutate() {
            if !sent {
                objectWillChange.send()
                sent = true
            }
        }
        if targets.contains("disk") && current.secondsSinceLastDiskSample > 3 {
            willMutate()
            current.refreshDiskNow()
        }
        if targets.contains("cpu") || targets.contains("memory") {
            willMutate()
            sampleProcessesNow()
            if targets.contains("cpu") && !current.cpuProcessesReady {
                scheduleCPUWarmup()
            }
        }
    }

    private func sampleProcessesNow() {
        lastProcessSampleAt = ProcessInfo.processInfo.systemUptime
        var appNames: [Int32: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if app.processIdentifier > 0, let name = app.localizedName, !name.isEmpty {
                appNames[app.processIdentifier] = name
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
final class Monitor: ObservableObject {
    let metrics = LiveMetrics()
    @Published var readings: Samples = [:]
    @Published var busy = false
    @Published var historyError = false
    @Published var buckets: [Bucket] = []
    @Published var end = Date()
    @Published var layer = Layer.direct { didSet { loadChart() } }
    @Published var window = HistoryWindow.quarter { didSet { loadChart() } }
    var visible = false
    var onUpdate: (() -> Void)?
    private let prober = NetworkProber()
    private var history: HistoryStore?
    private var chartRequest = 0
    private var probeGeneration = 0
    private var pendingManualRefresh = false
    private var pendingWakeRefresh = false
    private var hasRecordedInitial = false
    private var lastRecordAt = Date.distantPast

    func start() {
        do { _ = try ensureHistory() } catch { historyFailure("open", error) }
        refresh()
        repeatEvery(3) { self.refresh() }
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
        let prefs = UserDefaults.standard
        let choice = ProxyChoice(rawValue: prefs.string(forKey: "proxyMode") ?? "") ?? .systemAuto
        let proxy: ProxyMode = switch choice {
        case .systemAuto: .systemAuto
        case .disabled: .disabled
        case .manual: .manual(prefs.string(forKey: "proxyHost") ?? "", prefs.integer(forKey: "proxyPort"))
        }
        let direct = prefs.string(forKey: "directHost") ?? NetworkProber.defaultHost
        let url = prefs.string(forKey: "probeURL") ?? NetworkProber.defaultURL
        let generation = probeGeneration
        let startedAt = Date()
        Task {
            let sampled = await prober.probe(
                direct: direct,
                proxy: proxy,
                url: url,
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
        let now = Date()
        Task {
            do {
                let store = try ensureHistory()
                let data = try await store.buckets(layer: layer, window: window, now: now)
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
    private let frames = (0..<SystemMetrics.nodFrameCount).map { ParrotIconRenderer.image(frame: $0, severity: .healthy) }
    private let blink = ParrotIconRenderer.image(frame: 0, severity: .healthy, blink: true)
    private let warning = ParrotIconRenderer.image(frame: 0, severity: .warning)
    private let critical = ParrotIconRenderer.image(frame: 0, severity: .critical)
    private var frame = 0
    private var nextBlink = Date().addingTimeInterval(5)
    private var lastFrameAt = Date.distantPast
    private var showingBlink = false
    private var animation: Timer?
    private var lastSeverity: Severity?
    private var checkingUpdate = false
    private var wakeObserver: NSObjectProtocol?
    private var globalClickMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: PopoverView(model: monitor))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = controller
        popover.contentSize = controller.view.fittingSize
        monitor.onUpdate = { [weak self] in self?.syncStatus() }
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

    private func checkForUpdatesIfNeeded() {
        guard !checkingUpdate, UpdateChecker.shouldCheck() else { return }
        checkingUpdate = true
        let current = UpdateChecker.currentVersion()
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
                    guard UpdateChecker.shouldCheck(now: now),
                          let url = UpdateChecker.validatedReleaseURL(update.url.absoluteString) else { return }
                    UpdateChecker.recordPrompt(at: now)
                    if self.popover.isShown { self.closePopover() }
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = "发现 NanoParrot 新版本 v\(update.version)"
                    alert.informativeText = "当前版本 v\(current)，可前往 GitHub Release 下载最新安装包。（每 30 天最多提醒一次）"
                    alert.addButton(withTitle: "前往下载")
                    alert.addButton(withTitle: "稍后")
                    if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
                }
            }
        }
    }

    private func preemptAnimationIfNeeded() {
        guard NetworkVerdict(monitor.readings, system: monitor.metrics.systemAlert).severity == .healthy,
              !showingBlink, let timer = animation, timer.isValid else { return }
        let now = Date()
        guard let delay = SystemMetrics.preemptedDelay(
            elapsed: now.timeIntervalSince(lastFrameAt),
            remaining: timer.fireDate.timeIntervalSince(now),
            targetInterval: 1 / SystemMetrics.fps(cpu: monitor.metrics.cpu)
        ) else { return }
        if delay <= 0 { timer.invalidate(); animate() }
        else { scheduleAnimation(after: delay, from: now) }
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
        guard verdict.severity != lastSeverity else { return }
        lastSeverity = verdict.severity
        animation?.invalidate()
        animation = nil
        showingBlink = false
        switch verdict.severity {
        case .critical: item.button?.image = critical
        case .warning: item.button?.image = warning
        case .healthy: animate()
        }
    }

    @objc private func animate() {
        let now = Date()
        let blinking = now >= nextBlink
        showingBlink = blinking
        lastFrameAt = now
        item.button?.image = blinking ? blink : frames[frame]
        if blinking { nextBlink = now.addingTimeInterval(.random(in: 5...10)) }
        else { frame = (frame + 1) % frames.count }
        let delay = blinking ? 0.11 : 1 / SystemMetrics.fps(cpu: monitor.metrics.cpu)
        scheduleAnimation(after: delay, from: now)
    }

    private func scheduleAnimation(after delay: Double, from now: Date) {
        animation?.invalidate()
        let timer = Timer(timeInterval: delay, target: self, selector: #selector(animate), userInfo: nil, repeats: false)
        timer.fireDate = now.addingTimeInterval(delay)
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
        if let culprit = NetworkVerdict(monitor.readings, system: monitor.metrics.systemAlert).culprit,
           monitor.layer != culprit {
            monitor.layer = culprit
        } else {
            monitor.loadChart()
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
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
