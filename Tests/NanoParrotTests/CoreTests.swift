import XCTest
@testable import NanoParrotCore

final class CoreTests: XCTestCase {
    func testPingAndRoute() {
        let stats = "5 packets transmitted, 5 packets received, 0.0% packet loss\nround-trip min/avg/max/stddev = 1.1/3.2/6.7/2.0 ms"
        XCTAssertEqual(NetworkProber.parsePing(stats), Measurement(avg: 3.2, jitter: 2, loss: 0))
        XCTAssertEqual(NetworkProber.parsePing(stats.replacingOccurrences(of: "0.0%", with: "40.0%")),
                       Measurement(avg: 3.2, jitter: 2, loss: 40))
        XCTAssertEqual(NetworkProber.parsePing("5 packets transmitted, 0 packets received, 100.0% packet loss"), Measurement())
        XCTAssertTrue(NetworkProber.parsePing("").disconnected)
        XCTAssertNil(NetworkProber.parseRoute("route: not in table"))
        XCTAssertEqual(NetworkProber.parseRoute("  gateway: 203.0.113.1\n interface: en0"), "203.0.113.1")
        XCTAssertFalse(NetworkProber.validHost("-f"))
    }

    func testPriorityAndTitles() {
        func active(_ ms: Double, _ loss: Double = 0) -> Reading {
            .active("example.org", Measurement(avg: ms, loss: loss))
        }
        let down = Reading.active("", Measurement())
        var samples: Samples = [.gateway: down, .direct: down, .proxy: down]
        func check(_ title: String, _ severity: Severity) {
            XCTAssertEqual(DisplayMode.iconOnlyAlertOnIssue.title(samples, download: 0), title)
            XCTAssertEqual(NetworkVerdict(samples).severity, severity)
        }
        check("Wi-Fi 断", .critical)
        samples[.gateway] = active(80)
        check("Wi-Fi 80ms", .warning)
        samples[.gateway] = active(1, 20)
        check("Wi-Fi 20%", .warning)
        samples[.gateway] = active(1)
        check("宽带断", .critical)
        samples[.direct] = active(180)
        check("宽带 180ms", .warning)
        samples[.direct] = active(14, 30)
        check("宽带 30%", .warning)
        samples[.direct] = active(14)
        check("代理断", .critical)
        samples[.proxy] = active(900)
        check("代理 900ms", .warning)
        samples[.proxy] = active(210, 40)
        check("代理 40%", .warning)
        samples[.proxy] = active(210)
        check("", .healthy)
        XCTAssertEqual(DisplayMode.iconAndLatency.title(samples, download: 0), "14/210ms")
        samples[.proxy] = .notConfigured
        check("", .healthy)
        XCTAssertEqual(DisplayMode.iconLatencyAndSpeed.title(samples, download: 1_200_000), "14ms ↓1.2M")
        samples[.proxy] = .disabled
        check("", .healthy)
    }

    func testProxyDiscoveryAndWindow() {
        for key in ["HTTP", "HTTPS", "SOCKS"] {
            let config: [String: Any] = [key + "Enable": 1, key + "Proxy": "example.org", key + "Port": 443]
            XCTAssertEqual(Endpoint.discover(config), Endpoint(host: "example.org", port: 443, socks: key == "SOCKS"))
        }
        XCTAssertNil(Endpoint.discover([:]))
        var window = ProxyWindow()
        let result = window.append([10, nil, 30])
        XCTAssertEqual(result.avgLatencyMs, 20)
        XCTAssertEqual(result.jitterMs, 10)
        XCTAssertEqual(result.loss, 100.0 / 3)
        for _ in 0..<3 { _ = window.append([2, 3, 4]) }
        XCTAssertEqual(window.append([2, 3, 4]).loss, 0)
        let outage = window.append([nil, nil, nil])
        XCTAssertEqual(outage.loss, 25)
        XCTAssertTrue(outage.disconnected)
    }

    func testCPUAndCounters() {
        XCTAssertEqual(SystemMetrics.fps(cpu: 0), 1.5)
        XCTAssertEqual(SystemMetrics.fps(cpu: 100), 15)
        for i in 1...100 {
            XCTAssertGreaterThan(SystemMetrics.fps(cpu: Double(i)), SystemMetrics.fps(cpu: Double(i - 1)))
        }
        XCTAssertEqual(SystemMetrics.delta(20, .max - 4), 25)
        XCTAssertEqual(SystemMetrics.delta(0, 10000), 0)
        var metrics = SystemMetrics()
        metrics.sample()
        metrics.sample()
        XCTAssertTrue((0...100).contains(metrics.cpu))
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
    }
}
