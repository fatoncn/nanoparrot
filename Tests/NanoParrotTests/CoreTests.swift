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
        let stats = "5 packets transmitted, 5 packets received, 0.0% packet loss\nround-trip min/avg/max/stddev = 1.1/3.2/6.7/2.0 ms"
        XCTAssertEqual(NetworkProber.parsePing(stats), Measurement(avg: 3.2, jitter: 2, loss: 0))
        XCTAssertEqual(NetworkProber.parsePing(stats.replacingOccurrences(of: "0.0%", with: "40.0%")),
                       Measurement(avg: 3.2, jitter: 2, loss: 40))
        let singlePacketNan = "1 packets transmitted, 1 packets received, 0.0% packet loss\nround-trip min/avg/max/stddev = 12.068/12.068/12.068/nan ms"
        let parsedNan = NetworkProber.parsePing(singlePacketNan)
        XCTAssertEqual(parsedNan, Measurement(avg: 12.068, jitter: 0, loss: 0))
        XCTAssertFalse(parsedNan.disconnected)
        XCTAssertEqual(NetworkProber.parsePing("5 packets transmitted, 0 packets received, 100.0% packet loss"), Measurement())
        XCTAssertTrue(NetworkProber.parsePing("").disconnected)
        XCTAssertNil(NetworkProber.parseRoute("route: not in table"))
        XCTAssertEqual(NetworkProber.parseRoute("  gateway: 203.0.113.1\n interface: en0"), "203.0.113.1")
        XCTAssertFalse(NetworkProber.validHost("-f"))
        XCTAssertFalse(NetworkProber.validHost("::1"))
        XCTAssertFalse(NetworkProber.validHost("2001:db8::1"))
        XCTAssertFalse(NetworkProber.validHost("example.org:8080"))
        XCTAssertTrue(NetworkProber.validHost("223.5.5.5"))
        XCTAssertTrue(NetworkProber.validSettings(
            direct: "  223.5.5.5 \n",
            manual: true,
            host: "\texample.org ",
            port: " 8080\n"
        ))
        XCTAssertFalse(NetworkProber.validSettings(direct: " ::1 ", manual: false))
        XCTAssertFalse(NetworkProber.validSettings(direct: "223.5.5.5", manual: true, host: " ::1 ", port: "8080"))
        XCTAssertFalse(NetworkProber.validSettings(direct: "   ", manual: false))
    }

    func testRouteWallClockRefresh() async {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_700_000_000)
            var output = "  gateway: 203.0.113.1\n interface: en0"
            var calls = 0
        }
        let state = State()
        let prober = NetworkProber(
            now: { state.lock.withLock { state.now } },
            fetchRoute: {
                state.lock.withLock {
                    state.calls += 1
                    return state.output
                }
            }
        )

        let first = await prober.resolveGateway()
        XCTAssertEqual(first, "203.0.113.1")
        XCTAssertEqual(state.calls, 1)

        state.lock.withLock {
            state.output = "  gateway: 198.51.100.1\n interface: en0"
            state.now = state.now.addingTimeInterval(59)
        }
        let cached = await prober.resolveGateway()
        XCTAssertEqual(cached, "203.0.113.1")
        XCTAssertEqual(state.calls, 1)

        state.lock.withLock {
            state.now = state.now.addingTimeInterval(1)
        }
        let refreshedAfter60s = await prober.resolveGateway()
        XCTAssertEqual(refreshedAfter60s, "198.51.100.1")
        XCTAssertEqual(state.calls, 2)

        state.lock.withLock {
            state.output = "  gateway: 198.51.100.254\n interface: en0"
            state.now = state.now.addingTimeInterval(5)
        }
        let forced = await prober.resolveGateway(refresh: true)
        XCTAssertEqual(forced, "198.51.100.254")
        XCTAssertEqual(state.calls, 3)

        // Verify >30s wall-clock gap and wake: true reset stale rolling windows and resample 3 fresh packets
        final class ProbeMock: @unchecked Sendable {
            let lock = NSLock()
            var now = Date(timeIntervalSince1970: 1_700_000_000)
            var rtt: Double? = nil
            var pingCalls = 0
        }
        let mock = ProbeMock()
        let gapProber = NetworkProber(
            now: { mock.lock.withLock { mock.now } },
            fetchRoute: { "  gateway: 203.0.113.1\n interface: en0" },
            pingOne: { _ in
                mock.lock.withLock {
                    mock.pingCalls += 1
                    return mock.rtt
                }
            }
        )
        let failedRound = await gapProber.probe(direct: "223.5.5.5", proxy: .disabled, url: NetworkProber.defaultURL)
        XCTAssertEqual(failedRound[.gateway]?.measurement?.loss, 100)
        XCTAssertEqual(mock.pingCalls, 6) // 3 gateway + 3 direct on initial empty window

        // Advance >30s and restore healthy RTT -> stale failures cleared, resamples 3+3 packets with 0% loss
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(35)
            mock.rtt = 12
            mock.pingCalls = 0
        }
        let afterGap = await gapProber.probe(direct: "223.5.5.5", proxy: .disabled, url: NetworkProber.defaultURL)
        XCTAssertEqual(afterGap[.gateway]?.measurement?.loss, 0)
        XCTAssertEqual(afterGap[.direct]?.measurement?.loss, 0)
        XCTAssertEqual(mock.pingCalls, 6)

        // Inject 1 failure in normal 3s cycle (1+1 packets -> 1/4 = 25% loss), then wake: true resets and resamples 3+3
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(3)
            mock.rtt = nil
            mock.pingCalls = 0
        }
        let withDrop = await gapProber.probe(direct: "223.5.5.5", proxy: .disabled, url: NetworkProber.defaultURL)
        XCTAssertEqual(mock.pingCalls, 2)
        XCTAssertEqual(withDrop[.gateway]?.measurement?.loss, 25)

        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(1)
            mock.rtt = 10
            mock.pingCalls = 0
        }
        let afterWake = await gapProber.probe(
            direct: "223.5.5.5",
            proxy: .disabled,
            url: NetworkProber.defaultURL,
            refresh: true,
            wake: true
        )
        XCTAssertEqual(mock.pingCalls, 6)
        XCTAssertEqual(afterWake[.gateway]?.measurement?.loss, 0)
        XCTAssertEqual(afterWake[.direct]?.measurement?.loss, 0)

        // discardPendingInterval drops buffered pre-sleep interval samples so they cannot leak into post-wake writes
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(3)
            mock.rtt = nil
        }
        _ = await gapProber.probe(direct: "223.5.5.5", proxy: .disabled, url: NetworkProber.defaultURL)
        await gapProber.discardPendingInterval()
        mock.lock.withLock {
            mock.now = mock.now.addingTimeInterval(3)
            mock.rtt = 11
        }
        _ = await gapProber.probe(direct: "223.5.5.5", proxy: .disabled, url: NetworkProber.defaultURL)
        let cleanDrained = await gapProber.drainIntervalReadings()
        XCTAssertEqual(cleanDrained[.gateway]?.measurement?.loss, 0)
        XCTAssertEqual(cleanDrained[.direct]?.measurement?.loss, 0)

        // Pure predicates: shouldRecordHistory (including wall-clock rollback) & isProbeInterruptedBySleep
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
        func active(_ ms: Double, _ loss: Double = 0) -> Reading {
            .active("example.org", Measurement(avg: ms, loss: loss))
        }
        let down = Reading.active("", Measurement())
        var samples: Samples = [.gateway: down, .direct: down, .proxy: down]
        func check(_ title: String, _ detail: String, _ severity: Severity, culprit: Layer? = nil, system: SystemAlert? = nil) {
            XCTAssertEqual(DisplayMode.iconOnlyAlertOnIssue.title(samples, download: 0, system: system), title)
            let verdict = NetworkVerdict(samples, system: system)
            XCTAssertEqual(verdict.alert, title)
            XCTAssertEqual(verdict.detail, detail)
            XCTAssertEqual(verdict.severity, severity)
            XCTAssertEqual(verdict.culprit, culprit)
        }
        // 1. Disconnected network outranks memoryCritical & cpuSustained
        check("内网断", "内网断开", .critical, culprit: .gateway, system: .memoryCritical)
        samples[.gateway] = active(80)
        check("宽带断", "宽带断开", .critical, culprit: .direct, system: .memoryCritical)
        samples[.direct] = active(14)
        check("代理断", "代理断开", .critical, culprit: .proxy, system: .memoryCritical)

        // 2. memoryCritical & cpuSustained outrank degraded network (warning) -> culprit is nil
        samples[.proxy] = active(900)
        check("内存", "内存压力严重", .critical, culprit: nil, system: .memoryCritical)
        check("CPU", "CPU 持续满载 96%", .warning, culprit: nil, system: .cpuSustained(95.6))
        XCTAssertEqual(DisplayMode.iconAndLatency.title(samples, download: 0, system: .cpuSustained(95.6)), "CPU")

        // 3. Degraded network (loss >= 20% or avg >= limit): gateway -> direct -> proxy
        check("内网", "内网延迟 80ms", .warning, culprit: .gateway)
        samples[.gateway] = active(1, 20)
        check("内网", "内网丢包 20%", .warning, culprit: .gateway)
        samples[.gateway] = active(1)
        samples[.direct] = active(180)
        check("宽带", "宽带延迟 180ms", .warning, culprit: .direct)
        samples[.direct] = active(14, 30)
        check("宽带", "宽带丢包 30%", .warning, culprit: .direct)
        samples[.direct] = active(14)
        check("代理", "代理延迟 900ms", .warning, culprit: .proxy)
        samples[.proxy] = active(210, 40)
        check("代理", "代理丢包 40%", .warning, culprit: .proxy)

        // 4. All healthy
        samples[.proxy] = active(210)
        check("", "", .healthy, culprit: nil)
        XCTAssertEqual(DisplayMode.iconAndLatency.title(samples, download: 0), "14/210ms")
        samples[.proxy] = .notConfigured
        check("", "", .healthy, culprit: nil)
        XCTAssertEqual(DisplayMode.iconLatencyAndSpeed.title(samples, download: 1_200_000), "14ms ↓1.2M")
        samples[.proxy] = .disabled
        check("", "", .healthy, culprit: nil)
        XCTAssertEqual(Layer.allCases.map(\.label), ["内网", "宽带", "代理"])
        XCTAssertEqual(Layer.allCases.map(\.chartMinScale), [40, 90, 450])
        XCTAssertEqual(Layer.allCases.map(\.warningLimit), [80, 180, 900])
    }

    func testSystemAlertTracker() {
        // Memory pressure: level 2 for 10s never alerts; level 4 triggers only on 5th consecutive second and clears immediately on < 4
        var memTracker = SystemAlertTracker()
        for _ in 0..<10 {
            XCTAssertNil(memTracker.update(cpu: 20, memoryPressure: 2))
        }
        for _ in 0..<4 {
            XCTAssertNil(memTracker.update(cpu: 20, memoryPressure: 4))
        }
        let memAlert = memTracker.update(cpu: 20, memoryPressure: 4)
        XCTAssertEqual(memAlert, .memoryCritical)
        let memVerdict = NetworkVerdict([:], system: memAlert)
        XCTAssertEqual(memVerdict.alert, "内存")
        XCTAssertEqual(memVerdict.detail, "内存压力严重")
        XCTAssertEqual(memVerdict.severity, .critical)
        XCTAssertNil(memTracker.update(cpu: 20, memoryPressure: 2))

        // CPU sustained full load: 98% for 29s never alerts; 30th second triggers; 88% holds hysteresis; < 85% 30s average clears
        var cpuTracker = SystemAlertTracker()
        for _ in 0..<29 {
            XCTAssertNil(cpuTracker.update(cpu: 98, memoryPressure: 1))
        }
        let triggered = cpuTracker.update(cpu: 98, memoryPressure: 1)
        XCTAssertEqual(triggered, .cpuSustained(98))
        let cpuVerdict = NetworkVerdict([:], system: triggered)
        XCTAssertEqual(cpuVerdict.alert, "CPU")
        XCTAssertEqual(cpuVerdict.detail, "CPU 持续满载 98%")
        XCTAssertEqual(cpuVerdict.severity, .warning)

        // Hysteresis holds at 88% (30s rolling avg stays >= 88% >= 85%, 5s avg is 88% >= 75%)
        for _ in 0..<30 {
            let held = cpuTracker.update(cpu: 88, memoryPressure: 1)
            XCTAssertNotNil(held)
        }
        // Dropping to 80% brings 30s rolling average below 85% (still >= 75% on 5s avg), clearing the alert
        var clearedBy30s = false
        for _ in 0..<30 {
            if cpuTracker.update(cpu: 80, memoryPressure: 1) == nil {
                clearedBy30s = true
                break
            }
        }
        XCTAssertTrue(clearedBy30s)

        // Fast recovery path: 5 consecutive samples < 75% clears even while 30s average is still >= 85%
        var fastTracker = SystemAlertTracker()
        for _ in 0..<30 { _ = fastTracker.update(cpu: 98, memoryPressure: 1) }
        XCTAssertNotNil(fastTracker.update(cpu: 98, memoryPressure: 1))
        for _ in 0..<4 {
            // 4th sample gives recent-5 [98, 70, 70, 70, 70] -> avg 75.6% >= 75%
            XCTAssertNotNil(fastTracker.update(cpu: 70, memoryPressure: 1))
        }
        // 5th sample gives recent-5 [70, 70, 70, 70, 70] -> avg 70% < 75% while 30s avg is 93.3% >= 85% -> clears!
        // Subsequent 25 samples at 70% must NEVER re-trigger oscillation while 30s average decays
        for _ in 5...30 {
            XCTAssertNil(fastTracker.update(cpu: 70, memoryPressure: 1))
        }

        // Also verify 30x 100% -> 30x 70% zero oscillation and reset() behavior
        var maxTracker = SystemAlertTracker()
        for _ in 0..<30 { _ = maxTracker.update(cpu: 100, memoryPressure: 1) }
        for i in 1...30 {
            let alert = maxTracker.update(cpu: 70, memoryPressure: 1)
            if i < 5 {
                XCTAssertNotNil(alert)
            } else {
                XCTAssertNil(alert, "Unexpected oscillation at step \(i)")
            }
        }
        for _ in 0..<5 { _ = maxTracker.update(cpu: 99, memoryPressure: 4) }
        XCTAssertEqual(maxTracker.update(cpu: 99, memoryPressure: 4), .memoryCritical)
        maxTracker.reset()
        XCTAssertNil(maxTracker.update(cpu: 99, memoryPressure: 4))

        // Nil CPU diff (e.g. first post-wake baseline tick or transient read failure) neither advances CPU window early nor clears active CPU alert
        var wakeTracker = SystemAlertTracker()
        XCTAssertNil(wakeTracker.update(cpu: nil, memoryPressure: 1))
        for _ in 0..<29 {
            XCTAssertNil(wakeTracker.update(cpu: 98, memoryPressure: 1))
        }
        XCTAssertEqual(wakeTracker.update(cpu: 98, memoryPressure: 1), .cpuSustained(98))

        var active92 = SystemAlertTracker()
        for _ in 0..<30 { _ = active92.update(cpu: 92, memoryPressure: 1) }
        XCTAssertEqual(active92.update(cpu: 92, memoryPressure: 1), .cpuSustained(92))
        XCTAssertEqual(active92.update(cpu: nil, memoryPressure: 1), .cpuSustained(92))
    }

    func testProxyDiscoveryAndWindow() {
        for key in ["HTTP", "HTTPS", "SOCKS"] {
            let config: [String: Any] = [key + "Enable": 1, key + "Proxy": "example.org", key + "Port": 443]
            XCTAssertEqual(Endpoint.discover(config), Endpoint(host: "example.org", port: 443, socks: key == "SOCKS"))
        }
        XCTAssertNil(Endpoint.discover([:]))

        // 20-sample rolling window: 1 drop out of 20 -> 5%, persists until sliding out after 20 new samples
        var window = SampleWindow()
        XCTAssertTrue(window.isEmpty)
        for _ in 0..<19 { _ = window.append([20]) }
        let singleLoss = window.append([nil])
        XCTAssertFalse(window.isEmpty)
        XCTAssertEqual(singleLoss.loss, 5.0, accuracy: 0.001)
        XCTAssertFalse(singleLoss.disconnected)

        for _ in 0..<19 {
            let stillInWindow = window.append([20])
            XCTAssertEqual(stillInWindow.loss, 5.0, accuracy: 0.001)
            XCTAssertFalse(stillInWindow.disconnected)
        }
        let slidOut = window.append([20])
        XCTAssertEqual(slidOut.loss, 0.0, accuracy: 0.001)
        XCTAssertFalse(slidOut.disconnected)

        // 3 consecutive trailing failures immediately report disconnected == true even with 17 prior successes (15% loss)
        var outageWindow = SampleWindow()
        for _ in 0..<17 { _ = outageWindow.append([15]) }
        XCTAssertFalse(outageWindow.append([nil]).disconnected)
        XCTAssertFalse(outageWindow.append([nil]).disconnected)
        let outage = outageWindow.append([nil])
        XCTAssertEqual(outage.loss, 15.0, accuracy: 0.001)
        XCTAssertTrue(outage.disconnected)
        XCTAssertEqual(NetworkVerdict([.direct: .active("223.5.5.5", outage)]).severity, .critical)

        // Recovering 1 sample clears disconnected while retaining rolling loss
        let recovered = outageWindow.append([18])
        XCTAssertFalse(recovered.disconnected)
        XCTAssertEqual(recovered.loss, 15.0, accuracy: 0.001)

        // Average and jitter use up to the last 5 non-nil samples
        var recent5 = SampleWindow()
        _ = recent5.append([900, 800, 700, 10, 20, nil, 30, 40, 50])
        let stats = recent5.append([nil])
        XCTAssertEqual(stats.avgLatencyMs ?? -1, 30.0, accuracy: 0.001)
        XCTAssertEqual(stats.jitterMs ?? -1, sqrt(200), accuracy: 0.001)
        XCTAssertEqual(stats.loss, 20.0, accuracy: 0.001)
        XCTAssertFalse(stats.disconnected)

        // All-nil window reports 100% loss and disconnected
        var allDown = SampleWindow()
        let fullLoss = allDown.append([nil, nil])
        XCTAssertEqual(fullLoss.loss, 100.0, accuracy: 0.001)
        XCTAssertNil(fullLoss.avgLatencyMs)
        XCTAssertTrue(fullLoss.disconnected)

        // Independent 15s interval buffer does not carry prior 60s rolling drops into subsequent clean 15s intervals
        var rolling = SampleWindow()
        var interval = IntervalBuffer()
        let batch1: [Double?] = [10, nil, 20, 20, 30]
        _ = rolling.append(batch1)
        interval.append(batch1)
        let firstInterval = try? XCTUnwrap(interval.drain())
        XCTAssertEqual(firstInterval?.loss ?? -1, 20.0, accuracy: 0.001)
        XCTAssertEqual(firstInterval?.avgLatencyMs ?? -1, 20.0, accuracy: 0.001)
        XCTAssertTrue(interval.isEmpty)
        XCTAssertNil(interval.drain())

        let batch2: [Double?] = [12, 14, 16, 18, 20]
        let rollingAfterClean = rolling.append(batch2)
        interval.append(batch2)
        let secondInterval = try? XCTUnwrap(interval.drain())
        XCTAssertEqual(rollingAfterClean.loss, 10.0, accuracy: 0.001) // 60s rolling still tracks 1/10
        XCTAssertEqual(secondInterval?.loss ?? -1, 0.0, accuracy: 0.001) // clean 15s interval records 0% loss
        XCTAssertEqual(secondInterval?.avgLatencyMs ?? -1, 16.0, accuracy: 0.001)
        XCTAssertEqual(secondInterval?.jitterMs ?? -1, sqrt(8), accuracy: 0.001)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let firstTx = ProxyTransactionTiming(
            requestStart: base,
            responseStart: base.addingTimeInterval(1.2),
            responseEnd: base.addingTimeInterval(1.25)
        )
        let lastTx = ProxyTransactionTiming(
            requestStart: base.addingTimeInterval(1.5),
            responseStart: base.addingTimeInterval(1.74),
            responseEnd: base.addingTimeInterval(1.75)
        )
        XCTAssertEqual(NetworkProber.transactionRTTMs([firstTx, lastTx], fallback: 1800), 250, accuracy: 0.001)

        let startOnlyResponse = ProxyTransactionTiming(
            requestStart: base,
            responseStart: base.addingTimeInterval(0.31),
            responseEnd: nil
        )
        XCTAssertEqual(NetworkProber.transactionRTTMs([startOnlyResponse], fallback: 1500), 310, accuracy: 0.001)

        let missingRequest = ProxyTransactionTiming(
            requestStart: nil,
            responseStart: base.addingTimeInterval(0.2),
            responseEnd: base.addingTimeInterval(0.21)
        )
        XCTAssertEqual(NetworkProber.transactionRTTMs([missingRequest], fallback: 420), 420, accuracy: 0.001)
        XCTAssertEqual(NetworkProber.transactionRTTMs([], fallback: 380), 380, accuracy: 0.001)

        let negativeDelta = ProxyTransactionTiming(
            requestStart: base.addingTimeInterval(0.5),
            responseStart: base.addingTimeInterval(0.4),
            responseEnd: base.addingTimeInterval(0.45)
        )
        XCTAssertEqual(NetworkProber.transactionRTTMs([negativeDelta], fallback: 500), 0, accuracy: 0.001)
        XCTAssertEqual(NetworkProber.transactionRTTMs([], fallback: -25), 0, accuracy: 0.001)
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
        let store = try HistoryStore(path: ":memory:")
        for (seconds, latency) in [(89, 10.0), (88, 30.0), (950, 50.0)] {
            try await store.record([.direct: .active("", Measurement(avg: latency, loss: latency))],
                                   at: now.addingTimeInterval(-Double(seconds)))
        }
        try await store.record([.direct: .active("", Measurement()), .proxy: .notConfigured], at: now)
        let buckets = try await store.buckets(layer: .direct, window: .quarter, now: now)
        XCTAssertEqual(buckets.count, 2)
        XCTAssertEqual(buckets.first?.average, 20)
        XCTAssertEqual(buckets.first?.maximum, 30)
        XCTAssertEqual(buckets.first?.loss, 20)
        XCTAssertNil(buckets.last?.average)
        XCTAssertEqual(buckets.last?.loss, 100)
        for window in [HistoryWindow.hour, .day, .week] {
            let rows = try await store.buckets(layer: .direct, window: window, now: now)
            XCTAssertEqual(rows.reduce(0) { $0 + $1.samples }, 4)
        }
        let proxy = try await store.buckets(layer: .proxy, window: .week, now: now)
        XCTAssertTrue(proxy.isEmpty)
        try await store.prune(now: now.addingTimeInterval(30 * 86400))
        let kept = try await store.buckets(layer: .direct, window: .week, now: now)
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
            try await initial.record([.direct: .active("", Measurement(avg: 12, loss: 0))], at: now)
        }
        for item in (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? [] {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: item.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)
        do {
            let readonlyStore = try HistoryStore(path: dbFile.path)
            try await readonlyStore.record([.direct: .active("", Measurement(avg: 15, loss: 0))], at: now)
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
            data: releaseJSON(tag: "v0.2.1"), current: UpdateChecker.fallbackVersion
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
