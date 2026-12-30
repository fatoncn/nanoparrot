import AppKit
import SQLite3
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

extension GatewayProber {
    /// 测试不得探测真实网关。
    static var stub: GatewayProber {
        GatewayProber(fetchRoute: { "  gateway: 192.0.2.1" }, pingOne: { _ in 3 })
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    func update<Result>(_ body: (inout Value) -> Result) -> Result { lock.withLock { body(&stored) } }
}

final class ThreeLayerTests: XCTestCase {
    private var tempSuites: [String] = []

    override func tearDown() {
        for suite in tempSuites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        tempSuites.removeAll()
        super.tearDown()
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "com.fatoncn.nanoparrot.threelayer.\(UUID().uuidString)"
        tempSuites.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func store(_ sites: [ProbeSite], in defaults: UserDefaults) throws {
        defaults.set(String(decoding: try JSONEncoder().encode(sites), as: UTF8.self), forKey: ProbeSiteStore.sitesKey)
    }

    private func reading(_ site: ProbeSite, _ avg: Double?) -> SiteReading {
        SiteReading(site: site, target: site.url, measurement: avg.map {
            Measurement(avg: $0, loss: 0, disconnected: false, severity: .healthy)
        } ?? Measurement())
    }

    // MARK: - 网关

    func testGatewayRouteCacheAddressChangeAndRecording() async throws {
        let now = Box(Date(timeIntervalSince1970: 1_700_000_000))
        let route = Box("  gateway: 192.0.2.1\n interface: en0")
        let routeCalls = Box(0)
        let pings = Box<[String]>([])
        let rtt = Box<Double?>(3)
        let prober = GatewayProber(
            now: { now.value },
            fetchRoute: { routeCalls.update { $0 += 1 }; return route.value },
            pingOne: { host in pings.update { $0.append(host) }; return rtt.value }
        )
        func probe(after seconds: TimeInterval = 2, manual: Bool = false, wake: Bool = false) async -> GatewayProbeResult? {
            now.update { $0 += seconds }
            return await prober.probe(manual: manual, wake: wake)
        }

        // 首次 3 包并立即落库；常规每拍 1 包，约 15 秒落库一次
        let first = await probe()
        XCTAssertEqual(first?.reading.address, "192.0.2.1")
        XCTAssertEqual(first?.reading.measurement?.avgLatencyMs, 3)
        XCTAssertEqual(first?.history?.avgLatencyMs, 3)
        XCTAssertEqual(pings.value.count, 3)
        var recorded = 0
        for _ in 0..<8 where await probe()?.history != nil { recorded += 1 }
        XCTAssertEqual(pings.value.count, 11)
        XCTAssertEqual(recorded, 1)
        XCTAssertEqual(routeCalls.value, 1)

        // 手动刷新重查路由并发 3 包；换网关后清空旧窗口
        rtt.value = nil
        _ = await probe(manual: true)
        XCTAssertEqual(routeCalls.value, 2)
        XCTAssertEqual(pings.value.count, 14)
        route.value = "  gateway: 198.51.100.1"
        rtt.value = 5
        let cached = await probe()
        XCTAssertEqual(cached?.reading.address, "192.0.2.1", "60 秒内沿用已识别的网关")
        var switched: GatewayProbeResult?
        for _ in 0..<30 { switched = await probe() }
        XCTAssertEqual(switched?.reading.address, "198.51.100.1")
        XCTAssertEqual(switched?.reading.measurement?.loss, 0, "换网关后不得沿用旧窗口的丢包")

        // 睡眠间隙、唤醒、时钟回退都重查路由并清窗口
        rtt.value = nil
        _ = await probe()
        rtt.value = 5
        for (seconds, wake) in [(40.0, false), (2.0, true), (-10.0, false)] {
            let calls = routeCalls.value
            let sent = pings.value.count
            let result = await probe(after: seconds, wake: wake)
            XCTAssertEqual(routeCalls.value, calls + 1)
            XCTAssertEqual(pings.value.count, sent + 3)
            XCTAssertEqual(result?.reading.measurement?.loss, 0)
        }
    }

    func testGatewayMissingOrSilentNeverReportsPublicOutage() async {
        let noRoute = await GatewayProber(
            fetchRoute: { "route: writing to routing socket: not in table" },
            pingOne: { _ in XCTFail("没有网关时不应探测"); return nil }
        ).probe()
        XCTAssertEqual(noRoute, GatewayProbeResult(reading: .noRoute, history: nil))
        XCTAssertEqual(noRoute?.reading.status.text, "未检出")

        let silent = await GatewayProber(fetchRoute: { "gateway: 192.0.2.1" }, pingOne: { _ in nil }).probe()
        XCTAssertEqual(silent?.reading.status, LayerStatus(text: "无响应", severity: .warning))
        XCTAssertEqual(silent?.history?.loss, 100)

        let sites = ProbeSite.defaultSites
        let healthy = sites.map { reading($0, 20) }
        for (gateway, note) in [(GatewayReading.noRoute, "未检出网关"), (silent!.reading, "内网无响应")] {
            let online = NetworkStatus(healthy, gateway: gateway)
            XCTAssertEqual(online.verdict.severity, .healthy)
            XCTAssertEqual(online.badgeText, "网络正常")
            XCTAssertEqual(online.tooltip, "NanoParrot · \(note)")
            XCTAssertEqual(DisplayMode.iconAndLatency.title(healthy, download: 0), "20/20ms")

            let offline = NetworkStatus(sites.map { reading($0, nil) }, gateway: gateway)
            XCTAssertEqual(offline.verdict.alert, "断网")
            XCTAssertEqual(offline.badgeText, "所有探测站点均断开")
            XCTAssertEqual(offline.tooltip, "所有探测站点均断开 · \(note)")
        }
        let throttled = NetworkStatus(healthy, gateway: .noRoute, system: .cpuSustained(98, thermallyThrottled: true))
        XCTAssertEqual(throttled.badgeText, "CPU 满载降频 98%", "胶囊用短句")
        XCTAssertEqual(throttled.tooltip, "CPU 持续满载 98%，并已触发系统热降频 · 未检出网关", "悬停提示保留全文")
        XCTAssertEqual(NetworkStatus([], gateway: .pending).badgeText, "探测中")
    }

    func testGatewayParsersAndSupersededProbe() async {
        XCTAssertEqual(GatewayProber.parseRoute("  gateway: 203.0.113.1\n interface: en0"), "203.0.113.1")
        XCTAssertNil(GatewayProber.parseRoute("  gateway: link#12"))
        XCTAssertNil(GatewayProber.parseRoute("  gateway: 2001:db8::1"))
        XCTAssertEqual(GatewayProber.parsePing("1 packets transmitted\nround-trip min/avg/max/stddev = 1.1/2.5/3.0/0.1 ms"), 2.5)
        XCTAssertNil(GatewayProber.parsePing("1 packets transmitted, 0 packets received, 100.0% packet loss"))

        let prober = GatewayProber(fetchRoute: { "gateway: 192.0.2.1" }, pingOne: { _ in
            try? await Task.sleep(nanoseconds: 60_000_000)
            return 4
        })
        async let old = prober.probe()
        try? await Task.sleep(nanoseconds: 20_000_000)
        let latest = await prober.probe(manual: true)
        let superseded = await old
        XCTAssertNil(superseded)
        XCTAssertEqual(latest?.reading.measurement?.avgLatencyMs, 4)
    }

    @MainActor
    func testMonitorRecordsGatewayWithoutBlockingSites() async throws {
        let history = try HistoryStore(path: ":memory:")
        let release = Box(false)
        let gateway = GatewayProber(fetchRoute: { "gateway: 192.0.2.1" }, pingOne: { _ in
            while !release.value, !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            return 4
        })
        let monitor = Monitor(
            defaults: try makeDefaults(), prober: NetworkProber(proxySettingsReader: { [:] }, executor: { _ in 20 }),
            gatewayProber: gateway, history: history
        )
        defer { monitor.stop() }
        monitor.start()
        try await waitUntil { monitor.readings.allSatisfy { $0.measurement != nil } }
        XCTAssertEqual(monitor.gatewayReading, .pending, "网关仍在途时站点已完成探测")

        release.value = true
        try await waitUntil { monitor.gatewayReading.address == "192.0.2.1" }
        monitor.selectedLayer = .gateway
        try await waitUntil {
            monitor.loadChart()
            return monitor.series.first?.slot == 0 && monitor.series.first?.average == 4
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("等待超时", line: line) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - 配置迁移与分层上限

    func testMigrationReplacesUntouchedLegacyDefaultsOnceAboveUsedSlots() throws {
        // 全新安装，或从未改动的 v0.2.4 配置（有 JSON 与没有 JSON 两种存法）；新槽位取高水位与库内最大槽位的较大者
        for (hasJSON, nextSlot, historySlot, githubSlot) in [
            (true, 0, 3, 4), (true, 8, 3, 8), (false, 0, 11, 12), (false, 0, 0, 4)
        ] {
            let defaults = try makeDefaults()
            if hasJSON { try store(ProbeSite.legacyDefaultSites, in: defaults) }
            if nextSlot > 0 { defaults.set(nextSlot, forKey: ProbeSiteStore.nextSlotKey) }
            XCTAssertTrue(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: historySlot))
            let sites = ProbeSiteStore.loadSites(defaults: defaults)
            XCTAssertEqual(sites.map(\.name), ["大陆", "海外", "Google", "GitHub"])
            XCTAssertEqual(sites.map(\.storageSlot), [1, 3, 2, githubSlot])
            XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), githubSlot + 1)

            // 用户删除、停用后不再加回；恢复默认时沿用原槽位
            _ = try ProbeSiteStore.deleteSite(id: "proxy-github", defaults: defaults).get()
            _ = try ProbeSiteStore.setSiteEnabled(id: "proxy-exit", isEnabled: false, defaults: defaults).get()
            let edited = ProbeSiteStore.loadSites(defaults: defaults)
            XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 50))
            XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), edited)
            XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults), sites)
        }
    }

    /// 按 v0.2.5 实际写入的键还原存量配置。
    private func makeV025Defaults(_ sites: [ProbeSite], cloudflareSlot: Int, githubSlot: Int) throws -> UserDefaults {
        let defaults = try makeDefaults()
        try store(sites, in: defaults)
        defaults.set(true, forKey: ProbeSiteStore.migrationKey)
        defaults.set(["proxy-cloudflare": cloudflareSlot, "proxy-github": githubSlot], forKey: ProbeSiteStore.defaultSlotsKey)
        defaults.set(githubSlot + 1, forKey: ProbeSiteStore.nextSlotKey)
        return defaults
    }

    /// 输入为 v0.2.5 实际写出的键值，全部写成字面量：不经过生产代码里的 v0.2.5 模板，模板写错时本用例会失败。
    func testRecordedV025PreferencesDropCloudflare() throws {
        let defaults = try makeDefaults()
        defaults.set(#"""
        [{"routePolicy":"direct","url":"https:\/\/connect.rom.miui.com\/generate_204","isEnabled":true,"storageSlot":1,"name":"大陆","isBuiltIn":true,"id":"cn-direct"},
        {"routePolicy":"direct","isBuiltIn":true,"isEnabled":true,"url":"https:\/\/detectportal.firefox.com\/success.txt","id":"global-direct","storageSlot":3,"name":"海外"},
        {"routePolicy":"proxy","isBuiltIn":true,"isEnabled":true,"url":"https:\/\/www.gstatic.com\/generate_204","id":"proxy-exit","storageSlot":2,"name":"Google"},
        {"routePolicy":"proxy","isBuiltIn":true,"isEnabled":true,"url":"https:\/\/cp.cloudflare.com\/generate_204","id":"proxy-cloudflare","storageSlot":4,"name":"Cloudflare"},
        {"routePolicy":"proxy","url":"https:\/\/github.githubassets.com\/favicons\/favicon.svg","isEnabled":true,"storageSlot":5,"name":"GitHub","isBuiltIn":true,"id":"proxy-github"}]
        """#, forKey: "probeSitesJSON")
        defaults.set(true, forKey: "probeSitesThreeLayerMigrated")
        defaults.set(["proxy-cloudflare": 4, "proxy-github": 5], forKey: "probeDefaultSiteSlots")
        defaults.set(6, forKey: "nextProbeSiteSlot")

        XCTAssertTrue(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 5))
        let sites = ProbeSiteStore.loadSites(defaults: defaults)
        XCTAssertEqual(sites.map(\.id), ["cn-direct", "global-direct", "proxy-exit", "proxy-github"])
        XCTAssertEqual(sites.map(\.name), ["大陆", "海外", "Google", "GitHub"])
        XCTAssertEqual(sites.map(\.url), [
            "https://connect.rom.miui.com/generate_204", "https://detectportal.firefox.com/success.txt",
            "https://www.gstatic.com/generate_204", "https://github.githubassets.com/favicons/favicon.svg"
        ])
        XCTAssertEqual(sites.map(\.storageSlot), [1, 3, 2, 5])
        XCTAssertEqual(sites.map(\.routePolicy), [.direct, .direct, .proxy, .proxy])
        XCTAssertTrue(sites.allSatisfy { $0.isEnabled && $0.isBuiltIn })
        XCTAssertEqual(defaults.integer(forKey: "nextProbeSiteSlot"), 6)
        XCTAssertEqual(defaults.dictionary(forKey: "probeDefaultSiteSlots") as? [String: Int], ["proxy-github": 5])
    }

    func testUntouchedV025DefaultsDropCloudflareOnce() throws {
        for (cloudflareSlot, githubSlot) in [(4, 5), (12, 13)] {
            let old = ProbeSite.v025DefaultSites(cloudflareSlot: cloudflareSlot, githubSlot: githubSlot)
            XCTAssertEqual(old.map(\.name), ["大陆", "海外", "Google", "Cloudflare", "GitHub"])
            let defaults = try makeV025Defaults(old, cloudflareSlot: cloudflareSlot, githubSlot: githubSlot)
            XCTAssertTrue(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: githubSlot))
            let trimmed = ProbeSiteStore.loadSites(defaults: defaults)
            XCTAssertEqual(trimmed, old.filter { $0.id != "proxy-cloudflare" })
            XCTAssertEqual(trimmed.map(\.storageSlot), [1, 3, 2, githubSlot])
            XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), githubSlot + 1, "高水位不变")

            // 手动加回 Cloudflare 后不再移除，也不会接到旧槽位；恢复默认仍是 4 站并复用 GitHub 槽位
            let readded = try ProbeSiteStore.addSite(
                name: "Cloudflare", url: "https://cp.cloudflare.com/generate_204", routePolicy: .proxy, defaults: defaults
            ).get()
            XCTAssertEqual(readded.last?.storageSlot, githubSlot + 1)
            XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: githubSlot + 1))
            XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), readded)
            // 即使存储内容与 v0.2.5 默认配置完全相同也不再处理
            try store(old, in: defaults)
            XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: githubSlot + 1))
            XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), old)
            XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults), trimmed)
        }
    }

    func testCustomizedV025ConfigurationIsLeftUntouched() throws {
        let old = ProbeSite.v025DefaultSites(cloudflareSlot: 4, githubSlot: 5)
        func edited(_ index: Int, _ change: (inout ProbeSite) -> Void) -> [ProbeSite] {
            var sites = old
            change(&sites[index])
            return sites
        }
        let extra = ProbeSite(id: "custom-6", storageSlot: 6, name: "自建", url: "https://example.org", routePolicy: .direct)
        let variants = [
            edited(3) { $0.isEnabled = false }, edited(0) { $0.isEnabled = false }, edited(4) { $0.name = "代码" },
            edited(1) { $0.url = "https://example.org" }, edited(2) { $0.routePolicy = .direct },
            old + [extra], Array(old.dropLast()), old.filter { $0.id != "global-direct" }, old.reversed()
        ]
        for sites in variants {
            let defaults = try makeV025Defaults(sites, cloudflareSlot: 4, githubSlot: 5)
            for _ in 0..<2 {
                XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 5))
                XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), sites)
            }
            // 自定义过的配置点「恢复默认站点」同样得到 4 站，GitHub 沿用已分配的槽位
            let restored = ProbeSiteStore.resetToDefaults(defaults: defaults)
            XCTAssertEqual(restored.map(\.name), ["大陆", "海外", "Google", "GitHub"])
            XCTAssertEqual(restored.map(\.storageSlot), [1, 3, 2, 5])
        }
    }

    /// 收口只改站点配置，已移除站点的历史行仍在库中。
    @MainActor
    func testTrimmingKeepsCloudflareHistoryRows() async throws {
        let history = try HistoryStore(path: ":memory:")
        try await history.record(slots: [(4, Measurement(avg: 90, loss: 0)), (5, Measurement(avg: 70, loss: 0))])
        let defaults = try makeV025Defaults(
            ProbeSite.v025DefaultSites(cloudflareSlot: 4, githubSlot: 5), cloudflareSlot: 4, githubSlot: 5
        )
        let monitor = Monitor(
            defaults: defaults, prober: NetworkProber(proxySettingsReader: { [:] }, executor: { _ in 20 }),
            gatewayProber: .stub, history: history
        )
        monitor.start()
        monitor.stop()
        XCTAssertEqual(monitor.sites.map(\.name), ["大陆", "海外", "Google", "GitHub"])
        let rows = try await history.series(slots: [4, 5], window: .quarter, now: Date())
        XCTAssertEqual(rows.map(\.average), [90, 70])
    }

    func testMigrationLeavesCustomizedConfigurationUntouched() throws {
        var renamed = ProbeSite.legacyDefaultSites
        renamed[2].name = "出口"
        var disabled = ProbeSite.legacyDefaultSites
        disabled[1].isEnabled = false
        for sites in [renamed, disabled, Array(ProbeSite.legacyDefaultSites.dropLast())] {
            let defaults = try makeDefaults()
            try store(sites, in: defaults)
            XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 3))
            XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), sites)
            // 之后手动改回默认样子也不会被当成未改动过
            try store(ProbeSite.legacyDefaultSites, in: defaults)
            XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 3))
            XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults).count, 3)
        }
    }

    @MainActor
    func testOpeningHistoryRaisesNextSlotForCustomizedConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("np-layers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite3").path
        try await HistoryStore(path: path).record(slots: [(11, Measurement(avg: 90, loss: 0))])

        var sites = ProbeSite.legacyDefaultSites
        sites[0].isEnabled = false
        // 已迁移过的配置同样要抬高：偏好可能来自较旧的备份
        for alreadyMigrated in [false, true] {
            let defaults = try makeDefaults()
            try store(sites, in: defaults)
            defaults.set(6, forKey: ProbeSiteStore.nextSlotKey)
            defaults.set(alreadyMigrated, forKey: ProbeSiteStore.migrationKey)
            let monitor = Monitor(
                defaults: defaults, prober: NetworkProber(proxySettingsReader: { [:] }, executor: { _ in 20 }),
                gatewayProber: .stub, history: try HistoryStore(path: path)
            )
            monitor.start()
            monitor.stop()
            XCTAssertEqual(monitor.sites, sites)
            XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 12)
            XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults).map(\.storageSlot), [1, 3, 2, 12])
            XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 13)
        }

        // 已高于库内槽位时不回退
        let defaults = try makeDefaults()
        try store(sites, in: defaults)
        defaults.set(20, forKey: ProbeSiteStore.nextSlotKey)
        ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 11)
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 20)
    }

    func testUnreadableConfigurationIsPreservedUntilExplicitRestore() throws {
        var duplicated = ProbeSite.legacyDefaultSites
        duplicated.append(duplicated[0])
        let invalidList = String(decoding: try JSONEncoder().encode(duplicated), as: UTF8.self)
        for raw in ["{broken", "", "[]", invalidList] as [String] {
            let defaults = try makeDefaults()
            XCTAssertFalse(ProbeSiteStore.hasUnreadableSites(defaults: defaults), "没有保存过配置不算损坏")
            defaults.set(raw, forKey: ProbeSiteStore.sitesKey)
            // 模拟连续两次启动，第二次库内已写入默认站点的历史
            for highest in [6, 8] {
                XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: highest))
                XCTAssertEqual(defaults.string(forKey: ProbeSiteStore.sitesKey), raw)
                XCTAssertTrue(ProbeSiteStore.hasUnreadableSites(defaults: defaults))
                XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults).map(\.storageSlot), [1, 3, 2, 7])
            }
            XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults).map(\.storageSlot), [1, 3, 2, 7])
            XCTAssertFalse(ProbeSiteStore.hasUnreadableSites(defaults: defaults))
        }
        let defaults = try makeDefaults()
        let data = Data([0xff, 0x00])
        defaults.set(data, forKey: ProbeSiteStore.sitesKey)
        ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: 0)
        XCTAssertEqual(defaults.data(forKey: ProbeSiteStore.sitesKey), data)
    }

    /// 自定义配置迁移时没有给 GitHub 分配槽位；之后才损坏时，多次重启也必须沿用同一组槽位。
    func testConfigurationDamagedAfterMigrationKeepsDefaultSlots() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("np-layers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite3").path
        try await HistoryStore(path: path).record(slots: [(6, Measurement(avg: 90, loss: 0))])

        let defaults = try makeDefaults()
        var sites = ProbeSite.legacyDefaultSites
        sites[0].isEnabled = false
        try store(sites, in: defaults)
        XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: try HistoryStore(path: path).highestSlotAtOpen))
        XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), sites)

        defaults.set("{broken", forKey: ProbeSiteStore.sitesKey)
        for extraSlot in [8, 10, 20] {
            let history = try HistoryStore(path: path)
            for _ in 0..<2 {
                XCTAssertFalse(ProbeSiteStore.migrateIfNeeded(defaults: defaults, highestHistorySlot: history.highestSlotAtOpen))
                XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults).map(\.storageSlot), [1, 3, 2, 7])
                XCTAssertEqual(defaults.string(forKey: ProbeSiteStore.sitesKey), "{broken")
            }
            try await history.record(slots: [(7, Measurement(avg: 90, loss: 0)), (extraSlot, Measurement(avg: 90, loss: 0))])
        }
        XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults).map(\.storageSlot), [1, 3, 2, 7])
    }

    @MainActor
    func testUnreadableConfigurationShowsNoticeInSettings() throws {
        func settingsHeight(_ defaults: UserDefaults) -> CGFloat {
            let monitor = Monitor(defaults: defaults, gatewayProber: .stub)
            let view = NSHostingView(rootView: PopoverView(model: monitor, expanded: true))
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            return monitor.measuredContentHeight
        }
        let defaults = try makeDefaults()
        let normal = settingsHeight(defaults)
        defaults.set("{broken", forKey: ProbeSiteStore.sitesKey)
        XCTAssertGreaterThan(settingsHeight(defaults), normal + 12)
        ProbeSiteStore.resetToDefaults(defaults: defaults)
        XCTAssertEqual(settingsHeight(defaults), normal, accuracy: 0.5)
    }

    func testMenuBarTitleNeverRepeatsOneSite() {
        var sites = Array(ProbeSite.defaultSites.prefix(3))
        func title() -> String {
            DisplayMode.iconAndLatency.title(zip(sites, [10.0, 20, 30]).map { reading($0, $1) }, download: 0)
        }
        XCTAssertEqual(title(), "10/30ms")
        sites[0].routePolicy = .proxy
        XCTAssertEqual(title(), "20/10ms")
        sites[1].routePolicy = .proxy
        XCTAssertEqual(title(), "10ms", "没有直连站点时只显示代理")
        sites[0].isEnabled = false
        XCTAssertEqual(title(), "20ms")
    }

    @MainActor
    func testMonitorMigratesAgainstExistingHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("np-layers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite3").path
        try await HistoryStore(path: path).record(slots: [(0, Measurement(avg: 2, loss: 0)), (7, Measurement(avg: 90, loss: 0))])

        let defaults = try makeDefaults()
        let monitor = Monitor(
            defaults: defaults, prober: NetworkProber(proxySettingsReader: { [:] }, executor: { _ in 20 }),
            gatewayProber: .stub, history: try HistoryStore(path: path)
        )
        monitor.start()
        monitor.stop()
        XCTAssertEqual(monitor.sites.map(\.storageSlot), [1, 3, 2, 8])
    }

    func testPerLayerLimitAndLegacyOverflow() throws {
        let defaults = try makeDefaults()
        func add(_ policy: ProbeRoutePolicy) -> ProbeSiteValidationError? {
            if case .failure(let error) = ProbeSiteStore.addSite(
                name: "站", url: "https://example.org", routePolicy: policy, defaults: defaults
            ) { return error }
            return nil
        }
        XCTAssertNil(add(.proxy))
        XCTAssertNil(add(.proxy))
        XCTAssertEqual(add(.proxy), .tooManySitesInLayer)
        XCTAssertEqual(
            ProbeSiteStore.updateSite(id: "cn-direct", name: "大陆", url: "https://example.org", routePolicy: .proxy, defaults: defaults),
            .failure(.tooManySitesInLayer)
        )
        XCTAssertNil(add(.direct))
        XCTAssertNil(add(.direct))
        XCTAssertEqual(add(.direct), .tooManySites)

        // v0.2.4 允许 6 个站点同在一层：照常读取，也能原地编辑
        let legacy = (0..<6).map {
            ProbeSite(id: "p\($0)", storageSlot: $0 + 4, name: "代理\($0)", url: "https://example.org/\($0)", routePolicy: .proxy)
        }
        try store(legacy, in: defaults)
        XCTAssertEqual(ProbeSiteStore.loadSites(defaults: defaults), legacy)
        XCTAssertNoThrow(try ProbeSiteStore.updateSite(
            id: "p5", name: "改名", url: "https://example.org/5", routePolicy: .proxy, defaults: defaults
        ).get())
    }

    // MARK: - 429 退避

    func testRetryAfterParsingAndBackoffBounds() {
        let now = Date(timeIntervalSince1970: 1_798_520_000)
        XCTAssertEqual(RateLimitBackoff.retryAfterSeconds(" 30 ", now: now), 30)
        for invalid in [nil, "", "0", "-5", "nan", "soon", "Mon, 01 Jan 2024 00:00:00 GMT"] {
            XCTAssertNil(RateLimitBackoff.retryAfterSeconds(invalid, now: now))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        XCTAssertEqual(
            RateLimitBackoff.retryAfterSeconds(formatter.string(from: now.addingTimeInterval(90)), now: now) ?? 0, 90, accuracy: 1
        )

        let key = SiteContextKey(siteID: "a", url: "https://example.org", routePolicy: .proxy, proxyConfiguration: .direct)
        func delay(_ strikes: Int, _ retryAfter: Double?, _ jitter: Double) -> Double {
            RateLimitBackoff(context: key, strikes: strikes, retryAfter: retryAfter, now: now, jitter: jitter)
                .until.timeIntervalSince(now)
        }
        XCTAssertEqual([1, 2, 3, 20].map { delay($0, nil, 0.5) }, [15, 30, 60, 900])
        XCTAssertEqual(delay(1, nil, 0), 11.25, accuracy: 0.01)
        XCTAssertEqual(delay(1, 120, 0), 120, accuracy: 0.01, "不得早于 Retry-After")
        XCTAssertEqual(delay(1, 120, 1), 132, accuracy: 0.01)
        XCTAssertEqual(delay(20, nil, 1), 1125, accuracy: 0.01)

        // 超过一天的数值与日期都要等满；异常大的值按 7 天处理
        let date = formatter.string(from: now.addingTimeInterval(172_800))
        for header in ["172800", date] {
            let parsed = RateLimitBackoff.retryAfterSeconds(header, now: now)
            XCTAssertEqual(parsed ?? 0, 172_800, accuracy: 1)
            let backoff = RateLimitBackoff(context: key, strikes: 1, retryAfter: parsed, now: now, jitter: 0)
            XCTAssertTrue(backoff.isActive(at: now.addingTimeInterval(172_798)), header)
            XCTAssertFalse(backoff.isActive(at: now.addingTimeInterval(172_802)), header)
        }
        XCTAssertEqual(delay(1, 7 * 86_400, 0), 7 * 86_400, accuracy: 0.01)
        XCTAssertEqual(delay(1, 604_800, 1), 604_800, accuracy: 0.01, "正抖动也不得超过 7 天")
        XCTAssertEqual(delay(1, 604_790, 1), 604_800, accuracy: 0.01)
        for header in [String(repeating: "9", count: 400), "+" + String(repeating: "9", count: 400), "604801", "1e300"] {
            let parsed = RateLimitBackoff.retryAfterSeconds(header, now: now)
            XCTAssertEqual(delay(1, parsed, 0), 604_800, accuracy: 0.01, String(header.prefix(8)))
        }
        XCTAssertEqual(RateLimitBackoff.retryAfterSeconds("+30", now: now), 30)
        for invalid in ["+", "+0", String(repeating: "0", count: 400), "-" + String(repeating: "9", count: 400), "٣٠",
                        "1\u{FE0F}\u{20E3}", "2\u{0301}", "8\u{FE0F}", "+8\u{FE0F}"] {
            XCTAssertNil(RateLimitBackoff.retryAfterSeconds(invalid, now: now), String(invalid.prefix(8)))
        }
    }

    func testRateLimitedSiteBacksOffWithoutCountingAsDown() async throws {
        let now = Box(Date(timeIntervalSince1970: 1_700_000_000))
        let limited = Box(true)
        let retryAfter = Box<Double?>(nil)
        let calls = Box(0)
        let prober = NetworkProber(
            now: { now.value }, proxySettingsReader: { [:] }, jitter: { 0.5 },
            detailedExecutor: { _ in
                calls.update { $0 += 1 }
                return limited.value
                    ? HTTPProbeReport(rttMs: nil, isProxyConnection: false, statusCode: 429, isRateLimited: true, retryAfterSeconds: retryAfter.value)
                    : HTTPProbeReport(rttMs: 42, isProxyConnection: false, statusCode: 204)
            }
        )
        let site = ProbeSite.defaultSites[0]
        func tick(after seconds: TimeInterval, wake: Bool = false) async -> (tick: PreparedProbeTick, live: SiteReading?) {
            now.update { $0 += seconds }
            let startedAt = now.value
            let prepared = await prober.prepareTick(sites: [site], proxy: .disabled, forceRestartAll: wake, wake: wake)
            guard let dispatch = prepared.dispatches.first else { return (prepared, nil) }
            let result = await prober.commitSiteProbe(
                dispatch, report: await prober.runSingleProbe(dispatch), startedAt: startedAt, wake: wake, shouldDrainHistory: true
            )
            guard case .committed(let live, let drained) = result else { return (prepared, nil) }
            if limited.value { XCTAssertNil(drained, "限流不得写成丢包历史") }
            return (prepared, live)
        }

        // 首次 429：标记限流、判定不变成断网；退避 15 秒内不再请求
        let firstLive = await tick(after: 0).live
        let first = try XCTUnwrap(firstLive)
        XCTAssertEqual(first.status.text, "限流")
        XCTAssertFalse(first.isDown)
        XCTAssertEqual(NetworkStatus([first]).badgeText, "网络正常")
        XCTAssertEqual(LayerStatus([first]).text, "限流")
        for _ in 0..<7 {
            let quiet = await tick(after: 2).tick
            XCTAssertTrue(quiet.dispatches.isEmpty)
            XCTAssertNotNil(quiet.rateLimitedUntil[site.id])
        }
        XCTAssertEqual(calls.value, 1)

        // 第二次 429 退避翻倍；唤醒不提前解除，退避超过 30 秒也不误判为睡眠间隙
        retryAfter.value = 100
        _ = await tick(after: 2)
        XCTAssertEqual(calls.value, 2)
        let afterWake = await tick(after: 2, wake: true).tick
        XCTAssertTrue(afterWake.dispatches.isEmpty)
        for _ in 0..<50 { let step = await tick(after: 2).tick; XCTAssertFalse(step.didResetForWakeOrGap) }
        XCTAssertEqual(calls.value, 2, "Retry-After 期内零请求")

        // 到期后恢复正常
        limited.value = false
        for _ in 0..<5 { _ = await tick(after: 2) }
        XCTAssertGreaterThan(calls.value, 2)
        let recovered = await tick(after: 2).live
        XCTAssertEqual(recovered?.measurement?.avgLatencyMs, 42)
        XCTAssertEqual(recovered?.measurement?.loss, 0)

        // 与其他站点同时出现时：限流站不算断开，代理全断仍判代理断
        let sites = ProbeSite.defaultSites
        let limitedReading = SiteReading(site: sites[0], target: "", measurement: nil, rateLimitedUntil: now.value)
        let mixed = [limitedReading] + sites.dropFirst().map { reading($0, nil) }
        XCTAssertNotEqual(NetworkVerdict(mixed).alert, "断网")
        let proxyDown = [limitedReading] + sites.dropFirst(2).map { reading($0, nil) }
        XCTAssertEqual(NetworkVerdict(proxyDown).alert, "代理断")
    }

    // MARK: - 统计与图表

    func testSeriesP95MatchesDefinition() async throws {
        let now = Date(timeIntervalSince1970: 1_798_520_000)
        let store = try HistoryStore(path: ":memory:", now: now)
        for count in [1, 19, 20, 21, 57] {
            let slot = count
            let values = (1...count).map(Double.init).shuffled()
            for (index, value) in values.enumerated() {
                try await store.record(slots: [(slot, Measurement(avg: value, max: value * 10, loss: 0))], at: now.addingTimeInterval(-Double(index) * 15))
            }
            // 窗口外、全丢包行不参与 P95；全丢包行计入丢包
            try await store.record(slots: [(slot, Measurement(avg: 9_999, loss: 0))], at: now.addingTimeInterval(-900))
            try await store.record(slots: [(slot, Measurement())], at: now.addingTimeInterval(-7))
            let series = try await store.series(slots: [slot], window: .quarter, now: now)
            let result = try XCTUnwrap(series.first)
            XCTAssertEqual(result.p95, (0.95 * Double(count)).rounded(.up), "N=\(count)")
            XCTAssertEqual(try XCTUnwrap(result.average), Double(count + 1) / 2, accuracy: 0.0001)
            XCTAssertEqual(try XCTUnwrap(result.loss), 100 / Double(count + 1), accuracy: 0.0001)
        }
        let empty = try await store.series(slots: [0, 200], window: .week, now: now)
        XCTAssertEqual(empty.map(\.slot), [0, 200])
        XCTAssertTrue(empty.allSatisfy { $0.p95 == nil && $0.average == nil && $0.loss == nil && $0.buckets.isEmpty })
    }

    func testWeekSeriesOverFiftyThousandRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("np-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("history.sqlite3").path
        let now = Date(timeIntervalSince1970: 1_798_520_000)
        _ = try HistoryStore(path: path, now: now)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 14999)
            INSERT INTO history SELECT \(now.timeIntervalSince1970) - i * 16, slot, 10 + (i * 7919) % 1000, 1, 0, 2000
            FROM n, (SELECT 1 AS slot UNION SELECT 2 UNION SELECT 3 UNION SELECT 4);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = try HistoryStore(path: path, now: now)
        let started = Date()
        let series = try await store.series(slots: [1, 2, 3, 4], window: .week, now: now)
        let elapsed = Date().timeIntervalSince(started)
        print(String(format: "[BENCH] rows=60000 slots=4 window=week elapsed_ms=%.1f", elapsed * 1000))
        // 每 1000 行取遍 10...1009 各一次
        XCTAssertEqual(series.map(\.p95), Array(repeating: 959, count: 4))
        XCTAssertEqual(series.first?.buckets.reduce(0) { $0 + $1.samples }, 15_000)
        XCTAssertLessThan(elapsed, 2, "后台查询上限，留足 CI 与消毒器余量")
    }

    func testChartScaleFollowsLineAveragesOnly() {
        for (peak, expected) in [(0.0, 10.0), (3, 10), (8, 10), (15, 20), (40, 50), (85, 100), (210, 300), (900, 1000), (5200, 6000), (.nan, 10)] {
            XCTAssertEqual(ChartScale.niceUpperBound(peak: peak), expected, "peak=\(peak)")
        }
        let start = Date(timeIntervalSince1970: 0)
        let buckets = (0..<4).map {
            Bucket(date: start.addingTimeInterval(Double($0) * 15), average: 5, maximum: 900, loss: 0, samples: 1, responses: 1)
        }
        let top = ChartPoint.points(from: buckets, window: .quarter).map(\.value).max() ?? 0
        XCTAssertEqual(ChartScale.niceUpperBound(peak: top), 10)
    }

    func testChartSegmentsBreakOnOutagesAndGaps() {
        let start = Date(timeIntervalSince1970: 0)
        func points(_ window: HistoryWindow, _ items: [(Double, Double?)]) -> [ChartPoint] {
            ChartPoint.points(from: items.map {
                Bucket(date: start.addingTimeInterval($0.0), average: $0.1, maximum: $0.1, loss: 0, samples: 1, responses: 1)
            }, window: window)
        }
        // 15 秒分桶偶尔空一格属正常落库间隔；空两格、全丢包都断开；单点单独标记
        let quarter = points(.quarter, [(0, 1), (15, 2), (45, 3), (90, 4), (105, 5), (120, nil), (135, 6)])
        XCTAssertEqual(quarter.map(\.segment), [0, 0, 0, 1, 1, 2])
        XCTAssertEqual(quarter.map(\.isIsolated), [false, false, false, false, false, true])
        let step = Double(HistoryWindow.day.step)
        XCTAssertEqual(points(.day, [(0, 1), (step, 2), (step * 3, 3), (step * 4, 4)]).map(\.segment), [0, 0, 1, 1])
        XCTAssertTrue(points(.hour, [(0, nil)]).isEmpty)
    }

    func testLossBarsTakeWorstVisibleSitePerBucket() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let start = end.addingTimeInterval(-900)
        func bucket(_ index: Int, _ loss: Double, samples: Int = 1) -> Bucket {
            Bucket(date: start.addingTimeInterval(Double(index) * 15), average: loss < 100 ? 20 : nil, maximum: nil,
                   loss: loss, samples: samples, responses: loss < 100 ? 1 : 0)
        }
        func bars(_ series: [Bucket]...) -> [LossBar] { LossBar.bars(from: series, window: .quarter, end: end) }

        XCTAssertTrue(bars((0..<60).map { bucket($0, 0) }, []).isEmpty, "零丢包")
        XCTAssertTrue(bars([bucket(5, 100, samples: 0)]).isEmpty, "没有采样")

        let mixed = bars([bucket(3, 25), bucket(4, 0), bucket(10, 100)], [bucket(3, 60), bucket(4, 0)])
        XCTAssertEqual(mixed.map(\.loss), [60, 100], "同一时间格取最大值，缺桶不补")
        XCTAssertEqual(mixed.map(\.start), [45, 150].map { start.addingTimeInterval($0) })
        XCTAssertEqual(mixed.map(\.end), [60, 165].map { start.addingTimeInterval($0) }, "稀疏时宽度仍只有一格")

        // 各时间窗全程断网：首尾贴齐窗口、相邻柱子不重叠；恰在截止时刻的采样归入最后一格。
        for window in HistoryWindow.allCases {
            let span = Double(window.rawValue), step = Double(window.step)
            let left = end.addingTimeInterval(-span)
            let count = Int((span / step).rounded(.up))
            let full = LossBar.bars(from: [(0...count).map {
                Bucket(date: left.addingTimeInterval(Double($0) * step), average: nil, maximum: nil, loss: 100, samples: 1, responses: 0)
            }], window: window, end: end)
            XCTAssertEqual(full.count, count, window.name)
            XCTAssertEqual(full.first?.start, left, window.name)
            XCTAssertEqual(full.last?.end, end, window.name)
            for (previous, next) in zip(full, full.dropFirst()) {
                XCTAssertLessThan(previous.start, previous.end)
                XCTAssertLessThanOrEqual(previous.end, next.start)
            }
        }
    }

    func testLossPercentNeverRoundsAwayPartialLoss() {
        let cases: [(Double, String)] = [
            (0, "0.0%"), (0.042, "<0.1%"), (0.1, "0.1%"), (60, "60.0%"), (99.94, "99.9%"), (99.96, "99.9%"), (100, "100.0%")
        ]
        for (loss, expected) in cases {
            XCTAssertEqual(LossBar.formattedPercent(loss), expected, "loss=\(loss)")
        }
    }

    /// 无网关或整层限流时没有任何落库，时间窗与统计仍须推进；弹窗隐藏时不查询。
    @MainActor
    func testChartAdvancesWithoutNewRecords() async throws {
        let start = Date()
        for layer in [Layer.gateway, .direct] {
            let clock = Box(start)
            let history = try HistoryStore(path: ":memory:")
            try await history.record(
                slots: [(0, Measurement(avg: 5, loss: 0)), (1, Measurement(avg: 5, loss: 0))], at: start.addingTimeInterval(-10)
            )
            let monitor = Monitor(
                defaults: try makeDefaults(),
                prober: NetworkProber(proxySettingsReader: { [:] }, jitter: { 0.5 }, detailedExecutor: { _ in
                    HTTPProbeReport(rttMs: nil, isProxyConnection: false, statusCode: 429, isRateLimited: true, retryAfterSeconds: 3600)
                }),
                gatewayProber: GatewayProber(fetchRoute: { "not in table" }, pingOne: { _ in nil }),
                history: history, chartNow: { clock.value }
            )
            defer { monitor.stop() }
            monitor.visible = true
            monitor.selectedLayer = layer
            monitor.loadChart()
            try await waitUntil { monitor.series.first?.p95 == 5 && monitor.end == start }

            // 不到一个周期不重查
            clock.value = start.addingTimeInterval(10)
            monitor.refresh()
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(monitor.end, start)

            clock.value = start.addingTimeInterval(16)
            monitor.refresh()
            try await waitUntil { monitor.end == clock.value }
            XCTAssertEqual(monitor.series.first?.average, 5)

            // 隐藏期间零查询，包括隐藏前已排队的刷新
            let shown = monitor.end
            clock.value = start.addingTimeInterval(16 * 60)
            monitor.refresh()
            monitor.visible = false
            try await Task.sleep(nanoseconds: 500_000_000)
            monitor.refresh()
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertEqual(monitor.end, shown)

            // 超过 15 分钟后旧样本移出窗口，均值与 P95 一并清空
            monitor.visible = true
            monitor.refresh()
            try await waitUntil { monitor.end == clock.value }
            XCTAssertNil(monitor.series.first?.average)
            XCTAssertNil(monitor.series.first?.p95)
            XCTAssertEqual(monitor.series.first?.buckets.isEmpty, true)
        }
    }

    /// 每次查询完成都会发布一次 `end`，以此计数。
    @MainActor
    func testQuickReopenDoesNotRepeatQueuedChartQuery() async throws {
        let start = Date()
        let clock = Box(start)
        let monitor = Monitor(
            defaults: try makeDefaults(), prober: NetworkProber(proxySettingsReader: { [:] }, executor: { _ in nil }),
            gatewayProber: GatewayProber(fetchRoute: { "not in table" }, pingOne: { _ in nil }),
            history: try HistoryStore(path: ":memory:"), chartNow: { clock.value }
        )
        defer { monitor.stop() }
        monitor.selectedLayer = .gateway
        monitor.visible = true
        monitor.loadChart()
        try await waitUntil { monitor.end == start }
        try await Task.sleep(nanoseconds: 100_000_000)
        var queries: [Date] = []
        let observer = monitor.$end.dropFirst().sink { queries.append($0) }
        defer { observer.cancel() }

        clock.value = start.addingTimeInterval(16)
        monitor.refresh()
        monitor.visible = false
        try await Task.sleep(nanoseconds: 50_000_000)
        let reopened = start.addingTimeInterval(16.05)
        clock.value = reopened
        monitor.visible = true
        monitor.loadChart()
        try await waitUntil { !queries.isEmpty }
        clock.value = start.addingTimeInterval(16.25)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(queries, [reopened])

        // 取消后仍能正常排队下一次刷新
        clock.value = start.addingTimeInterval(40)
        monitor.refresh()
        try await waitUntil { queries.count == 2 }
        XCTAssertEqual(queries.last, clock.value)
    }

    /// 每次图表查询恰好读一次时钟，以此计数，被取代的查询也算在内。
    @MainActor
    func testOpeningQueriesChartOnceEvenWhenFocusSwitchesLayer() async throws {
        let queries = Box(0)
        let monitor = Monitor(
            defaults: try makeDefaults(), gatewayProber: .stub, history: try HistoryStore(path: ":memory:"),
            chartNow: { queries.value += 1; return Date(timeIntervalSince1970: 1_798_520_000) }
        )
        defer { monitor.stop() }
        monitor.visible = true
        func open(from layer: Layer, down: String?) -> Int {
            monitor.readings = monitor.sites.map { site in
                let isDown = site.id == down
                return SiteReading(site: site, target: "", measurement: Measurement(
                    avg: isDown ? nil : 20, loss: isDown ? 100 : 0, disconnected: isDown, severity: isDown ? .critical : .healthy
                ))
            }
            monitor.selectedLayer = layer
            queries.value = 0
            monitor.loadChartForOpening()
            return queries.value
        }
        XCTAssertEqual(open(from: .gateway, down: "cn-direct"), 1, "切到告警层")
        XCTAssertEqual(monitor.selectedLayer, .direct)
        XCTAssertEqual(open(from: .direct, down: "cn-direct"), 1, "已在告警层")
        XCTAssertEqual(open(from: .proxy, down: nil), 1, "无告警")
        XCTAssertEqual(monitor.selectedLayer, .proxy)
    }

    // MARK: - 分层界面

    @MainActor
    func testLayerPagingFocusAndPopoverHeights() throws {
        let defaults = try makeDefaults()
        for name in ["第三代理", "第四代理"] {
            _ = try ProbeSiteStore.addSite(name: name, url: "https://example.org", routePolicy: .proxy, defaults: defaults).get()
        }
        for name in ["直连三", "直连四"] {
            _ = try ProbeSiteStore.addSite(name: name, url: "https://example.org/ok", routePolicy: .direct, defaults: defaults).get()
        }
        let monitor = Monitor(defaults: defaults, gatewayProber: .stub)
        XCTAssertEqual(monitor.sites.count, 8)
        XCTAssertEqual(monitor.selectedLayer, .direct)

        monitor.focus(siteID: try XCTUnwrap(monitor.sites.first { $0.name == "第四代理" }?.id))
        XCTAssertEqual(monitor.selectedLayer, .proxy)
        XCTAssertEqual(monitor.currentChartPage, 1)
        XCTAssertEqual(monitor.chartPageCount, 2)
        monitor.turnChartPage(by: 1)
        XCTAssertEqual(monitor.currentChartPage, 0)
        monitor.turnChartPage(by: -1)
        XCTAssertEqual(monitor.currentChartPage, 1)

        // 每多一行站点高 18pt；有无采样、展开与否都不超过封顶高度
        func height(_ expanded: Bool = false) -> CGFloat {
            let view = NSHostingView(rootView: PopoverView(model: monitor, expanded: expanded))
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.fittingSize.width, 358, accuracy: 0.5)
            XCTAssertLessThanOrEqual(view.fittingSize.height, PopoverView.maxPopoverHeight + 0.5)
            return view.fittingSize.height
        }
        let oneRow = height()
        monitor.chartPage = 0
        XCTAssertEqual(height() - oneRow, 36, accuracy: 1)
        monitor.selectedLayer = .gateway
        XCTAssertEqual(height(), oneRow, accuracy: 1)
        monitor.end = Date()
        monitor.series = [ChartFixture.series(slot: 0, level: 3, end: monitor.end)]
        XCTAssertEqual(height(), oneRow, accuracy: 1)
        _ = height(true)

        // 停用后页数减少时页码自动夹回；整层停用显示空态，不改动配置
        monitor.selectedLayer = .proxy
        monitor.chartPage = 1
        for site in monitor.sites where site.layer == .proxy {
            _ = try ProbeSiteStore.setSiteEnabled(id: site.id, isEnabled: false, defaults: defaults).get()
        }
        monitor.applyUpdatedSites(ProbeSiteStore.loadSites(defaults: defaults))
        XCTAssertEqual(monitor.currentChartPage, 0)
        XCTAssertTrue(monitor.enabledSites(in: .proxy).isEmpty)
        XCTAssertEqual(monitor.layerStatus(.proxy).text, "未启用")
        XCTAssertGreaterThan(height(), 200)
        XCTAssertEqual(monitor.sites.count, 8)
    }
}
