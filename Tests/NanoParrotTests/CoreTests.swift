import XCTest
import SQLite3
@testable import NanoParrotCore

final class CoreTests: XCTestCase {
    private var tempDefaultsSuites: [String] = []

    override func tearDown() {
        for suite in tempDefaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        tempDefaultsSuites.removeAll()
        super.tearDown()
    }

    func testPingAndRoute() {
        XCTAssertFalse(NetworkProber.validHost("-f"))
        XCTAssertFalse(NetworkProber.validHost("::1"))
        XCTAssertFalse(NetworkProber.validHost("2001:db8::1"))
        XCTAssertFalse(NetworkProber.validHost("example.org:8080"))
        XCTAssertTrue(NetworkProber.validHost("223.5.5.5"))
        XCTAssertTrue(NetworkProber.validProxySettings(
            manual: true,
            host: "\texample.org ",
            port: " 8080\n"
        ))
        XCTAssertTrue(NetworkProber.validProxySettings(manual: false))
        XCTAssertFalse(NetworkProber.validProxySettings(manual: true, host: " ::1 ", port: "8080"))
        XCTAssertFalse(NetworkProber.validProxySettings(manual: true, host: "example.org", port: "0"))
        XCTAssertFalse(NetworkProber.validProxySettings(manual: true, host: "example.org", port: "65536"))

        XCTAssertEqual(ProbeSite.validateName("  大陆 \n"), .success("大陆"))
        XCTAssertEqual(ProbeSite.validateName("   "), .failure(.invalidName))
        XCTAssertEqual(ProbeSite.validateName("1234567890123"), .failure(.invalidName))
        XCTAssertEqual(ProbeSite.validateURL("https://connect.rom.miui.com/generate_204"), .success("https://connect.rom.miui.com/generate_204"))
        XCTAssertEqual(ProbeSite.validateURL("http://[2606:4700:4700::1111]:8080/health"), .success("http://[2606:4700:4700::1111]:8080/health"))
        XCTAssertEqual(ProbeSite.validateURL("https://user:pass@example.com"), .failure(.credentialsNotAllowed))
        XCTAssertEqual(ProbeSite.validateURL("ftp://example.com"), .failure(.invalidScheme))
        XCTAssertEqual(ProbeSite.validateURL("https://example.com:70000"), .failure(.invalidPort))
    }

    func testRouteWallClockRefresh() async {
        final class ProbeMock: @unchecked Sendable {
            let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_700_000_000)
            var rtt: Double? = nil
            var calls = 0
        }
        let mock = ProbeMock()
        let prober = NetworkProber(
            now: { mock.lock.withLock { mock.now } },
            proxySettingsReader: { [:] },
            executor: { _ in
                mock.lock.withLock {
                    mock.calls += 1
                    return mock.rtt
                }
            }
        )
        let sites = Array(ProbeSite.defaultSites.prefix(3))
        func runTick(
            wake: Bool = false,
            drain: Bool = false,
            advanceBeforeCommit: TimeInterval = 0
        ) async -> (live: [SiteReading], drained: [SiteReading], sleepInterrupted: Bool) {
            let startedAt = mock.lock.withLock { mock.now }
            let tick = await prober.prepareTick(sites: sites, proxy: .disabled, wake: wake)
            var live: [SiteReading] = []
            var drained: [SiteReading] = []
            var interrupted = false
            for dispatch in tick.dispatches {
                let report = await prober.runSingleProbe(dispatch)
                if advanceBeforeCommit != 0 {
                    mock.lock.withLock { mock.now = startedAt.addingTimeInterval(advanceBeforeCommit) }
                }
                let result = await prober.commitSiteProbe(
                    dispatch,
                    report: report,
                    startedAt: startedAt,
                    wake: wake,
                    shouldDrainHistory: drain
                )
                switch result {
                case .committed(let l, let h):
                    live.append(l)
                    if let h { drained.append(h) }
                case .interruptedBySleep:
                    interrupted = true
                case .stale:
                    break
                }
            }
            return (live, drained, interrupted)
        }

        _ = await runTick()
        mock.lock.withLock { mock.now = mock.now.addingTimeInterval(2) }
        let secondFailed = await runTick().live
        XCTAssertEqual(mock.calls, 6) // 3 sites x 2 ticks
        XCTAssertEqual(secondFailed[0].measurement?.loss, 100)
        XCTAssertEqual(secondFailed[0].severity, .critical)

        // Advance >30s and restore healthy RTT -> stale failures cleared, 0% loss
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(35)
            mock.rtt = 15
            mock.calls = 0
        }
        let afterGap = await runTick().live
        XCTAssertEqual(mock.calls, 3)
        for reading in afterGap {
            XCTAssertEqual(reading.measurement?.loss, 0)
            XCTAssertEqual(reading.severity, .healthy)
        }

        // Inject 1 failure in normal 2s cycle (1/2 = 50% loss), then wake: true resets windows cleanly
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(2)
            mock.rtt = nil
            mock.calls = 0
        }
        let withDrop = await runTick().live
        XCTAssertEqual(mock.calls, 3)
        XCTAssertEqual(withDrop[0].measurement?.loss, 50)

        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(1)
            mock.rtt = 12
            mock.calls = 0
        }
        let afterWake = await runTick(wake: true).live
        XCTAssertEqual(mock.calls, 3)
        for reading in afterWake {
            XCTAssertEqual(reading.measurement?.loss, 0)
            XCTAssertEqual(reading.severity, .healthy)
        }

        // Sleep interruption during an in-flight probe discards buffered pre-sleep interval samples so they never leak into post-wake writes
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(2)
            mock.rtt = nil
        }
        _ = await runTick(drain: false)
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(2)
            mock.rtt = nil
        }
        let sleepRes = await runTick(drain: false, advanceBeforeCommit: 25)
        XCTAssertTrue(sleepRes.sleepInterrupted)
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(1)
            mock.rtt = 14
        }
        let cleanDrained = await runTick(drain: true).drained
        XCTAssertEqual(cleanDrained.count, 3)
        for reading in cleanDrained {
            XCTAssertEqual(reading.measurement?.loss, 0)
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(NetworkProber.shouldRecordHistory(
            manual: false, wake: false, hasRecordedInitial: false, now: t0, lastRecordAt: t0
        ))
        XCTAssertFalse(NetworkProber.shouldRecordHistory(
            manual: false, wake: false, hasRecordedInitial: true, now: t0.addingTimeInterval(14.4), lastRecordAt: t0
        ))
        XCTAssertTrue(NetworkProber.shouldRecordHistory(
            manual: false, wake: false, hasRecordedInitial: true, now: t0.addingTimeInterval(14.5), lastRecordAt: t0
        ))
        XCTAssertTrue(NetworkProber.shouldRecordHistory(
            manual: false, wake: false, hasRecordedInitial: true, now: t0.addingTimeInterval(-3600), lastRecordAt: t0
        ))
        XCTAssertTrue(NetworkProber.shouldRecordHistory(
            manual: true, wake: false, hasRecordedInitial: true, now: t0.addingTimeInterval(1), lastRecordAt: t0
        ))
        XCTAssertTrue(NetworkProber.shouldRecordHistory(
            manual: false, wake: true, hasRecordedInitial: true, now: t0.addingTimeInterval(1), lastRecordAt: t0
        ))

        XCTAssertFalse(NetworkProber.isProbeInterruptedBySleep(
            generation: 2, currentGeneration: 2, wake: false, startedAt: t0, now: t0.addingTimeInterval(2.5)
        ))
        XCTAssertTrue(NetworkProber.isProbeInterruptedBySleep(
            generation: 1, currentGeneration: 2, wake: false, startedAt: t0, now: t0.addingTimeInterval(1)
        ))
        XCTAssertTrue(NetworkProber.isProbeInterruptedBySleep(
            generation: 2, currentGeneration: 2, wake: false, startedAt: t0, now: t0.addingTimeInterval(20.1)
        ))
        XCTAssertFalse(NetworkProber.isProbeInterruptedBySleep(
            generation: 2, currentGeneration: 2, wake: true, startedAt: t0, now: t0.addingTimeInterval(25)
        ))
        XCTAssertTrue(NetworkProber.isProbeInterruptedBySleep(
            generation: 2, currentGeneration: 2, wake: false, startedAt: t0, now: t0.addingTimeInterval(-5)
        ))
    }

    func testPriorityAndTitles() {
        let sites = ProbeSite.defaultSites
        let cn = sites[0]     // cn-direct (.direct, 大陆)
        let intl = sites[1]   // global-direct (.direct, 海外)
        let px = ProbeSite(   // v0.2.4 起沿用旧名称的代理出口
            id: "proxy-exit", storageSlot: 2, name: "代理", url: sites[2].url, routePolicy: .proxy, isBuiltIn: true
        )
        let px2 = ProbeSite(
            id: "custom-proxy-2", storageSlot: 4, name: "备用代理",
            url: "https://example.com/generate_204", routePolicy: .proxy
        )

        func ok(_ site: ProbeSite, _ ms: Double) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement(avg: ms, loss: 0, disconnected: false, severity: .healthy))
        }
        func warn(_ site: ProbeSite, _ ms: Double, loss: Double = 0) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement(avg: ms, loss: loss, disconnected: false, severity: .warning))
        }
        func down(_ site: ProbeSite) -> SiteReading {
            SiteReading(site: site, target: site.url, measurement: Measurement(avg: nil, loss: 100, disconnected: true, severity: .critical))
        }

        // 1. All enabled sites down -> Critical "断网" (outranks memoryCritical)
        var readings = [down(cn), down(intl), down(px)]
        let allDownVerdict = NetworkVerdict(readings, system: .memoryCritical)
        XCTAssertEqual(allDownVerdict.severity, .critical)
        XCTAssertEqual(allDownVerdict.alert, "断网")
        XCTAssertEqual(allDownVerdict.culpritSiteID, cn.id)
        XCTAssertEqual(DisplayMode.iconOnlyAlertOnIssue.title(readings, download: 0, system: .memoryCritical), "断网")

        // 2. Domestic base direct (大陆 cn-direct) down -> Critical "断网" even when others are still up
        readings = [down(cn), ok(intl, 198), ok(px, 182)]
        let cnDownVerdict = NetworkVerdict(readings, system: .memoryCritical)
        XCTAssertEqual(cnDownVerdict.severity, .critical)
        XCTAssertEqual(cnDownVerdict.alert, "断网")
        XCTAssertEqual(cnDownVerdict.detail, "大陆断开")
        XCTAssertEqual(cnDownVerdict.culpritSiteID, cn.id)

        // 3. 大陆 healthy, 海外 (.direct) + 代理 (.proxy) both down -> Critical "多路断"
        readings = [ok(cn, 18), down(intl), down(px)]
        let multiDown = NetworkVerdict(readings, system: .memoryCritical)
        XCTAssertEqual(multiDown.severity, .critical)
        XCTAssertEqual(multiDown.alert, "多路断")
        XCTAssertEqual(multiDown.culpritSiteID, intl.id)

        // 4. 大陆 + 海外 healthy, two .proxy sites (代理 + 自定义代理2) both down -> Critical "代理断"
        readings = [ok(cn, 18), ok(intl, 198), down(px), down(px2)]
        let dualProxyDown = NetworkVerdict(readings, system: .memoryCritical)
        XCTAssertEqual(dualProxyDown.severity, .critical)
        XCTAssertEqual(dualProxyDown.alert, "代理断")
        XCTAssertEqual(dualProxyDown.culpritSiteID, px.id)

        // 5. memoryCritical outranks single non-base site down / warning
        readings = [ok(cn, 18), ok(intl, 198), down(px)]
        let memVerdict = NetworkVerdict(readings, system: .memoryCritical)
        XCTAssertEqual(memVerdict.severity, .critical)
        XCTAssertEqual(memVerdict.alert, "内存")
        XCTAssertNil(memVerdict.culpritSiteID)

        // 6. 大陆 healthy + 海外直连正常 + 仅 代理 断开 -> Warning "代理断" (outranks non-throttled CPU)
        let singleProxyDown = NetworkVerdict(readings, system: .cpuSustained(96))
        XCTAssertEqual(singleProxyDown.severity, .warning)
        XCTAssertEqual(singleProxyDown.alert, "代理断")
        XCTAssertEqual(singleProxyDown.detail, "代理断开")
        XCTAssertEqual(singleProxyDown.culpritSiteID, px.id)

        // 6b. 热降频 CPU 为严重级，优先于单站断开；多站断开仍排在它前面
        let throttled = SystemAlert.cpuSustained(100, thermallyThrottled: true)
        let throttledOverDown = NetworkVerdict(readings, system: throttled)
        XCTAssertEqual(throttledOverDown.severity, .critical)
        XCTAssertEqual(throttledOverDown.alert, "CPU")
        XCTAssertEqual(throttledOverDown.badgeText, "CPU 满载降频 100%")
        XCTAssertNil(throttledOverDown.culpritSiteID)
        XCTAssertEqual(NetworkVerdict([ok(cn, 18), down(intl), down(px)], system: throttled).alert, "多路断")

        // 7. 大陆 healthy + 代理正常 + 仅 海外直连 断开 -> Warning "海外断"
        readings = [ok(cn, 18), down(intl), ok(px, 182)]
        let singleIntlDown = NetworkVerdict(readings)
        XCTAssertEqual(singleIntlDown.severity, .warning)
        XCTAssertEqual(singleIntlDown.alert, "海外断")
        XCTAssertEqual(singleIntlDown.detail, "海外断开")
        XCTAssertEqual(singleIntlDown.culpritSiteID, intl.id)

        // 8. cpuSustained outranks site-level warning
        readings = [ok(cn, 18), warn(intl, 205, loss: 11.1), ok(px, 182)]
        let cpuVerdict = NetworkVerdict(readings, system: .cpuSustained(95.6))
        XCTAssertEqual(cpuVerdict.severity, .warning)
        XCTAssertEqual(cpuVerdict.alert, "CPU")
        XCTAssertEqual(cpuVerdict.detail, "CPU 持续满载 96%")
        XCTAssertNil(cpuVerdict.culpritSiteID)

        // 9. Single or multiple site-level warning never masked by healthy sites
        let intlWarn = NetworkVerdict(readings)
        XCTAssertEqual(intlWarn.severity, .warning)
        XCTAssertEqual(intlWarn.alert, "海外")
        XCTAssertEqual(intlWarn.detail, "海外丢包 11%")
        XCTAssertEqual(intlWarn.culpritSiteID, intl.id)

        // 10. If cn-direct is disabled/deleted, remaining .direct sites act as base direct fallback
        var disabledCN = cn
        disabledCN.isEnabled = false
        let fallbackOnlyProxyDown = NetworkVerdict([ok(disabledCN, 14), ok(intl, 198), down(px)])
        XCTAssertEqual(fallbackOnlyProxyDown.severity, .warning)
        XCTAssertEqual(fallbackOnlyProxyDown.alert, "代理断")
        let fallbackAllDirectDown = NetworkVerdict([ok(disabledCN, 14), down(intl), ok(px, 182)])
        XCTAssertEqual(fallbackAllDirectDown.severity, .critical)
        XCTAssertEqual(fallbackAllDirectDown.alert, "断网")

        // 11. All healthy -> empty alert on iconOnly, compact latencies on iconAndLatency / iconLatencyAndSpeed
        readings = [ok(cn, 14), ok(intl, 198), ok(px, 182)]
        let healthy = NetworkVerdict(readings)
        XCTAssertEqual(healthy.severity, .healthy)
        XCTAssertEqual(healthy.alert, "")
        XCTAssertNil(healthy.culpritSiteID)
        XCTAssertEqual(DisplayMode.iconAndLatency.title(readings, download: 0), "14/182ms")
        XCTAssertEqual(DisplayMode.iconLatencyAndSpeed.title(readings, download: 1_200_000), "14/182ms ↓1.2M")
    }

    /// 连续喂入同一 CPU 值，返回最后一次的告警。
    @discardableResult
    private func feed(
        _ tracker: inout SystemAlertTracker, _ cpu: Double?, times: Int,
        memory: Int = 1, thermal: ProcessInfo.ThermalState = .nominal
    ) -> SystemAlert? {
        var alert: SystemAlert?
        for _ in 0..<times {
            alert = tracker.record(cpu: cpu, memoryPressureLevel: memory, thermalState: thermal)
        }
        return alert
    }

    func testMemoryCriticalAlert() {
        // 等级 2 不告警；等级 4 连续第 5 次才告警，回落立即解除。
        var tracker = SystemAlertTracker()
        XCTAssertNil(feed(&tracker, 20, times: 10, memory: 2))
        XCTAssertNil(feed(&tracker, 20, times: 4, memory: 4))
        let alert = feed(&tracker, 20, times: 1, memory: 4)
        XCTAssertEqual(alert, .memoryCritical)
        let verdict = NetworkVerdict([], system: alert)
        XCTAssertEqual(verdict.alert, "内存")
        XCTAssertEqual(verdict.detail, "内存压力严重")
        XCTAssertEqual(verdict.badgeText, "内存压力严重")
        XCTAssertEqual(verdict.severity, .critical)
        XCTAssertNil(feed(&tracker, 20, times: 1, memory: 2))

        // 内存告警优先于 CPU；期间 CPU 窗口照常推进，内存回落后直接露出 CPU 告警。
        var both = SystemAlertTracker()
        feed(&both, 98, times: 295)
        XCTAssertEqual(feed(&both, 98, times: 5, memory: 4), .memoryCritical)
        XCTAssertEqual(feed(&both, 98, times: 1), .cpuSustained(98))
    }

    func testCPUSustainedThreshold() {
        var tracker = SystemAlertTracker()
        for _ in 0..<299 {
            XCTAssertNil(feed(&tracker, 98, times: 1))
        }
        let alert = feed(&tracker, 98, times: 1)
        XCTAssertEqual(alert, .cpuSustained(98))
        let verdict = NetworkVerdict([], system: alert)
        XCTAssertEqual(verdict.alert, "CPU")
        XCTAssertEqual(verdict.detail, "CPU 持续满载 98%")
        XCTAssertEqual(verdict.badgeText, "CPU 持续满载 98%")
        XCTAssertEqual(verdict.severity, .warning)

        // 按未取整值比较：94.99 四舍五入是 95，但不告警。
        var below = SystemAlertTracker()
        XCTAssertNil(feed(&below, 94.99, times: 300))
        var exact = SystemAlertTracker()
        let atThreshold = feed(&exact, 95, times: 300)
        XCTAssertEqual(atThreshold, .cpuSustained(95))
        XCTAssertEqual(NetworkVerdict([], system: atThreshold).detail, "CPU 持续满载 95%")

        // 越界值夹到 0...100。
        var clamped = SystemAlertTracker()
        XCTAssertEqual(feed(&clamped, 130, times: 300), .cpuSustained(100))
    }

    func testCPUSustainedClearsImmediatelyAndRearmsAfter20Samples() {
        for dip in [94.9, 88.0] {
            var tracker = SystemAlertTracker()
            XCTAssertNotNil(feed(&tracker, 98, times: 300))
            XCTAssertNil(feed(&tracker, dip, times: 1), "\(dip)")
            for _ in 0..<19 {
                XCTAssertNil(feed(&tracker, 98, times: 1), "\(dip)")
            }
            XCTAssertNotNil(feed(&tracker, 98, times: 1), "\(dip)")
        }

        // 均值仍有 99.96，但最新样本低于 95。
        var lastLow = SystemAlertTracker()
        feed(&lastLow, 100, times: 299)
        XCTAssertNil(feed(&lastLow, 88, times: 1))

        // 近窗已满足但长窗均值不足时不告警：窗内残留 7 个 50% 时均值 94.93，剩 6 个时 95.08。
        var lowAverage = SystemAlertTracker()
        feed(&lowAverage, 50, times: 30)
        for _ in 0..<293 {
            XCTAssertNil(feed(&lowAverage, 96, times: 1))
        }
        let recovered = feed(&lowAverage, 96, times: 1)
        XCTAssertEqual(NetworkVerdict([], system: recovered).detail, "CPU 持续满载 95%")
    }

    func testInvalidCPUSampleClearsOnlyCPUWindow() {
        for invalid in [nil, Double.nan, .infinity, -.infinity] {
            let label = String(describing: invalid)
            var tracker = SystemAlertTracker()
            XCTAssertNotNil(feed(&tracker, 98, times: 300), label)
            XCTAssertNil(feed(&tracker, invalid, times: 1), label)
            XCTAssertNil(feed(&tracker, 98, times: 299), label)
            XCTAssertNotNil(feed(&tracker, 98, times: 1), label)

            // 内存累计不受影响：4 次 + 1 次无效 CPU 样本仍满 5 次。
            var memory = SystemAlertTracker()
            XCTAssertNil(feed(&memory, 98, times: 4, memory: 4), label)
            XCTAssertEqual(feed(&memory, invalid, times: 1, memory: 4), .memoryCritical, label)
        }
    }

    func testCPUSustainedThermalEscalation() {
        var tracker = SystemAlertTracker()
        // 热状态不能单独触发：样本不足 300 或 CPU 低于 95 都不告警。
        XCTAssertNil(feed(&tracker, 98, times: 299, thermal: .critical))
        XCTAssertNotNil(feed(&tracker, 98, times: 1))
        let steps: [(ProcessInfo.ThermalState, Bool)] = [
            (.nominal, false), (.serious, true), (.fair, false), (.critical, true), (.nominal, false)
        ]
        for (state, throttled) in steps {
            let alert = feed(&tracker, 98, times: 1, thermal: state)
            XCTAssertEqual(alert, .cpuSustained(98, thermallyThrottled: throttled))
            let verdict = NetworkVerdict([], system: alert)
            XCTAssertEqual(verdict.alert, "CPU")
            XCTAssertEqual(verdict.severity, throttled ? .critical : .warning)
            XCTAssertEqual(verdict.badgeText, throttled ? "CPU 满载降频 98%" : "CPU 持续满载 98%")
            XCTAssertEqual(verdict.detail, throttled ? "CPU 持续满载 98%，并已触发系统热降频" : "CPU 持续满载 98%")
        }
        XCTAssertNil(feed(&tracker, 94.9, times: 1, thermal: .critical))

        var cool = SystemAlertTracker()
        XCTAssertNil(feed(&cool, 60, times: 400, thermal: .critical))
    }

    func testCPUWindowWrapsAndResets() {
        // 写指针绕过两圈后，均值只反映最近 300 个样本。
        var tracker = SystemAlertTracker()
        XCTAssertEqual(feed(&tracker, 100, times: 650), .cpuSustained(100))
        XCTAssertEqual(feed(&tracker, 96, times: 150), .cpuSustained(98))
        XCTAssertEqual(feed(&tracker, 96, times: 150), .cpuSustained(96))
        // 旧高值被 50% 覆盖后，近窗恢复满载也不足以告警。
        XCTAssertNil(feed(&tracker, 50, times: 100))
        XCTAssertNil(feed(&tracker, 100, times: 50))

        var fresh = SystemAlertTracker()
        feed(&fresh, 98, times: 300, memory: 1)
        feed(&fresh, 98, times: 4, memory: 4)
        fresh.reset()
        XCTAssertEqual(fresh, SystemAlertTracker())
        XCTAssertNil(feed(&fresh, 98, times: 1, memory: 4))
        XCTAssertNil(feed(&fresh, 98, times: 298))
        XCTAssertNotNil(feed(&fresh, 98, times: 1))
    }

    func testProxyDiscoveryAndWindow() {
        for key in ["HTTP", "HTTPS", "SOCKS"] {
            let config: [String: Any] = [key + "Enable": 1, key + "Proxy": "example.org", key + "Port": 443]
            XCTAssertEqual(Endpoint.discover(config), Endpoint(host: "example.org", port: 443, socks: key == "SOCKS"))
        }
        XCTAssertNil(Endpoint.discover([:]))

        // 30-sample rolling window: 1 drop out of 30 -> 3.33%, stays healthy until sliding out after 30 new samples
        var window = SiteHealthTracker(capacity: 30, latencyLimitMs: 300)
        XCTAssertTrue(window.isEmpty)
        for _ in 0..<29 { _ = window.append([20]) }
        let singleLoss = window.append([nil])
        XCTAssertFalse(window.isEmpty)
        XCTAssertEqual(singleLoss.loss, 100.0 / 30.0, accuracy: 0.001)
        XCTAssertFalse(singleLoss.disconnected)
        XCTAssertEqual(singleLoss.severity, .healthy)

        for _ in 0..<29 {
            let stillInWindow = window.append([20])
            XCTAssertEqual(stillInWindow.loss, 100.0 / 30.0, accuracy: 0.001)
            XCTAssertFalse(stillInWindow.disconnected)
            XCTAssertEqual(stillInWindow.severity, .healthy)
        }
        let slidOut = window.append([20])
        XCTAssertEqual(slidOut.loss, 0.0, accuracy: 0.001)
        XCTAssertFalse(slidOut.disconnected)

        // 3 consecutive trailing failures report disconnected == true; exit requires >= 2 successes; 3 successes return directly to healthy
        var outageWindow = SiteHealthTracker(capacity: 30, latencyLimitMs: 300)
        for _ in 0..<27 { _ = outageWindow.append([15]) }
        XCTAssertFalse(outageWindow.append([nil]).disconnected)
        XCTAssertFalse(outageWindow.append([nil]).disconnected)
        let outage = outageWindow.append([nil])
        XCTAssertEqual(outage.loss, 10.0, accuracy: 0.001)
        XCTAssertTrue(outage.disconnected)
        XCTAssertEqual(outage.severity, .critical)

        // 1st recovery sample stays disconnected (.critical)
        let rec1 = outageWindow.append([18])
        XCTAssertTrue(rec1.disconnected)
        XCTAssertEqual(rec1.severity, .critical)
        // 2nd recovery sample exits disconnected into .warning
        let rec2 = outageWindow.append([18])
        XCTAssertFalse(rec2.disconnected)
        XCTAssertEqual(rec2.severity, .warning)
        // 3rd consecutive healthy sample returns directly to .healthy
        let rec3 = outageWindow.append([18])
        XCTAssertFalse(rec3.disconnected)
        XCTAssertEqual(rec3.severity, .healthy)

        // Average and jitter use up to the last 5 non-nil samples
        var recent5 = SiteHealthTracker(capacity: 30, latencyLimitMs: 500)
        _ = recent5.append([480, 460, 440, 10, 20, nil, 30, 40, 50])
        let stats = recent5.append([nil])
        XCTAssertEqual(stats.avgLatencyMs ?? -1, 30.0, accuracy: 0.001)
        XCTAssertEqual(stats.jitterMs ?? -1, sqrt(200), accuracy: 0.001)
        XCTAssertEqual(stats.loss, 20.0, accuracy: 0.001)
        XCTAssertFalse(stats.disconnected)
        XCTAssertEqual(stats.severity, .warning)

        // All-nil window (>= 2 samples) reports 100% loss and disconnected
        var allDown = SiteHealthTracker(capacity: 30, latencyLimitMs: 300)
        let fullLoss = allDown.append([nil, nil])
        XCTAssertEqual(fullLoss.loss, 100.0, accuracy: 0.001)
        XCTAssertNil(fullLoss.avgLatencyMs)
        XCTAssertTrue(fullLoss.disconnected)
        XCTAssertEqual(fullLoss.severity, .critical)

        // Independent 15s interval buffer tracks maxLatencyMs and does not leak drops across intervals
        var rolling = SiteHealthTracker(capacity: 30, latencyLimitMs: 500)
        var interval = IntervalBuffer()
        let batch1: [Double?] = [10, nil, 20, 20, 90]
        _ = rolling.append(batch1)
        interval.append(batch1)
        let firstInterval = try? XCTUnwrap(interval.drain())
        XCTAssertEqual(firstInterval?.loss ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(firstInterval?.avgLatencyMs ?? -1, 35.0, accuracy: 0.001)
        XCTAssertEqual(firstInterval?.maxLatencyMs ?? -1, 90.0, accuracy: 0.001)
        XCTAssertTrue(interval.isEmpty)
        XCTAssertNil(interval.drain())

        let batch2: [Double?] = [12, 14, 16, 18, 20]
        let rollingAfterClean = rolling.append(batch2)
        interval.append(batch2)
        let secondInterval = try? XCTUnwrap(interval.drain())
        XCTAssertEqual(rollingAfterClean.loss, 10.0, accuracy: 0.001)
        XCTAssertEqual(secondInterval?.loss ?? -1, 0.0, accuracy: 0.001)
        XCTAssertEqual(secondInterval?.avgLatencyMs ?? -1, 16.0, accuracy: 0.001)
        XCTAssertEqual(secondInterval?.maxLatencyMs ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(secondInterval?.jitterMs ?? -1, sqrt(8), accuracy: 0.001)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let firstTx = ProbeTransactionTiming(
            fetchStart: base,
            requestStart: base.addingTimeInterval(0.15),
            responseStart: base.addingTimeInterval(0.18),
            responseEnd: base.addingTimeInterval(0.20)
        )
        let lastTx = ProbeTransactionTiming(
            fetchStart: base.addingTimeInterval(0.21),
            requestStart: base.addingTimeInterval(0.35),
            responseStart: base.addingTimeInterval(0.44),
            responseEnd: base.addingTimeInterval(0.45)
        )
        // httpRTT = 100ms, preRequest = 350ms, HTTPS allowance = 2.5*100 + 40 = 290ms -> excess 60ms -> 160ms
        XCTAssertEqual(
            NetworkProber.calibratedRTTMs([firstTx, lastTx], isHTTPS: true, fallback: 1800),
            160.0,
            accuracy: 0.001
        )

        // 未取消正文时 responseEnd 缺失必须回退外层 fallback，不得偷偷回退 responseStart；取消正文时则取 responseStart
        let startOnlyResponse = ProbeTransactionTiming(
            fetchStart: base,
            requestStart: base.addingTimeInterval(0.11),
            responseStart: base.addingTimeInterval(0.31),
            responseEnd: nil
        )
        XCTAssertEqual(
            NetworkProber.calibratedRTTMs([startOnlyResponse], isHTTPS: true, cancelledAfterHeaders: false, fallback: 1500),
            1500.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            NetworkProber.calibratedRTTMs([startOnlyResponse], isHTTPS: true, cancelledAfterHeaders: true, fallback: 1500),
            200.0,
            accuracy: 0.001
        )

        let missingFetch = ProbeTransactionTiming(
            fetchStart: nil,
            requestStart: base.addingTimeInterval(0.1),
            responseStart: base.addingTimeInterval(0.2),
            responseEnd: base.addingTimeInterval(0.21)
        )
        XCTAssertEqual(NetworkProber.calibratedRTTMs([missingFetch], isHTTPS: true, fallback: 420), 420, accuracy: 0.001)
        XCTAssertEqual(NetworkProber.calibratedRTTMs([], isHTTPS: true, fallback: 380), 380, accuracy: 0.001)

        let negativeDelta = ProbeTransactionTiming(
            fetchStart: base.addingTimeInterval(0.5),
            requestStart: base.addingTimeInterval(0.42),
            responseStart: base.addingTimeInterval(0.4),
            responseEnd: base.addingTimeInterval(0.45)
        )
        XCTAssertEqual(NetworkProber.calibratedRTTMs([negativeDelta], isHTTPS: true, fallback: 500), 500, accuracy: 0.001)
        XCTAssertEqual(NetworkProber.calibratedRTTMs([], isHTTPS: false, fallback: -25), 0, accuracy: 0.001)
    }

    func testCPUAndCounters() {
        XCTAssertEqual(SystemMetrics.nodFrameCount, 6)
        let maxFPS = 5.0 * Double(SystemMetrics.nodFrameCount)
        XCTAssertEqual(maxFPS, 30.0, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(1.0 / SystemMetrics.fps(cpu: 0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: 100), maxFPS, accuracy: 0.0001)
        XCTAssertEqual(1.0 / SystemMetrics.fps(cpu: 100), 1.0 / 30.0, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: -25), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: 180), maxFPS, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: .nan), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SystemMetrics.fps(cpu: .infinity), maxFPS, accuracy: 0.0001)

        let checkpoints: [Double] = [0, 15, 40, 80, 100]
        let mapped = checkpoints.map(SystemMetrics.fps(cpu:))
        for idx in 1..<mapped.count {
            XCTAssertGreaterThan(mapped[idx], mapped[idx - 1])
        }
        // Everyday low/medium loads (15% and 40%) must be clearly distinguishable from 0% idle (1 FPS)
        XCTAssertGreaterThanOrEqual(SystemMetrics.fps(cpu: 15), 5.0)
        XCTAssertGreaterThanOrEqual(SystemMetrics.fps(cpu: 40) - SystemMetrics.fps(cpu: 15), 6.0)
        for i in 1...100 {
            XCTAssertGreaterThan(SystemMetrics.fps(cpu: Double(i)), SystemMetrics.fps(cpu: Double(i - 1)))
        }

        // Instant preemption math: 0% (1.0s) scheduled, 0.1s later CPU jumps to 50% (~0.0645s) -> fires immediately (0)
        let interval50 = 1.0 / SystemMetrics.fps(cpu: 50)
        XCTAssertEqual(
            SystemMetrics.preemptedDelay(elapsed: 0.1, remaining: 0.9, targetInterval: interval50),
            0
        )
        // 0% (1.0s) scheduled, 0.1s later CPU rises to 10% (~0.2564s) -> reschedules for remaining ~0.1564s
        let interval10 = 1.0 / SystemMetrics.fps(cpu: 10)
        let rescheduled = try? XCTUnwrap(
            SystemMetrics.preemptedDelay(elapsed: 0.1, remaining: 0.9, targetInterval: interval10)
        )
        XCTAssertEqual(rescheduled ?? -1, interval10 - 0.1, accuracy: 0.0001)
        // Unchanged or slower target interval does not preempt an already running timer; due frame with 3ms remaining does preempt
        XCTAssertEqual(SystemMetrics.preemptedDelay(elapsed: 0.1, remaining: 0.003, targetInterval: interval50), 0)
        XCTAssertNil(SystemMetrics.preemptedDelay(elapsed: 0.1, remaining: 0.0002, targetInterval: interval50))
        XCTAssertNil(SystemMetrics.preemptedDelay(elapsed: 0.3, remaining: 0.701, targetInterval: 1.0))
        XCTAssertNil(SystemMetrics.preemptedDelay(elapsed: 0.3, remaining: 0.7, targetInterval: 1.0))
        XCTAssertNil(SystemMetrics.preemptedDelay(elapsed: 0.02, remaining: 0.045, targetInterval: 1.0))
        XCTAssertEqual(SystemMetrics.delta(20, .max - 4), 25)
        XCTAssertEqual(SystemMetrics.delta(0, 10000), 0)
        var wall = Date(timeIntervalSince1970: 1_700_000_000)
        var simulatedPressure = 4
        var metrics = SystemMetrics(wallClock: { wall }, pressureReader: { simulatedPressure })
        metrics.sample(recordAlert: false)
        // Feed 4 consecutive 1s samples of critical memoryPressure: 4 -> streak reaches 4 (not yet alerting)
        for _ in 0..<4 {
            wall = wall.addingTimeInterval(1)
            metrics.sample()
            XCTAssertNil(metrics.systemAlert)
        }
        // Without a >5s gap, a 5th sample WOULD trigger .memoryCritical (proves test fails if reset is removed)
        var control = metrics
        wall = wall.addingTimeInterval(1)
        control.sample()
        XCTAssertEqual(control.systemAlert, .memoryCritical)

        // Advance wall clock by 6s (>5s sleep gap from t+4 to t+10) on metrics -> resets streak so 5th sample stays nil
        wall = wall.addingTimeInterval(5) // total +6s since metrics's last sample at t+4
        metrics.sample()
        XCTAssertNil(metrics.systemAlert)
        XCTAssertTrue((0...100).contains(metrics.cpu))

        // Feed 4 more 1s samples of memoryPressure: 4 (making 5 consecutive post-wake samples) -> triggers .memoryCritical
        for i in 1...4 {
            wall = wall.addingTimeInterval(1)
            metrics.sample()
            if i < 4 {
                XCTAssertNil(metrics.systemAlert)
            } else {
                XCTAssertEqual(metrics.systemAlert, .memoryCritical)
            }
        }
        simulatedPressure = 1
        wall = wall.addingTimeInterval(1)
        metrics.sample()
        XCTAssertNil(metrics.systemAlert)
        XCTAssertGreaterThan(metrics.memoryTotal, 0)
        XCTAssertGreaterThan(metrics.memoryUsed, 0)
        XCTAssertLessThanOrEqual(metrics.memoryUsed, metrics.memoryTotal)
        XCTAssertEqual(
            metrics.memoryUsed,
            min(metrics.memoryTotal, metrics.memoryApp + metrics.memoryWired + metrics.memoryCompressed)
        )
        XCTAssertTrue((0...1).contains(metrics.memoryUsage))
        XCTAssertGreaterThanOrEqual(metrics.memoryPressure, 1)
        XCTAssertTrue((0...100).contains(metrics.memoryPressurePercent))
        XCTAssertTrue(["正常", "警告", "严重"].contains(metrics.memoryPressureLabel))
        XCTAssertEqual(
            metrics.memoryPressureSummary,
            SystemMetrics.formatMemoryPressure(percent: metrics.memoryPressurePercent, level: metrics.memoryPressure)
        )
        XCTAssertEqual(SystemMetrics.formatMemoryPressure(percent: 32, level: 1), "压力 32% · 正常")
        XCTAssertEqual(SystemMetrics.formatMemoryPressure(percent: 68, level: 2), "压力 68% · 警告")
        XCTAssertEqual(SystemMetrics.formatMemoryPressure(percent: 90, level: 4), "压力 90% · 严重")
        XCTAssertEqual(SystemMetrics.formatMemoryPressure(percent: -5, level: 1), "压力 0% · 正常")
        XCTAssertEqual(SystemMetrics.formatMemoryPressure(percent: 120, level: 4), "压力 100% · 严重")
        metrics.applyDisk(DiskSnapshot.read())
        XCTAssertGreaterThan(metrics.diskTotal, 0)
        XCTAssertEqual(metrics.diskUsed + metrics.diskAvailable, metrics.diskTotal)
        XCTAssertEqual(metrics.diskStrictAvailable + metrics.diskPurgeable, metrics.diskAvailable)
        XCTAssertTrue((0...1).contains(metrics.diskUsage))
        XCTAssertTrue((0...100).contains(metrics.cpuUser))
        XCTAssertTrue((0...100).contains(metrics.cpuSystem))
        XCTAssertTrue((0...100).contains(metrics.cpuIdle))
        XCTAssertGreaterThanOrEqual(metrics.loadAverage.0, 0)

        // Process CPU normalization, monotonicity, and underflow guard
        XCTAssertEqual(
            SystemMetrics.processCPUPercent(
                currentTicks: 100, previousTicks: 200, numer: 1, denom: 1, elapsedNs: 1_000_000_000, coreCount: 4
            ),
            0
        )
        let halfSingleCoreOn4Cores = SystemMetrics.processCPUPercent(
            currentTicks: 12_000_000, previousTicks: 0, numer: 125, denom: 3, elapsedNs: 1_000_000_000, coreCount: 4
        )
        // 12,000,000 * 125 / 3 = 500,000,000 ns (0.5 core-sec) / 4 core-sec = 12.5%
        XCTAssertEqual(halfSingleCoreOn4Cores, 12.5, accuracy: 0.001)
        let fullSingleCoreOn4Cores = SystemMetrics.processCPUPercent(
            currentTicks: 24_000_000, previousTicks: 0, numer: 125, denom: 3, elapsedNs: 1_000_000_000, coreCount: 4
        )
        XCTAssertGreaterThan(fullSingleCoreOn4Cores, halfSingleCoreOn4Cores)
        XCTAssertEqual(fullSingleCoreOn4Cores, 25.0, accuracy: 0.001)

        // Live libproc process sampling (zero subprocesses)
        metrics.sampleProcesses(includeCPU: true, includeMemory: true, appNames: [getpid(): "NanoParrotTests"])
        XCTAssertFalse(metrics.cpuProcessesReady) // Baseline established on first scan
        XCTAssertFalse(metrics.topMemoryProcesses.isEmpty)
        Thread.sleep(forTimeInterval: 0.06)
        var spin = 0
        for i in 0..<80_000 { spin &+= i }
        XCTAssertNotEqual(spin, -1)
        metrics.sampleProcesses(includeCPU: true, includeMemory: true, appNames: [getpid(): "NanoParrotTests"])
        XCTAssertTrue(metrics.cpuProcessesReady)
        XCTAssertFalse(metrics.topMemoryProcesses.isEmpty)

        // clearCPUBaseline clears CPU readiness/list while preserving topMemoryProcesses
        metrics.clearCPUBaseline()
        XCTAssertFalse(metrics.cpuProcessesReady)
        XCTAssertTrue(metrics.topCPUProcesses.isEmpty)
        XCTAssertFalse(metrics.topMemoryProcesses.isEmpty)

        // Re-establish cpuProcessesReady == true, verify <=5s gap keeps it, and >5s sleep gap resets it
        metrics.sampleProcesses(includeCPU: true, includeMemory: true, appNames: [getpid(): "NanoParrotTests"])
        Thread.sleep(forTimeInterval: 0.06)
        for i in 0..<80_000 { spin &+= i }
        metrics.sampleProcesses(includeCPU: true, includeMemory: true, appNames: [getpid(): "NanoParrotTests"])
        XCTAssertTrue(metrics.cpuProcessesReady)

        wall = wall.addingTimeInterval(5) // Exactly 5.0s (not > 5s) -> preserved
        metrics.sample()
        XCTAssertTrue(metrics.cpuProcessesReady)

        wall = wall.addingTimeInterval(6) // > 5s sleep gap -> automatically resets process baseline
        metrics.sample()
        XCTAssertFalse(metrics.cpuProcessesReady)
        XCTAssertTrue(metrics.topCPUProcesses.isEmpty)
        XCTAssertTrue(metrics.topMemoryProcesses.isEmpty)

        let gib: UInt64 = 1_073_741_824
        let mib: UInt64 = 1_048_576
        XCTAssertEqual(SystemMetrics.formatBytesCompact(4 * gib), "4.0G")
        XCTAssertEqual(SystemMetrics.formatBytesCompact(692 * mib), "692M")
        XCTAssertEqual(SystemMetrics.formatBytesCompact(128 * 1024), "128K")
        XCTAssertEqual(SystemMetrics.formatDiskCompact(75_400_000_000), "75.4G")
        XCTAssertEqual(SystemMetrics.formatDiskCompact(1_250_000_000_000), "1.25T")
        XCTAssertEqual(
            SystemMetrics.formatMemory(used: UInt64(11.8 * Double(gib)), total: 16 * gib),
            "11.8/16G · 74%"
        )
        XCTAssertEqual(
            SystemMetrics.formatDisk(used: 125_000_000_000, total: 245_000_000_000),
            "125/245G · 51%"
        )
        XCTAssertEqual(
            SystemMetrics.formatDisk(used: 1_200_000_000_000, total: 2_000_000_000_000),
            "1.2/2T · 60%"
        )
        XCTAssertEqual(SystemMetrics.formatDiskAvailable(120_400_000_000), "120.4 GB")
    }

    func testHistory() async throws {
        let now = Date()
        let directSite = ProbeSite.defaultSites[0] // storageSlot = 1
        let proxySite = ProbeSite.defaultSites[2]  // storageSlot = 2
        let store = try HistoryStore(path: ":memory:")
        for (seconds, latency, peak) in [(89, 10.0, 25.0), (88, 30.0, 85.0), (950, 50.0, 120.0)] {
            try await store.record(
                [SiteReading(site: directSite, target: directSite.url, measurement: Measurement(avg: latency, max: peak, loss: latency))],
                at: now.addingTimeInterval(-Double(seconds))
            )
        }
        try await store.record(
            [
                SiteReading(site: directSite, target: directSite.url, measurement: Measurement()),
                SiteReading(site: proxySite, target: proxySite.url, measurement: nil)
            ],
            at: now
        )
        let buckets = try await store.buckets(slot: directSite.storageSlot, window: .quarter, now: now)
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets.first?.average, 20)
        XCTAssertEqual(buckets.first?.maximum, 85)
        XCTAssertEqual(buckets.first?.loss, 20)
        XCTAssertNil(buckets.last?.average)
        XCTAssertEqual(buckets.last?.loss, 100)
        for window in [HistoryWindow.hour, .day, .week] {
            let rows = try await store.buckets(slot: directSite.storageSlot, window: window, now: now)
            XCTAssertEqual(rows.reduce(0) { $0 + $1.samples }, 4)
        }
        let proxy = try await store.buckets(slot: proxySite.storageSlot, window: .week, now: now)
        XCTAssertTrue(proxy.isEmpty)
        try await store.prune(now: now.addingTimeInterval(30 * 86400))
        let kept = try await store.buckets(slot: directSite.storageSlot, window: .week, now: now)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.loss, 100)

        let missingPath = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("nested/history.sqlite3").path
        do {
            _ = try HistoryStore(path: missingPath)
            XCTFail("Expected SQLite open failure")
        } catch let failure as HistoryStore.Failure {
            XCTAssertEqual(failure.code, SQLITE_CANTOPEN)
            XCTAssertFalse(failure.message.isEmpty)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let dbFile = tempDir.appendingPathComponent("readonly.sqlite3")
        do {
            let initial = try HistoryStore(path: dbFile.path)
            try await initial.record([SiteReading(site: directSite, target: directSite.url, measurement: Measurement(avg: 12, loss: 0))], at: now)
        }
        for item in (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? [] {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: item.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)
        do {
            let readonlyStore = try HistoryStore(path: dbFile.path)
            try await readonlyStore.record([SiteReading(site: directSite, target: directSite.url, measurement: Measurement(avg: 15, loss: 0))], at: now)
            XCTFail("Expected SQLite readonly failure")
        } catch let failure as HistoryStore.Failure {
            XCTAssertNotEqual(failure.code, SQLITE_OK)
            XCTAssertFalse(failure.message.isEmpty)
        }
    }

    func testUpdateChecker() async throws {
        // 1. SemVer parsing, normalization, and comparison
        let base = try XCTUnwrap(SemVer("0.1.0"))
        XCTAssertEqual(base.description, "0.1.0")
        XCTAssertEqual(SemVer("v0.1.0"), base)
        XCTAssertEqual(SemVer("V0.1.0"), base)
        XCTAssertEqual(SemVer("  v0.1.0 \n"), base)
        XCTAssertFalse(base < base)
        XCTAssertFalse(base > base)
        XCTAssertGreaterThan(try XCTUnwrap(SemVer("0.1.1")), base) // patch upgrade
        XCTAssertGreaterThan(try XCTUnwrap(SemVer("0.2.0")), try XCTUnwrap(SemVer("0.1.9"))) // minor upgrade
        XCTAssertGreaterThan(try XCTUnwrap(SemVer("0.10.0")), try XCTUnwrap(SemVer("0.2.0"))) // numeric vs lexical
        XCTAssertGreaterThan(try XCTUnwrap(SemVer("1.0.0")), try XCTUnwrap(SemVer("0.9.9"))) // major upgrade
        XCTAssertLessThan(try XCTUnwrap(SemVer("0.0.9")), base) // downgrade

        for invalid in [
            "", "v", "0.2", "0.2.0.1", "vv0.2.0", "v0.2.0-beta.1", "0.2.0-rc1",
            "0.2.0+20261227", "+0.2.0", "v0.02.0", "v01.2.0", "0.1.00"
        ] {
            XCTAssertNil(SemVer(invalid), "Expected nil for non-official SemVer: \(invalid)")
        }

        // 2. GitHub Release JSON parsing, draft/prerelease filtering, and strict repo URL validation
        func releaseJSON(
            tag: String,
            url: String = "https://github.com/fatoncn/nanoparrot/releases/tag/v0.2.0",
            draft: Bool = false,
            prerelease: Bool = false
        ) -> Data {
            Data("""
            {"tag_name":"\(tag)","html_url":"\(url)","draft":\(draft),"prerelease":\(prerelease)}
            """.utf8)
        }

        let validUpdate = try XCTUnwrap(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.2.0"), current: base))
        XCTAssertEqual(validUpdate.version, SemVer(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(validUpdate.url.absoluteString, "https://github.com/fatoncn/nanoparrot/releases/tag/v0.2.0")

        // Equal, downgrade, draft, prerelease, prerelease tag suffix, or malformed JSON -> nil
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.1.0"), current: base))
        // 非正式构建用兜底版本手动检查，遇到同版 Release 不应提示更新。
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(
            data: releaseJSON(tag: "v0.2.5"), current: UpdateChecker.fallbackVersion
        ))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.0.9"), current: base))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.2.0", draft: true), current: base))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.2.0", prerelease: true), current: base))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.2.0-beta.1"), current: base))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(
            data: Data(#"{"tag_name":"v0.2.0","html_url":"https://github.com/fatoncn/nanoparrot/releases/tag/v0.2.0"}"#.utf8),
            current: base
        ))
        XCTAssertNil(UpdateChecker.parseAvailableUpdate(data: Data("not json".utf8), current: base))

        for badURL in [
            "https://evil.example.com/fatoncn/nanoparrot/releases/tag/v0.2.0",
            "http://github.com/fatoncn/nanoparrot/releases/tag/v0.2.0",
            "https://github.com/fatoncn/nanoparrot-fork/releases/tag/v0.2.0",
            "https://github.com/someone/other/releases/tag/v0.2.0",
            "https://github.com/fatoncn/nanoparrot/../../other/releases",
            "https://user@github.com/fatoncn/nanoparrot/releases/tag/v0.2.0",
            "https://github.com:8443/fatoncn/nanoparrot/releases/tag/v0.2.0",
            "https://github.com/fatoncn/nanoparrot/",
            "https://github.com/fatoncn/nanoparrot/issues/3",
            "https://github.com/fatoncn/nanoparrot/releases",
            "https://github.com/fatoncn/nanoparrot/releases/tag/",
            "https://github.com/fatoncn/nanoparrot/releases/tag///",
            "https://github.com/fatoncn/nanoparrot/releases/tag/v0.2.0/extra"
        ] {
            XCTAssertNil(
                UpdateChecker.parseAvailableUpdate(data: releaseJSON(tag: "v0.2.0", url: badURL), current: base),
                "Expected URL rejection for \(badURL)"
            )
        }

        // 3. 30-day throttle gate using isolated UserDefaults suite (cleaned up in tearDown)
        let suiteName = "com.fatoncn.nanoparrot.tests.\(UUID().uuidString)"
        tempDefaultsSuites.append(suiteName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        XCTAssertTrue(UpdateChecker.shouldCheck(now: t0, defaults: defaults)) // first run with no record

        UpdateChecker.recordPrompt(at: t0, defaults: defaults)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: t0, defaults: defaults))
        XCTAssertFalse(UpdateChecker.shouldCheck(now: t0.addingTimeInterval(29.9 * 86_400), defaults: defaults))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: t0.addingTimeInterval(30.0 * 86_400), defaults: defaults))

        // Clock rollback re-anchoring: rollback returns false (no repeat prompt) and re-anchors persisted timestamp
        XCTAssertFalse(UpdateChecker.shouldCheck(now: 1_750_000_000 - 3600, lastPromptAt: 1_750_000_000))
        let back1h = t0.addingTimeInterval(-3600)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: back1h, defaults: defaults))
        XCTAssertEqual(defaults.double(forKey: UpdateChecker.lastPromptAtKey), back1h.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: back1h.addingTimeInterval(29.9 * 86_400), defaults: defaults))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: back1h.addingTimeInterval(30.0 * 86_400), defaults: defaults))

        // Far-future year rollback also re-anchors to current time and recovers normally after 30 days
        UpdateChecker.recordPrompt(at: t0.addingTimeInterval(5 * 365 * 86_400), defaults: defaults)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: t0, defaults: defaults))
        XCTAssertEqual(defaults.double(forKey: UpdateChecker.lastPromptAtKey), t0.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: t0.addingTimeInterval(29.9 * 86_400), defaults: defaults))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: t0.addingTimeInterval(30.0 * 86_400), defaults: defaults))

        // Invalid/non-positive/non-finite/corrupted values still fall back to allowing check
        XCTAssertTrue(UpdateChecker.shouldCheck(now: 1_750_000_000, lastPromptAt: 0))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: 1_750_000_000, lastPromptAt: -100))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: 1_750_000_000, lastPromptAt: .nan))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: 1_750_000_000, lastPromptAt: .infinity))
        defaults.set("corrupted", forKey: UpdateChecker.lastPromptAtKey)
        XCTAssertTrue(UpdateChecker.shouldCheck(now: t0, defaults: defaults))

        // 4. Request configuration & 100% silent failure on non-200 / network errors
        let req = UpdateChecker.makeRequest(current: base)
        XCTAssertEqual(req.url, UpdateChecker.latestReleaseAPI)
        XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(req.timeoutInterval, 10, accuracy: 0.001)
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "NanoParrot/0.1.0")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")

        let okResponse = try XCTUnwrap(HTTPURLResponse(
            url: UpdateChecker.latestReleaseAPI, statusCode: 200, httpVersion: nil, headerFields: nil
        ))
        let rateLimited = try XCTUnwrap(HTTPURLResponse(
            url: UpdateChecker.latestReleaseAPI, statusCode: 403, httpVersion: nil, headerFields: nil
        ))

        let fetched = await UpdateChecker.fetchAvailableUpdate(current: base) { _ in
            (releaseJSON(tag: "v0.3.0"), okResponse)
        }
        XCTAssertEqual(fetched?.version, SemVer(major: 0, minor: 3, patch: 0))

        let limitedResult = await UpdateChecker.fetchAvailableUpdate(current: base) { _ in
            (releaseJSON(tag: "v0.3.0"), rateLimited)
        }
        XCTAssertNil(limitedResult)

        let offlineResult = await UpdateChecker.fetchAvailableUpdate(current: base) { _ in
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertNil(offlineResult)
    }
}
