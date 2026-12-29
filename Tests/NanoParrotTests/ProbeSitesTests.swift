import AppKit
import Darwin
import Foundation
import SQLite3
import SwiftUI
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

/// 本地回环 TCP/HTTP 测试桩：绑定 127.0.0.1 随机临时端口，记录接受连接次数与请求头并按设定模式响应。
private final class LoopbackHTTPServer: @unchecked Sendable {
    enum Behavior: Sendable {
        case hangAfterAccept
        case closeImmediately
        case status(Int, extraHeaders: [String: String] = [:], delayMs: Int = 0)
        case head405ThenGetRange(bodyBytes: Int, slowTailDelayMs: Int)
        case redirectChain(hops: Int, finalStatus: Int, downgradeToHTTPFromHTTPS: Bool = false)
    }

    let port: Int
    private let listenFD: Int32
    private let lock = NSLock()
    private var behavior: Behavior
    private var stopped = false
    private(set) var acceptedConnections = 0
    private(set) var recordedRequests: [String] = []
    private var workerThread: Thread?

    init(behavior: Behavior) throws {
        self.behavior = behavior
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }

        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard nameRC == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }

        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: bound.sin_port))

        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "NanoParrotTests.LoopbackHTTPServer.\(self.port)"
        thread.start()
        self.workerThread = thread
    }

    deinit {
        stop()
    }

    func setBehavior(_ next: Behavior) {
        lock.withLock { behavior = next }
    }

    func stats() -> (accepted: Int, requests: [String]) {
        lock.withLock { (acceptedConnections, recordedRequests) }
    }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            return true
        }
        if shouldClose {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if lock.withLock({ stopped }) { break }
                continue
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let mode = lock.withLock { () -> Behavior in
                acceptedConnections += 1
                return behavior
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD, mode: mode)
            }
        }
    }

    private func handleClient(_ fd: Int32, mode: Behavior) {
        switch mode {
        case .closeImmediately:
            Darwin.close(fd)
            return
        case .hangAfterAccept:
            Thread.sleep(forTimeInterval: 1.5)
            Darwin.close(fd)
            return
        default:
            break
        }

        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        while data.range(of: Data("\r\n\r\n".utf8)) == nil && data.count < 16384 {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        let rawRequest = String(decoding: data, as: UTF8.self)
        lock.withLock { recordedRequests.append(rawRequest) }

        let firstLine = rawRequest.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"

        func writeAll(_ text: String) -> Bool {
            let bytes = Array(text.utf8)
            var offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { rawBuf -> Int in
                    let base = rawBuf.baseAddress!.advanced(by: offset)
                    return Darwin.write(fd, base, bytes.count - offset)
                }
                if written <= 0 { return false }
                offset += written
            }
            return true
        }

        switch mode {
        case .status(let code, let extraHeaders, let delayMs):
            if delayMs > 0 {
                Thread.sleep(forTimeInterval: Double(delayMs) / 1000.0)
            }
            var lines = [
                "HTTP/1.1 \(code) \(Self.reason(code))",
                "Content-Length: 0",
                "Connection: close"
            ]
            for (k, v) in extraHeaders {
                lines.append("\(k): \(v)")
            }
            _ = writeAll(lines.joined(separator: "\r\n") + "\r\n\r\n")
            Darwin.close(fd)

        case .head405ThenGetRange(let bodyBytes, let slowTailDelayMs):
            if method == "HEAD" {
                let resp = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = writeAll(resp)
                Darwin.close(fd)
            } else {
                let headers = [
                    "HTTP/1.1 206 Partial Content",
                    "Content-Type: application/octet-stream",
                    "Content-Range: bytes 0-\(max(0, bodyBytes - 1))/\(max(1, bodyBytes))",
                    "Content-Length: \(bodyBytes)",
                    "Connection: close"
                ].joined(separator: "\r\n") + "\r\n\r\n"
                if writeAll(headers) {
                    _ = writeAll("X")
                    if bodyBytes > 1 && slowTailDelayMs > 0 {
                        Thread.sleep(forTimeInterval: Double(slowTailDelayMs) / 1000.0)
                        _ = writeAll(String(repeating: "Y", count: bodyBytes - 1))
                    }
                }
                Darwin.close(fd)
            }

        case .redirectChain(let hops, let finalStatus, _):
            var currentStep = 0
            if let range = path.range(of: "/hop/"),
               let parsed = Int(path[range.upperBound...]) {
                currentStep = parsed
            }
            if currentStep < hops {
                let nextURL = "http://127.0.0.1:\(port)/hop/\(currentStep + 1)"
                let resp = "HTTP/1.1 302 Found\r\nLocation: \(nextURL)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = writeAll(resp)
            } else {
                let resp = "HTTP/1.1 \(finalStatus) \(Self.reason(finalStatus))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = writeAll(resp)
            }
            Darwin.close(fd)

        case .hangAfterAccept, .closeImmediately:
            Darwin.close(fd)
        }
    }

    private static func reason(_ code: Int) -> String {
        switch code {
        case 200: "OK"
        case 204: "No Content"
        case 206: "Partial Content"
        case 302: "Found"
        case 405: "Method Not Allowed"
        case 407: "Proxy Authentication Required"
        case 501: "Not Implemented"
        case 502: "Bad Gateway"
        default: "Status"
        }
    }
}

final class ProbeSitesTests: XCTestCase {
    private var tempSuites: [String] = []

    override func tearDown() {
        for suite in tempSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        tempSuites.removeAll()
        super.tearDown()
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let name = "com.fatoncn.nanoparrot.probesites.\(UUID().uuidString)"
        tempSuites.append(name)
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    // MARK: - 1. 站点 CRUD、槽位单调不复用、持久化与输入校验

    func testDefaultSitesCRUDMonotonicSlotsAndValidation() throws {
        let defaults = try makeIsolatedDefaults()

        // 默认预置三类公网站点及固定 storageSlot (1, 3, 2)：大陆直连、海外直连（排除 github.com）、代理出口
        let initial = ProbeSiteStore.loadSites(defaults: defaults)
        XCTAssertEqual(initial.count, 3)
        XCTAssertEqual(initial.map(\.id), ["cn-direct", "global-direct", "proxy-exit"])
        XCTAssertEqual(initial.map(\.storageSlot), [1, 3, 2])
        XCTAssertEqual(initial.map(\.name), ["大陆", "海外", "代理"])
        XCTAssertEqual(initial.map(\.url), [
            "https://connect.rom.miui.com/generate_204",
            "https://detectportal.firefox.com/success.txt",
            "https://www.gstatic.com/generate_204"
        ])
        XCTAssertEqual(initial.map(\.routePolicy), [.direct, .direct, .proxy])
        XCTAssertEqual(initial.map(\.latencyLimitMs), [300.0, 500.0, 500.0])
        XCTAssertEqual(initial.map(\.chartMinScale), [100.0, 400.0, 400.0])
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 4)

        // 新增 3 个自定义站点（槽位 4, 5, 6），自定义 .direct/.proxy 站点均使用 500ms 高延迟阈值，达上限 6 个后拒绝第 7 个
        let s4 = try ProbeSiteStore.addSite(
            name: "  Cloudflare ", url: "https://1.1.1.1/cdn-cgi/trace", routePolicy: .direct, defaults: defaults
        ).get()
        XCTAssertEqual(s4.last?.storageSlot, 4)
        XCTAssertEqual(s4.last?.name, "Cloudflare")
        XCTAssertEqual(s4.last?.compactName, "Cloudf")
        XCTAssertEqual(s4.last?.latencyLimitMs, 500.0)

        let s5 = try ProbeSiteStore.addSite(
            name: "海外开发测试站", url: "https://[::1]:8443/health", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(s5.last?.storageSlot, 5)
        XCTAssertEqual(s5.last?.compactName, "海外开发")

        let s6 = try ProbeSiteStore.addSite(
            name: "Punycode", url: "https://xn--fiqs8s.cn/status_204", routePolicy: .direct, defaults: defaults
        ).get()
        XCTAssertEqual(s6.count, 6)
        XCTAssertEqual(s6.last?.storageSlot, 6)

        // 超过 6 个站点被拒
        XCTAssertEqual(
            ProbeSiteStore.addSite(name: "第七站", url: "https://example.org", routePolicy: .direct, defaults: defaults),
            .failure(.tooManySites)
        )

        // 删除槽位 4 和 5 后再新增，槽位必须为 7（绝不复用 4 或 5）
        let id4 = try XCTUnwrap(s6.first(where: { $0.storageSlot == 4 })?.id)
        let id5 = try XCTUnwrap(s6.first(where: { $0.storageSlot == 5 })?.id)
        _ = try ProbeSiteStore.deleteSite(id: id4, defaults: defaults).get()
        _ = try ProbeSiteStore.deleteSite(id: id5, defaults: defaults).get()
        let afterReAdd = try ProbeSiteStore.addSite(
            name: "新自定义", url: "http://example.com:8080/ping", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(afterReAdd.last?.storageSlot, 7)
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 8)

        // 编辑站点并验证持久化重新加载一致
        let editID = try XCTUnwrap(afterReAdd.last?.id)
        _ = try ProbeSiteStore.updateSite(
            id: editID, name: "已改名站点", url: "https://example.com/ok", routePolicy: .direct, defaults: defaults
        ).get()
        let reloaded = ProbeSiteStore.loadSites(defaults: defaults)
        let edited = try XCTUnwrap(reloaded.first(where: { $0.id == editID }))
        XCTAssertEqual(edited.name, "已改名站点")
        XCTAssertEqual(edited.url, "https://example.com/ok")
        XCTAssertEqual(edited.routePolicy, .direct)
        XCTAssertEqual(edited.storageSlot, 7)

        // 恢复默认：还原 3 个默认站点，且 nextProbeSiteSlot 保持 8 单调不倒退
        let restored = ProbeSiteStore.resetToDefaults(defaults: defaults)
        XCTAssertEqual(restored, ProbeSite.defaultSites)
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 8)
        let postResetAdd = try ProbeSiteStore.addSite(
            name: "重置后首站", url: "https://example.net", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(postResetAdd.last?.storageSlot, 8)

        // 强约束：至少保留 1 个启用站点、至少保留 1 个站点
        _ = ProbeSiteStore.resetToDefaults(defaults: defaults)
        _ = try ProbeSiteStore.setSiteEnabled(id: "cn-direct", isEnabled: false, defaults: defaults).get()
        _ = try ProbeSiteStore.setSiteEnabled(id: "global-direct", isEnabled: false, defaults: defaults).get()
        // 停用最后一个启用站点 -> 拒绝
        XCTAssertEqual(
            ProbeSiteStore.setSiteEnabled(id: "proxy-exit", isEnabled: false, defaults: defaults),
            .failure(.cannotDisableAllSites)
        )
        // 删除唯一启用站点（即便还有已停用站点）-> 拒绝
        XCTAssertEqual(
            ProbeSiteStore.deleteSite(id: "proxy-exit", defaults: defaults),
            .failure(.cannotDisableAllSites)
        )
        // 删除已停用站点至只剩唯一站点，再删最后一个 -> 拒绝
        _ = try ProbeSiteStore.deleteSite(id: "cn-direct", defaults: defaults).get()
        _ = try ProbeSiteStore.deleteSite(id: "global-direct", defaults: defaults).get()
        XCTAssertEqual(
            ProbeSiteStore.deleteSite(id: "proxy-exit", defaults: defaults),
            .failure(.cannotDeleteLastSite)
        )

        // 非法输入校验矩阵
        _ = ProbeSiteStore.resetToDefaults(defaults: defaults)
        let invalidInputs: [(String, String, ProbeSiteValidationError)] = [
            ("", "https://example.com", .invalidName),
            ("   \t\n ", "https://example.com", .invalidName),
            ("一二三四五六七八九十甲乙丙", "https://example.com", .invalidName),
            ("合法名", "", .emptyURL),
            ("合法名", "https://example.com/with space", .urlContainsWhitespace),
            ("合法名", " https://example.com", .urlContainsWhitespace),
            ("合法名", "ftp://example.com", .invalidScheme),
            ("合法名", "example.com", .invalidScheme),
            ("合法名", "https://user:secret@example.com", .credentialsNotAllowed),
            ("合法名", "https://token@example.com", .credentialsNotAllowed),
            ("合法名", "https:///no-host", .invalidHost),
            ("合法名", "https://999.999.999.999/test", .invalidHost),
            ("合法名", "https://-bad.example.com", .invalidHost),
            ("合法名", "https://[fe80::1%en0]/test", .invalidHost),
            ("合法名", "https://example.com:0", .invalidPort),
            ("合法名", "https://example.com:65536", .invalidPort),
            ("合法名", "https://example.com:", .invalidPort),
            ("合法名", "https://example.com:abc", .invalidPort)
        ]
        for (badName, badURL, expectedErr) in invalidInputs {
            XCTAssertEqual(
                ProbeSiteStore.addSite(name: badName, url: badURL, routePolicy: .proxy, defaults: defaults),
                .failure(expectedErr),
                "Expected \(expectedErr) for (\(badName), \(badURL))"
            )
        }
    }

    // MARK: - 2. 直连显式禁代理、故障代理不回退直连、HEAD 405->GET Range、重定向与全链路 RTT

    func testProbeRoutingProxyFailureNoFallbackAndHTTPBehaviors() async throws {
        let directSite = ProbeSite.defaultSites[0]         // cn-direct (.direct)
        let overseasDirectSite = ProbeSite.defaultSites[1] // global-direct (.direct)
        let proxySite = ProbeSite.defaultSites[2]          // proxy-exit (.proxy)
        let systemProxies: [String: Any] = [
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8080,
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 8080
        ]

        // 大陆直连与海外直连（global-direct）均显式注入全 0 禁代理字典，无视系统代理或手动代理
        for site in [directSite, overseasDirectSite] {
            let directPlanAuto = NetworkProber.buildProbePlan(
                for: site, proxyMode: .systemAuto, systemProxies: systemProxies
            )
            let directDict = try XCTUnwrap(directPlanAuto.proxyDictionary)
            XCTAssertEqual(directDict["HTTPEnable"] as? Int, 0)
            XCTAssertEqual(directDict["HTTPSEnable"] as? Int, 0)
            XCTAssertEqual(directDict["SOCKSEnable"] as? Int, 0)
            XCTAssertEqual(directDict["ProxyAutoConfigEnable"] as? Int, 0)

            let directPlanManual = NetworkProber.buildProbePlan(
                for: site, proxyMode: .manual("127.0.0.1", 8080), systemProxies: systemProxies
            )
            XCTAssertEqual(directPlanManual.proxyConfiguration, .direct)
        }

        // 手动代理非法时，.proxy 站点直接判失败且不发起网络回退直连
        let invalidManualPlan = NetworkProber.buildProbePlan(
            for: proxySite, proxyMode: .manual("", 0), systemProxies: systemProxies
        )
        XCTAssertNotNil(invalidManualPlan.invalidReason)
        let invalidManualRTT = await NetworkProber.executeHTTPProbe(invalidManualPlan)
        XCTAssertNil(invalidManualRTT)

        // 启动本地正常目标站点 + 本地故障代理桩（模拟本地代理端口监听但上游断流/挂起/502/407/302）
        let healthyOrigin = try LoopbackHTTPServer(behavior: .status(204))
        defer { healthyOrigin.stop() }
        let faultyProxy = try LoopbackHTTPServer(behavior: .hangAfterAccept)
        defer { faultyProxy.stop() }

        let localProxyTargetSite = ProbeSite(
            id: "local-proxy-check",
            storageSlot: 4,
            name: "测试代理",
            url: "http://127.0.0.1:\(healthyOrigin.port)/generate_204",
            routePolicy: .proxy,
            isEnabled: true
        )

        // a) 本地代理仅接受 TCP 握手后挂起 -> 按硬超时护栏失败，且绝不静默直连打到 healthyOrigin
        let hangingPlan = NetworkProber.buildProbePlan(
            for: localProxyTargetSite,
            proxyMode: .manual("127.0.0.1", faultyProxy.port),
            systemProxies: [:],
            timeoutSeconds: 0.35
        )
        let hangStart = ProcessInfo.processInfo.systemUptime
        let hangOutcome = await NetworkProber.executeHTTPProbe(hangingPlan)
        let hangElapsed = ProcessInfo.processInfo.systemUptime - hangStart
        XCTAssertNil(hangOutcome)
        XCTAssertLessThan(hangElapsed, 1.0, "Async timeout guardrail must bound hung proxy connections")
        XCTAssertEqual(healthyOrigin.stats().accepted, 0, "Must NEVER silently fall back to direct connection")

        // b) 本地代理返回 502 / 407 / 未解开 302 或立即断流 -> 全部判失败且不打到直连源站
        for badBehavior in [
            LoopbackHTTPServer.Behavior.closeImmediately,
            .status(502),
            .status(407),
            .status(302, extraHeaders: ["Location": "http://127.0.0.1:\(faultyProxy.port)/login"]),
            .status(200) // generate_204 收到劫持页 200 OK 必须判失败
        ] {
            faultyProxy.setBehavior(badBehavior)
            let plan = NetworkProber.buildProbePlan(
                for: localProxyTargetSite,
                proxyMode: .manual("127.0.0.1", faultyProxy.port),
                systemProxies: [:],
                timeoutSeconds: 0.6
            )
            let res = await NetworkProber.executeHTTPProbe(plan)
            XCTAssertNil(res, "Expected failure for proxy behavior \(badBehavior)")
            XCTAssertEqual(healthyOrigin.stats().accepted, 0)
        }

        // c) .direct 站点在全局配置了该故障代理时依然直连 healthyOrigin 成功，且每次建立全新 TCP 连接
        let localDirectSite = ProbeSite(
            id: "local-direct-check",
            storageSlot: 1,
            name: "本地直连",
            url: "http://127.0.0.1:\(healthyOrigin.port)/generate_204",
            routePolicy: .direct,
            isEnabled: true
        )
        healthyOrigin.setBehavior(.status(204, delayMs: 45))
        let directProbePlan = NetworkProber.buildProbePlan(
            for: localDirectSite,
            proxyMode: .manual("127.0.0.1", faultyProxy.port),
            systemProxies: [:]
        )
        let rawRTT1 = await NetworkProber.executeHTTPProbe(directProbePlan)
        let rawRTT2 = await NetworkProber.executeHTTPProbe(directProbePlan)
        let rtt1 = try XCTUnwrap(rawRTT1)
        let rtt2 = try XCTUnwrap(rawRTT2)
        XCTAssertGreaterThanOrEqual(rtt1, 35.0)
        XCTAssertGreaterThanOrEqual(rtt2, 35.0)
        let originStats = healthyOrigin.stats()
        XCTAssertEqual(originStats.accepted, 2, "Each probe must use a fresh ephemeral TCP connection (no warm reuse)")
        XCTAssertTrue(originStats.requests.allSatisfy { $0.localizedCaseInsensitiveContains("Connection: close") })
        XCTAssertTrue(originStats.requests.allSatisfy { $0.localizedCaseInsensitiveContains("Cache-Control: no-cache") })

        // d) HEAD 返回 405 -> 自动在剩余超时内回退带 Range: bytes=0-0 的 GET，收到响应头立即取消慢速大响应体
        let head405Server = try LoopbackHTTPServer(behavior: .head405ThenGetRange(bodyBytes: 65536, slowTailDelayMs: 1200))
        defer { head405Server.stop() }
        let fallbackSite = ProbeSite(
            id: "fallback-get",
            storageSlot: 5,
            name: "回退GET",
            url: "http://127.0.0.1:\(head405Server.port)/portal",
            routePolicy: .direct,
            isEnabled: true
        )
        let fallbackPlan = NetworkProber.buildProbePlan(
            for: fallbackSite, proxyMode: .disabled, systemProxies: [:], timeoutSeconds: 1.5
        )
        let fbStart = ProcessInfo.processInfo.systemUptime
        let rawFbRTT = await NetworkProber.executeHTTPProbe(fallbackPlan)
        let fbRTT = try XCTUnwrap(rawFbRTT)
        let fbWall = ProcessInfo.processInfo.systemUptime - fbStart
        XCTAssertGreaterThanOrEqual(fbRTT, 0)
        XCTAssertLessThan(fbWall, 0.8, "GET fallback must cancel body transfer immediately on response headers")
        let fbRequests = head405Server.stats().requests
        XCTAssertEqual(fbRequests.count, 2)
        XCTAssertTrue(fbRequests[0].hasPrefix("HEAD "))
        XCTAssertTrue(fbRequests[1].hasPrefix("GET "))
        XCTAssertTrue(fbRequests[1].localizedCaseInsensitiveContains("Range: bytes=0-0"))

        // e) 重定向上限 2 次：2 次重定向到 200 成功；3 次重定向被拒
        let redirectServer = try LoopbackHTTPServer(behavior: .redirectChain(hops: 2, finalStatus: 200))
        defer { redirectServer.stop() }
        let redirSite = ProbeSite(
            id: "redir-site",
            storageSlot: 6,
            name: "重定向",
            url: "http://127.0.0.1:\(redirectServer.port)/start",
            routePolicy: .direct,
            isEnabled: true
        )
        let redirPlan = NetworkProber.buildProbePlan(for: redirSite, proxyMode: .disabled, systemProxies: [:])
        let redir2Hop = await NetworkProber.executeHTTPProbe(redirPlan)
        XCTAssertNotNil(redir2Hop)

        redirectServer.setBehavior(.redirectChain(hops: 3, finalStatus: 200))
        let redir3Hop = await NetworkProber.executeHTTPProbe(redirPlan)
        XCTAssertNil(redir3Hop, "3rd redirect hop must be rejected")

        // f) https -> https 同协议重定向允许，https -> http 降级重定向由生产 executeHTTPProbe 严格拒绝
        final class SchemeRedirectProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                if url.path == "/downgrade" {
                    let target = URL(string: "http://example.com/landed")!
                    let resp = HTTPURLResponse(
                        url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                        headerFields: ["Location": target.absoluteString]
                    )!
                    var next = URLRequest(url: target)
                    next.httpMethod = request.httpMethod
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                } else if url.path == "/secure-hop" {
                    let target = URL(string: "https://example.com/landed")!
                    let resp = HTTPURLResponse(
                        url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                        headerFields: ["Location": target.absoluteString]
                    )!
                    var next = URLRequest(url: target)
                    next.httpMethod = request.httpMethod
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                } else {
                    let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
            override func stopLoading() {}
        }

        let secureRedirSite = ProbeSite(
            id: "https-ok", storageSlot: 7, name: "安全跳转", url: "https://example.com/secure-hop", routePolicy: .direct
        )
        let secureRedirPlan = NetworkProber.buildProbePlan(for: secureRedirSite, proxyMode: .disabled, systemProxies: [:])
        let secureRedirRTT = await NetworkProber.executeHTTPProbe(secureRedirPlan, protocolClasses: [SchemeRedirectProtocol.self])
        XCTAssertNotNil(secureRedirRTT, "https -> https redirect must succeed")

        let downgradeSite = ProbeSite(
            id: "https-downgrade", storageSlot: 8, name: "降级跳转", url: "https://example.com/downgrade", routePolicy: .direct
        )
        let downgradePlan = NetworkProber.buildProbePlan(for: downgradeSite, proxyMode: .disabled, systemProxies: [:])
        let downgradeRTT = await NetworkProber.executeHTTPProbe(downgradePlan, protocolClasses: [SchemeRedirectProtocol.self])
        XCTAssertNil(downgradeRTT, "https -> http downgrade redirect must be strictly rejected")

        // g) RTT 计时必须包含 fetchStart 到 responseEnd 的完整握手耗时（绝不回退旧 responseEnd - requestStart）
        let t0 = Date(timeIntervalSince1970: 1_798_500_000)
        let handshakeAndTransfer = ProbeTransactionTiming(
            fetchStart: t0,                              // DNS + TCP + CONNECT + TLS 起点
            responseStart: t0.addingTimeInterval(0.235), // requestStart 若在 +0.210，旧逻辑仅算 30ms
            responseEnd: t0.addingTimeInterval(0.240)
        )
        XCTAssertEqual(NetworkProber.endToEndRTTMs([handshakeAndTransfer], fallback: 500), 240.0, accuracy: 0.001)
    }

    // MARK: - 3. Issue #10 seq 706..741 非连续丢包回放、高延迟/尖峰与断开快速恢复

    func testIssue10Seq706To741ReplayAndStateMachine() {
        let dropSeqs: Set<Int> = [715, 726, 728, 733]
        var tracker = SiteHealthTracker(capacity: 30, latencyLimitMs: 500.0)
        var transitions: [(seq: Int, severity: Severity, loss: Double)] = []
        var previous: Severity?

        for seq in 706...741 {
            let sample: Double? = if dropSeqs.contains(seq) {
                nil
            } else if seq == 738 {
                123.7
            } else {
                92.1 + Double((seq - 706) % 7) * 1.1
            }
            let m = tracker.append([sample])
            if m.severity != previous {
                transitions.append((seq: seq, severity: m.severity, loss: m.loss))
                previous = m.severity
            }
            if seq < 726 {
                // seq 715 单次丢包 (1/10..1/20) 绝不误报 Warning
                XCTAssertEqual(m.severity, .healthy, "Unexpected early warning at seq \(seq)")
            } else {
                // seq 726 第 2 次非连续丢包起进入并全程维持 Warning 直至 741
                XCTAssertEqual(m.severity, .warning, "Expected sustained warning at seq \(seq)")
            }
        }

        XCTAssertEqual(transitions.count, 2)
        XCTAssertEqual(transitions[0].seq, 706)
        XCTAssertEqual(transitions[0].severity, .healthy)
        XCTAssertEqual(transitions[1].seq, 726)
        XCTAssertEqual(transitions[1].severity, .warning)
        XCTAssertEqual(tracker.current.loss, 400.0 / 30.0, accuracy: 0.01)

        // 734..741 已有 8 次连续健康包；再补 9th (742) 仍保持 Warning，补齐第 10 次健康包 (743) 才恢复 Healthy
        XCTAssertEqual(tracker.append([95.0]).severity, .warning) // seq 742 (9th clean)
        XCTAssertEqual(tracker.append([94.0]).severity, .healthy) // seq 743 (10th clean -> ~20s debounce exit)
        if ProcessInfo.processInfo.environment["NANOPARROT_SAMPLE_24H_JSON"] != nil {
            let summary = transitions.map { "seq=\($0.seq):\($0.severity)(loss=\(String(format: "%.2f", $0.loss))%)" }.joined(separator: " -> ")
            print("[REPLAY-SEQ706-741] \(summary) -> seq=741:warning(loss=13.33%) -> seq=743:healthy(after_10_clean)")
        }

        // 持续高延迟 (> 500ms) 进入 Warning，连续 3 次 < 450ms (~6s) 退出
        var latencyTracker = SiteHealthTracker(capacity: 30, latencyLimitMs: 500.0)
        XCTAssertEqual(latencyTracker.append([200, 540]).severity, .healthy) // 仅 1 次 > 500ms 不告警
        XCTAssertEqual(latencyTracker.append([630, 650]).severity, .warning) // 均值 505ms > 500 且 3 次 > 500
        XCTAssertEqual(latencyTracker.append([420]).severity, .warning)
        XCTAssertEqual(latencyTracker.append([410]).severity, .warning)
        XCTAssertEqual(latencyTracker.append([400]).severity, .healthy) // 第 3 次 < 450ms 恢复

        // 反复严重尖峰 (最近 10 次内 >= 2 次 >= 750ms，哪怕 5 次均值 <= 500ms)
        var spikeTracker = SiteHealthTracker(capacity: 30, latencyLimitMs: 500.0)
        _ = spikeTracker.append([120, 760, 110, 115, 118])
        XCTAssertEqual(spikeTracker.current.severity, .healthy)
        let afterSecondSpike = spikeTracker.append([790])
        XCTAssertLessThan(afterSecondSpike.avgLatencyMs ?? 999, 500.0)
        XCTAssertEqual(afterSecondSpike.severity, .warning)
    }

    // MARK: - 4. HistoryStore 老表无缝迁移、图表刻度上限与 24h 真实数据回放

    func testLegacyHistoryMigrationAndChartScale() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("np-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("history.sqlite3").path
        let baseTs = 1_798_520_000.0
        let now = Date(timeIntervalSince1970: baseTs + 60)

        // 手工创建无 max_latency 列的 v0.2.2 老表并写入历史行
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &rawDB), SQLITE_OK)
        let oldDDL = """
            CREATE TABLE history(
              time REAL NOT NULL, layer INTEGER NOT NULL, latency REAL, jitter REAL, loss REAL,
              PRIMARY KEY(time, layer)
            ) WITHOUT ROWID;
            INSERT INTO history(time, layer, latency, jitter, loss) VALUES (\(baseTs - 30), 2, 210.5, 12.0, 0.0);
            INSERT INTO history(time, layer, latency, jitter, loss) VALUES (\(baseTs - 15), 2, 877.91, 95.0, 0.0);
            """
        XCTAssertEqual(sqlite3_exec(rawDB, oldDDL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        // 用新 HistoryStore 打开：自动补齐 max_latency 列且不丢失旧数据
        let store = try HistoryStore(path: dbPath, now: now)
        let proxySite = ProbeSite.defaultSites[2] // slot 2
        // 写入含 15s 原始峰值 941.3ms（均值仅 196.2ms）的新记录
        try await store.record(
            [SiteReading(site: proxySite, target: proxySite.url, measurement: Measurement(avg: 196.2, max: 941.3, jitter: 88, loss: 0))],
            at: now
        )

        let hourBuckets = try await store.buckets(slot: 2, window: .hour, now: now)
        let overallPeak = try XCTUnwrap(hourBuckets.compactMap(\.maximum).max())
        XCTAssertEqual(overallPeak, 941.3, accuracy: 0.01)

        // 验证 ChartScale 对 877.91ms 与 941.3ms 尖峰显式覆盖
        let scale878 = ChartScale.niceUpperBound(peak: 877.913237, minScale: 400)
        XCTAssertEqual(scale878, 1000)
        XCTAssertEqual(ChartScale.yAxisValues(scale: scale878), [0, 500, 1000])
        XCTAssertGreaterThanOrEqual(scale878, 877.913237)

        let scale941 = ChartScale.niceUpperBound(peak: 941.3, minScale: 400)
        XCTAssertEqual(scale941, 1200)
        XCTAssertEqual(ChartScale.yAxisValues(scale: scale941), [0, 600, 1200])
        XCTAssertGreaterThanOrEqual(scale941, 941.3)
    }

    func testExternal24hSampleReplayWhenProvided() async throws {
        guard let samplePath = ProcessInfo.processInfo.environment["NANOPARROT_SAMPLE_24H_JSON"],
              FileManager.default.fileExists(atPath: samplePath) else {
            return
        }

        struct RawRow: Decodable {
            let time: Double
            let layer: Int
            let latency: Double
            let jitter: Double
            let loss: Double
        }

        let jsonData = try Data(contentsOf: URL(fileURLWithPath: samplePath))
        let numericRows = try JSONDecoder().decode([RawRow].self, from: jsonData)
        XCTAssertEqual(numericRows.count, 17_245)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("np-replay24h-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbPath = tempDir.appendingPathComponent("replay.sqlite3").path

        // 构造真实无 max_latency 老库，写入 17,245 条 JSON 数值记录 + 2 条全丢包 NULL 记录 = 17,247 条
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &rawDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, """
            CREATE TABLE history(
              time REAL NOT NULL, layer INTEGER NOT NULL, latency REAL, jitter REAL, loss REAL,
              PRIMARY KEY(time, layer)
            ) WITHOUT ROWID;
            CREATE INDEX layer_time ON history(layer, time);
            BEGIN IMMEDIATE;
            """, nil, nil, nil), SQLITE_OK)

        var insertStmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(rawDB, "INSERT INTO history(time, layer, latency, jitter, loss) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &insertStmt, nil),
            SQLITE_OK
        )
        for row in numericRows {
            sqlite3_reset(insertStmt)
            sqlite3_clear_bindings(insertStmt)
            sqlite3_bind_double(insertStmt, 1, row.time)
            sqlite3_bind_int(insertStmt, 2, Int32(row.layer))
            sqlite3_bind_double(insertStmt, 3, row.latency)
            sqlite3_bind_double(insertStmt, 4, row.jitter)
            sqlite3_bind_double(insertStmt, 5, row.loss)
            XCTAssertEqual(sqlite3_step(insertStmt), SQLITE_DONE)
        }
        // 补回 2 条全丢包 NULL 延迟记录
        for nullLayer in [1, 2] {
            sqlite3_reset(insertStmt)
            sqlite3_clear_bindings(insertStmt)
            sqlite3_bind_double(insertStmt, 1, 1_798_490_093.061472)
            sqlite3_bind_int(insertStmt, 2, Int32(nullLayer))
            sqlite3_bind_double(insertStmt, 5, 100.0)
            XCTAssertEqual(sqlite3_step(insertStmt), SQLITE_DONE)
        }
        sqlite3_finalize(insertStmt)
        XCTAssertEqual(sqlite3_exec(rawDB, "COMMIT;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        let snapshotEnd = Date(timeIntervalSince1970: 1_798_528_592.179338)
        let store = try HistoryStore(path: dbPath, now: snapshotEnd)

        let slot0 = try await store.buckets(slot: 0, window: .day, now: snapshotEnd)
        let slot1 = try await store.buckets(slot: 1, window: .day, now: snapshotEnd)
        let slot2 = try await store.buckets(slot: 2, window: .day, now: snapshotEnd)

        XCTAssertEqual(slot0.reduce(0) { $0 + $1.samples }, 5749)
        XCTAssertEqual(slot1.reduce(0) { $0 + $1.samples }, 5749)
        XCTAssertEqual(slot2.reduce(0) { $0 + $1.samples }, 5749)
        XCTAssertEqual(slot1.reduce(0) { $0 + $1.responses }, 5748)
        XCTAssertEqual(slot2.reduce(0) { $0 + $1.responses }, 5748)

        let proxyResponses = slot2.reduce(0) { $0 + $1.responses }
        let proxyWeightedAvg = slot2.reduce(0.0) { $0 + ($1.average ?? 0) * Double($1.responses) } / Double(proxyResponses)
        let proxyMaxBucketAvg = try XCTUnwrap(slot2.compactMap(\.average).max())
        let proxyPeak = try XCTUnwrap(slot2.compactMap(\.maximum).max())
        let yAxisTop = ChartScale.niceUpperBound(peak: proxyPeak, minScale: ProbeRoutePolicy.proxy.chartMinScale)

        XCTAssertEqual(proxyWeightedAvg, 210.913832, accuracy: 0.01)
        XCTAssertEqual(proxyMaxBucketAvg, 310.988676, accuracy: 0.01)
        XCTAssertEqual(proxyPeak, 877.913237, accuracy: 0.01)
        XCTAssertEqual(yAxisTop, 1000.0)
        XCTAssertGreaterThanOrEqual(yAxisTop, proxyPeak)
        print(String(
            format: "[REPLAY-24H] total_rows=%d slot0=%d slot1=%d(resp=%d) slot2=%d(resp=%d) proxy_avg=%.2fms proxy_max_bucket_avg=%.2fms proxy_peak=%.2fms y_axis_top=%.0fms",
            numericRows.count + 2,
            slot0.reduce(0) { $0 + $1.samples },
            slot1.reduce(0) { $0 + $1.samples },
            slot1.reduce(0) { $0 + $1.responses },
            slot2.reduce(0) { $0 + $1.samples },
            proxyResponses,
            proxyWeightedAvg,
            proxyMaxBucketAvg,
            proxyPeak,
            yAxisTop
        ))
    }

    // MARK: - 5. 真窗 hosted NSPopover 动态尺寸同步与「丢」字/代理地址像素防裁切测试

    @MainActor
    func testRealWindowHostedPopoverSizeSyncAndZeroTextClipping() throws {
        let defaults = try makeIsolatedDefaults()
        let model = Monitor(defaults: defaults)
        let sites = ProbeSite.defaultSites
        model.selectedSiteID = sites[2].id // 代理 (.proxy)

        let anchorWindow = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 240, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        anchorWindow.isReleasedWhenClosed = false
        anchorWindow.alphaValue = 0
        let anchorView = NSView(frame: NSRect(x: 80, y: 10, width: 40, height: 24))
        anchorWindow.contentView?.addSubview(anchorView)
        anchorWindow.orderBack(nil)
        defer { anchorWindow.close() }

        let popover = NSPopover()
        popover.animates = false
        popover.behavior = .applicationDefined
        let controller = NSHostingController(rootView: PopoverView(model: model))
        controller.sizingOptions = [.preferredContentSize, .intrinsicContentSize]
        popover.contentViewController = controller
        PopoverSizeSync.sync(controller: controller, popover: popover)
        model.onContentSizeChange = { [weak controller, weak popover] size in
            guard let controller, let popover else { return }
            PopoverSizeSync.sync(controller: controller, popover: popover, preferredSize: size)
        }

        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        defer { if popover.isShown { popover.close() } }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let initialEmptyHeight = popover.contentSize.height

        // 注入含代理地址与非零丢包（渲染「127.0.0.1:8080 · www.gstatic.com」与「±119ms 近1分丢包 13%」）及历史分桶
        model.readings = [
            SiteReading(site: sites[0], target: "直连 · connect.rom.miui.com", measurement: Measurement(avg: 14, jitter: 1.5, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[1], target: "直连 · detectportal.firefox.com", measurement: Measurement(avg: 198, jitter: 14, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[2], target: "127.0.0.1:8080 · www.gstatic.com", measurement: Measurement(avg: 215, jitter: 119, loss: 13.3, disconnected: false, severity: .warning))
        ]
        let end = Date(timeIntervalSince1970: 1_798_528_592)
        model.end = end
        model.buckets = (0..<24).map { (idx: Int) -> Bucket in
            let maxVal: Double = idx == 18 ? 878.0 : 240.0
            let lossVal: Double = idx == 18 ? 13.3 : 0.0
            return Bucket(
                date: end.addingTimeInterval(Double(idx - 24) * 900.0),
                average: 210.0,
                maximum: maxVal,
                loss: lossVal,
                samples: 60,
                responses: 59
            )
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        PopoverSizeSync.sync(controller: controller, popover: popover)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let syncedFitting = controller.view.fittingSize
        XCTAssertGreaterThan(syncedFitting.height, initialEmptyHeight, "Chart + summary must expand height beyond empty placeholder")
        XCTAssertEqual(popover.contentSize.height, syncedFitting.height, accuracy: 1.0)
        XCTAssertEqual(controller.view.bounds.height, syncedFitting.height, accuracy: 1.0)

        let schemes: [(String, NSAppearance.Name, Bool)] = [
            ("light", .aqua, false),
            ("dark", .darkAqua, true)
        ]
        for (schemeName, appearanceName, isDark) in schemes {
            controller.view.appearance = NSAppearance(named: appearanceName)
            popover.appearance = NSAppearance(named: appearanceName)
            PopoverSizeSync.sync(controller: controller, popover: popover)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            let hostView = controller.view
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(hostView.bounds.width * 2),
                pixelsHigh: Int(hostView.bounds.height * 2),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ))
            rep.size = hostView.bounds.size
            hostView.cacheDisplay(in: hostView.bounds, to: rep)

            func rgba(_ x: Int, _ y: Int) -> [Int] {
                var px = [Int](repeating: 0, count: 4)
                rep.getPixel(&px, atX: x, y: y)
                return px
            }

            let selTone = isDark ? Palette.selectedFill.dark : Palette.selectedFill.light
            let wantedSel = [selTone.red, selTone.green, selTone.blue].map { Int(($0 * 255).rounded()) }
            func isSelectedFill(_ x: Int, _ y: Int) -> Bool {
                let px = rgba(x, y)
                return abs(px[0] - wantedSel[0]) <= 14 && abs(px[1] - wantedSel[1]) <= 14 && abs(px[2] - wantedSel[2]) <= 14
            }

            // 定位上下两排选中分段（站点分段 与 时间窗分段，各高 >= 30px，排除下方折线图蓝色细线），其间的独立单行即为 selectedLayerStrip
            var rawBands: [Range<Int>] = []
            var startRow: Int?
            for y in 0...rep.pixelsHigh {
                let count = y < rep.pixelsHigh ? (0..<rep.pixelsWide).filter { isSelectedFill($0, y) }.count : 0
                if count > 60 {
                    if startRow == nil { startRow = y }
                } else if let s = startRow {
                    rawBands.append(s..<y)
                    startRow = nil
                }
            }
            let bands = rawBands.filter { $0.count >= 30 }
            XCTAssertEqual(bands.count, 2, "\(schemeName) 应定位到站点分段与时间分段")
            // NetworkSection VStack spacing = 7pt (14px @ 2x)
            let stripTop = bands[0].upperBound + 14
            let stripBottom = bands[1].lowerBound - 14
            XCTAssertGreaterThan(stripBottom - stripTop, 30, "\(schemeName) selectedLayerStrip 容器高度充足")

            let bg = rgba(8, stripTop)
            func hasInk(inCols cols: Range<Int>, row: Int) -> Bool {
                cols.contains { x in
                    let px = rgba(x, row)
                    return abs(px[0] - bg[0]) > 18 || abs(px[1] - bg[1]) > 18 || abs(px[2] - bg[2]) > 18
                }
            }

            // 左侧代理地址区（28..<320px）与右侧抖动+「近1分丢包 13%」区（360..<688px）均须检出完整字形且顶底留白 >= 2px (>= 1pt)
            for (regionLabel, cols) in [("代理地址", 28..<320), ("抖动与近1分丢包", 360..<688)] {
                let inkedRows = (stripTop..<stripBottom).filter { hasInk(inCols: cols, row: $0) }
                let firstInk = try XCTUnwrap(inkedRows.first, "\(schemeName) \(regionLabel) 未检出文字像素")
                let lastInk = try XCTUnwrap(inkedRows.last, "\(schemeName) \(regionLabel) 未检出文字像素")
                let topMarginPx = firstInk - stripTop
                let bottomMarginPx = (stripBottom - 1) - lastInk
                XCTAssertGreaterThanOrEqual(topMarginPx, 2, "\(schemeName) \(regionLabel) 顶部像素留白不足 (\(topMarginPx)px)")
                XCTAssertGreaterThanOrEqual(bottomMarginPx, 2, "\(schemeName) \(regionLabel) 底部像素留白不足 (\(bottomMarginPx)px)")
            }
        }
    }
}
