import AppKit
import Darwin
import Foundation
import SQLite3
import SwiftUI
import SystemConfiguration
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
        case head405ThenGetDelayedFirstBodyByte(firstByteDelayMs: Int)
        case head405Then103EarlyHints(delayBeforeFinalMs: Int = 0, finalStatus: Int = 200)
        case httpForwardProxy(originPort: Int)
        case headRedirectThen405ThenGetRedirects(headHops: Int, getHops: Int, finalStatus: Int)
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
            var noDelay: Int32 = 1
            _ = setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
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

        case .head405ThenGetDelayedFirstBodyByte(let firstByteDelayMs):
            if method == "HEAD" {
                let resp = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = writeAll(resp)
                Darwin.close(fd)
            } else {
                let headers = [
                    "HTTP/1.1 206 Partial Content",
                    "Content-Type: application/octet-stream",
                    "Content-Range: bytes 0-0/1024",
                    "Content-Length: 1",
                    "Connection: close"
                ].joined(separator: "\r\n") + "\r\n\r\n"
                if writeAll(headers) {
                    Thread.sleep(forTimeInterval: Double(firstByteDelayMs) / 1000.0)
                    _ = writeAll("Z")
                }
                Darwin.close(fd)
            }

        case .head405Then103EarlyHints(let delayBeforeFinalMs, let finalStatus):
            if method == "HEAD" {
                let resp = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = writeAll(resp)
            } else {
                let early = "HTTP/1.1 103 Early Hints\r\nLink: </app.css>; rel=preload; as=style\r\n\r\n"
                if delayBeforeFinalMs <= 0 {
                    let finalResp = "HTTP/1.1 \(finalStatus) \(Self.reason(finalStatus))\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
                    _ = writeAll(early + finalResp)
                } else if writeAll(early) {
                    Thread.sleep(forTimeInterval: Double(delayBeforeFinalMs) / 1000.0)
                    var finalHeaders = [
                        "HTTP/1.1 \(finalStatus) \(Self.reason(finalStatus))",
                        "Content-Type: text/plain",
                        "Content-Length: 1",
                        "Connection: close"
                    ]
                    if finalStatus == 206 {
                        finalHeaders.insert("Content-Range: bytes 0-0/16", at: 2)
                    }
                    _ = writeAll(finalHeaders.joined(separator: "\r\n") + "\r\n\r\nO")
                }
            }
            Darwin.close(fd)

        case .httpForwardProxy(let originPort):
            let upstreamFD = socket(AF_INET, SOCK_STREAM, 0)
            guard upstreamFD >= 0 else {
                Darwin.close(fd)
                return
            }
            var upNoSigPipe: Int32 = 1
            _ = setsockopt(upstreamFD, SOL_SOCKET, SO_NOSIGPIPE, &upNoSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var upAddr = sockaddr_in()
            upAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            upAddr.sin_family = sa_family_t(AF_INET)
            upAddr.sin_port = UInt16(originPort).bigEndian
            upAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let connRC = withUnsafePointer(to: &upAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(upstreamFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connRC == 0 else {
                Darwin.close(upstreamFD)
                Darwin.close(fd)
                return
            }
            // 将 HTTP 代理 absolute-form 请求行转发为源站 origin-form，原样保留编码路径与查询串
            var originPath = path
            if let schemeSep = path.range(of: "://") {
                let afterScheme = path[schemeSep.upperBound...]
                if let slash = afterScheme.firstIndex(of: "/") {
                    originPath = String(afterScheme[slash...])
                } else {
                    originPath = "/"
                }
            }
            let rawLines = rawRequest.components(separatedBy: "\r\n")
            var forwardedLines = ["\(method) \(originPath) HTTP/1.1"]
            if rawLines.count > 1 {
                forwardedLines.append(contentsOf: rawLines.dropFirst())
            }
            let forwardedBytes = Array(forwardedLines.joined(separator: "\r\n").utf8)
            _ = forwardedBytes.withUnsafeBytes { buf in
                Darwin.write(upstreamFD, buf.baseAddress!, forwardedBytes.count)
            }
            var relayBuf = [UInt8](repeating: 0, count: 8192)
            while true {
                let r = Darwin.read(upstreamFD, &relayBuf, relayBuf.count)
                if r <= 0 { break }
                _ = Darwin.write(fd, &relayBuf, r)
            }
            Darwin.close(upstreamFD)
            Darwin.close(fd)

        case .headRedirectThen405ThenGetRedirects(let headHops, let getHops, let finalStatus):
            var currentStep = 0
            if let range = path.range(of: "/hop/"),
               let parsed = Int(path[range.upperBound...]) {
                currentStep = parsed
            }
            if method == "HEAD" {
                if currentStep < headHops {
                    let nextURL = "http://127.0.0.1:\(port)/hop/\(currentStep + 1)"
                    let resp = "HTTP/1.1 302 Found\r\nLocation: \(nextURL)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = writeAll(resp)
                } else {
                    let resp = "HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = writeAll(resp)
                }
                Darwin.close(fd)
            } else {
                if currentStep < getHops {
                    let nextURL = "http://127.0.0.1:\(port)/hop/\(currentStep + 1)"
                    let resp = "HTTP/1.1 302 Found\r\nLocation: \(nextURL)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = writeAll(resp)
                } else {
                    let resp = "HTTP/1.1 \(finalStatus) \(Self.reason(finalStatus))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = writeAll(resp)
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

    private func runSingleProberTick(
        _ prober: NetworkProber,
        sites: [ProbeSite],
        proxy: ProxyMode,
        wake: Bool = false
    ) async -> [SiteReading] {
        let startedAt = Date()
        let tick = await prober.prepareTick(sites: sites, proxy: proxy, wake: wake)
        var readings: [SiteReading] = []
        for dispatch in tick.dispatches {
            let report = await prober.runSingleProbe(dispatch)
            if case .committed(let live, _) = await prober.commitSiteProbe(
                dispatch,
                report: report,
                startedAt: startedAt,
                wake: wake,
                shouldDrainHistory: false
            ) {
                readings.append(live)
            }
        }
        return readings
    }

    // MARK: - 1. 站点 CRUD、槽位单调不复用、持久化与输入校验

    func testDefaultSitesCRUDMonotonicSlotsAndValidation() throws {
        let defaults = try makeIsolatedDefaults()

        // 默认宽带 2 站、代理 2 站；前三站沿用固定槽位 1 / 3 / 2，全新安装时 GitHub 从 4 起分配
        let initial = ProbeSiteStore.loadSites(defaults: defaults)
        XCTAssertEqual(initial, ProbeSite.defaultSites)
        XCTAssertEqual(initial.map(\.id), ["cn-direct", "global-direct", "proxy-exit", "proxy-github"])
        XCTAssertEqual(initial.map(\.storageSlot), [1, 3, 2, 4])
        XCTAssertEqual(initial.map(\.name), ["大陆", "海外", "Google", "GitHub"])
        XCTAssertEqual(initial.map(\.url), [
            "https://connect.rom.miui.com/generate_204",
            "https://detectportal.firefox.com/success.txt",
            "https://www.gstatic.com/generate_204",
            "https://github.githubassets.com/favicons/favicon.svg"
        ])
        XCTAssertEqual(initial.map(\.routePolicy), [.direct, .direct, .proxy, .proxy])
        XCTAssertEqual(initial.map(\.latencyLimitMs), [300.0, 500.0, 500.0, 500.0])
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 5)

        // 新增 4 个自定义站点（槽位 5, 6, 7, 8），自定义 .direct/.proxy 站点均使用 500ms 高延迟阈值，达上限 8 个后拒绝第 9 个
        let s4 = try ProbeSiteStore.addSite(
            name: "  Cloudflare ", url: "https://1.1.1.1/cdn-cgi/trace", routePolicy: .direct, defaults: defaults
        ).get()
        XCTAssertEqual(s4.last?.storageSlot, 5)
        XCTAssertEqual(s4.last?.name, "Cloudflare")
        XCTAssertEqual(s4.last?.compactName, "Cloudf")
        XCTAssertEqual(s4.last?.latencyLimitMs, 500.0)

        let s5 = try ProbeSiteStore.addSite(
            name: "海外开发测试站", url: "https://[::1]:8443/health", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(s5.last?.storageSlot, 6)
        XCTAssertEqual(s5.last?.compactName, "海外开发")

        let s6 = try ProbeSiteStore.addSite(
            name: "Punycode", url: "https://xn--fiqs8s.cn/status_204", routePolicy: .direct, defaults: defaults
        ).get()
        XCTAssertEqual(s6.last?.storageSlot, 7)
        let s7 = try ProbeSiteStore.addSite(
            name: "第八站", url: "https://example.org/8", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(s7.count, 8)
        XCTAssertEqual(s7.last?.storageSlot, 8)

        // 超过 8 个站点被拒
        XCTAssertEqual(
            ProbeSiteStore.addSite(name: "第九站", url: "https://example.org", routePolicy: .direct, defaults: defaults),
            .failure(.tooManySites)
        )

        // 删除槽位 5 和 6 后再新增，槽位必须为 9（绝不复用 5 或 6）
        let id4 = try XCTUnwrap(s7.first(where: { $0.storageSlot == 5 })?.id)
        let id5 = try XCTUnwrap(s7.first(where: { $0.storageSlot == 6 })?.id)
        _ = try ProbeSiteStore.deleteSite(id: id4, defaults: defaults).get()
        _ = try ProbeSiteStore.deleteSite(id: id5, defaults: defaults).get()
        let afterReAdd = try ProbeSiteStore.addSite(
            name: "新自定义", url: "http://example.com:8080/ping", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(afterReAdd.last?.storageSlot, 9)
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 10)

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
        XCTAssertEqual(edited.storageSlot, 9)

        // 恢复默认：还原 4 个默认站点，槽位只增不减；未经迁移登记的 GitHub 取新槽位，重复恢复不再增长
        let restored = ProbeSiteStore.resetToDefaults(defaults: defaults)
        XCTAssertEqual(restored.map(\.id), ProbeSite.defaultSites.map(\.id))
        XCTAssertEqual(restored.map(\.storageSlot), [1, 3, 2, 10])
        XCTAssertEqual(ProbeSiteStore.resetToDefaults(defaults: defaults), restored)
        XCTAssertEqual(ProbeSiteStore.nextSlot(defaults: defaults), 11)
        let postResetAdd = try ProbeSiteStore.addSite(
            name: "重置后首站", url: "https://example.net", routePolicy: .proxy, defaults: defaults
        ).get()
        XCTAssertEqual(postResetAdd.last?.storageSlot, 11)

        // 强约束：至少保留 1 个启用站点、至少保留 1 个站点
        _ = ProbeSiteStore.resetToDefaults(defaults: defaults)
        _ = try ProbeSiteStore.deleteSite(id: "proxy-github", defaults: defaults).get()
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
        _ = try ProbeSiteStore.deleteSite(id: "proxy-github", defaults: defaults).get()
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

        // 大陆直连与海外直连（global-direct）均显式注入空字典 [:] 绕过 macOS CFNetwork 系统代理，并对 isProxyConnection fail-closed
        XCTAssertTrue(NetworkProber.directProxyDictionary.isEmpty)
        for site in [directSite, overseasDirectSite] {
            let directPlanAuto = NetworkProber.buildProbePlan(
                for: site, proxyMode: .systemAuto, systemProxies: systemProxies
            )
            let directDict = try XCTUnwrap(directPlanAuto.proxyDictionary)
            XCTAssertTrue(directDict.isEmpty, "CFNetwork requires empty dictionary [:] to bypass scutil --proxy")

            let directPlanManual = NetworkProber.buildProbePlan(
                for: site, proxyMode: .manual("127.0.0.1", 8080), systemProxies: systemProxies
            )
            XCTAssertEqual(directPlanManual.proxyConfiguration, .direct)
            XCTAssertEqual(directPlanManual.proxyDictionary?.isEmpty, true)
        }
        let spoofedProxyTx = ProbeTransactionTiming(
            fetchStart: Date(),
            requestStart: Date(),
            responseStart: Date(),
            responseEnd: Date(),
            isProxyConnection: true
        )
        XCTAssertTrue(NetworkProber.violatesDirectRoutePolicy(proxyConfiguration: .direct, transactions: [spoofedProxyTx]))
        XCTAssertFalse(NetworkProber.violatesDirectRoutePolicy(proxyConfiguration: .httpProxy(host: "127.0.0.1", port: 8080), transactions: [spoofedProxyTx]))

        // 即使 HTTP 返回 204，只要 .direct 策略观测到 isProxyConnection == true，executeHTTPProbeDetailed 必须 fail-closed 拒收为 nil
        final class Direct204StubProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let directPlanForFailClosed = NetworkProber.buildProbePlan(
            for: directSite, proxyMode: .systemAuto, systemProxies: systemProxies
        )
        let leakedReport = await NetworkProber.executeHTTPProbeDetailed(
            directPlanForFailClosed,
            protocolClasses: [Direct204StubProtocol.self],
            syntheticTransactions: [spoofedProxyTx]
        )
        XCTAssertNil(leakedReport.rttMs, ".direct must fail closed if transaction routed via proxy")
        XCTAssertTrue(leakedReport.isProxyConnection)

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
        XCTAssertLessThan(fbWall, 0.2, "GET fallback must cancel slow tail immediately (<200ms) once headers and first byte arrive")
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

        // g) 冷连接 1-RTT + 超额握手卡顿校准（A2 四组黄金用例）
        let t0 = Date(timeIntervalSince1970: 1_798_500_000)
        func makeTiming(preRequestMs: Double, httpRTTMs: Double, isProxy: Bool = false) -> ProbeTransactionTiming {
            let req = t0.addingTimeInterval(preRequestMs / 1000.0)
            let end = req.addingTimeInterval(httpRTTMs / 1000.0)
            return ProbeTransactionTiming(
                fetchStart: t0,
                requestStart: req,
                responseStart: end.addingTimeInterval(-0.002),
                responseEnd: end,
                isProxyConnection: isProxy
            )
        }
        // ① 健康美国代理（preRequest=251ms, httpRTT=238ms）-> 238ms < 500ms 不误报
        let usProxyRTT = NetworkProber.calibratedRTTMs(
            [makeTiming(preRequestMs: 251, httpRTTMs: 238, isProxy: true)], isHTTPS: true, fallback: 999
        )
        XCTAssertEqual(usProxyRTT, 238.0, accuracy: 0.01)
        XCTAssertLessThan(usProxyRTT, 500.0)

        // ② 跨海直连（preRequest=131ms, httpRTT=63ms）-> 63ms
        let overseasDirectRTT = NetworkProber.calibratedRTTMs(
            [makeTiming(preRequestMs: 131, httpRTTMs: 63)], isHTTPS: true, fallback: 999
        )
        XCTAssertEqual(overseasDirectRTT, 63.0, accuracy: 0.01)

        // ③ TLS 握手丢包重传卡顿（preRequest=1200ms, httpRTT=95ms）-> 95 + (1200 - (2.5*95+40)) = 1017.5ms > 500ms
        let stalledHandshakeRTT = NetworkProber.calibratedRTTMs(
            [makeTiming(preRequestMs: 1200, httpRTTMs: 95)], isHTTPS: true, fallback: 999
        )
        XCTAssertEqual(stalledHandshakeRTT, 1017.5, accuracy: 0.01)
        XCTAssertGreaterThan(stalledHandshakeRTT, 500.0)

        // ④ 上游真高延迟（httpRTT=680ms）-> >= 680ms 触发告警
        let upstreamHighRTT = NetworkProber.calibratedRTTMs(
            [makeTiming(preRequestMs: 820, httpRTTMs: 680, isProxy: true)], isHTTPS: true, fallback: 999
        )
        XCTAssertEqual(upstreamHighRTT, 680.0, accuracy: 0.01)

        // h) R3 & 复审 #5/#6/#7 专项：
        // ① CFNetwork URLSessionDataTask 真实边界：当服务器声明 Content-Length > 0 却扣住首字节超过 3.0s 时，
        //    CFNetwork 不会提前下发 didReceive response，异步超时护栏如实在 3.0s 截止返回 nil 不挂起
        let delayedFirstByteServer = try LoopbackHTTPServer(behavior: .head405ThenGetDelayedFirstBodyByte(firstByteDelayMs: 3500))
        defer { delayedFirstByteServer.stop() }
        let delayedFirstByteSite = ProbeSite(
            id: "delayed-first-byte",
            storageSlot: 9,
            name: "首字节慢",
            url: "http://127.0.0.1:\(delayedFirstByteServer.port)/portal",
            routePolicy: .direct,
            isEnabled: true
        )
        let delayedPlan = NetworkProber.buildProbePlan(
            for: delayedFirstByteSite, proxyMode: .disabled, systemProxies: [:], timeoutSeconds: 3.0
        )
        let delayedStart = ProcessInfo.processInfo.systemUptime
        let delayedReport = await NetworkProber.executeHTTPProbeDetailed(delayedPlan)
        let delayedElapsed = ProcessInfo.processInfo.systemUptime - delayedStart
        XCTAssertNil(delayedReport.rttMs, "CFNetwork withholds didReceive when Content-Length > 0 and 0 body bytes arrive; 3.0s guardrail must time out cleanly to nil")
        XCTAssertEqual(delayedReport.isProxyConnection, false)
        XCTAssertGreaterThanOrEqual(delayedElapsed, 2.8)
        XCTAssertLessThan(delayedElapsed, 3.6, "Async timeout guardrail must bound withheld first-byte stall around 3.0s")

        // ② 真实 loopback HTTP 代理 + 源站双计数、百分号编码/尾斜杠保留与 #fragment 剥离（HEAD 与 GET Range 请求目标严格等价）
        let encodedOrigin = try LoopbackHTTPServer(behavior: .head405ThenGetRange(bodyBytes: 32, slowTailDelayMs: 0))
        defer { encodedOrigin.stop() }
        let forwardingProxy = try LoopbackHTTPServer(behavior: .httpForwardProxy(originPort: encodedOrigin.port))
        defer { forwardingProxy.stop() }
        let encodedURL = "http://example.org/encoded%20test/a%2Fb/?q=hello%20there#local"
        let encodedSite = ProbeSite(
            id: "encoded-proxy-get",
            storageSlot: 12,
            name: "编码代理",
            url: encodedURL,
            routePolicy: .proxy,
            isEnabled: true
        )
        let encodedPlan = NetworkProber.buildProbePlan(
            for: encodedSite,
            proxyMode: .manual("127.0.0.1", forwardingProxy.port),
            systemProxies: [:]
        )
        let encodedReport = await NetworkProber.executeHTTPProbeDetailed(encodedPlan)
        XCTAssertNotNil(encodedReport.rttMs)
        XCTAssertEqual(encodedReport.statusCode, 206)
        XCTAssertTrue(encodedReport.usedGETFallback)
        // 明文 HTTP 转发代理下 CFNetwork transactionMetrics.isProxyConnection 真实值为 false（绝不由配置常量伪造为 true；HTTPS CONNECT 真实代理见 live 测试为 true）
        XCTAssertFalse(encodedReport.isProxyConnection)

        let proxyStats = forwardingProxy.stats()
        let encodedOriginStats = encodedOrigin.stats()
        XCTAssertEqual(proxyStats.accepted, 2, "Both HEAD and GET fallback must traverse the HTTP proxy stub")
        XCTAssertEqual(encodedOriginStats.accepted, 2, "Both HEAD and GET fallback must reach the origin server via proxy")
        let proxyFirstLines = proxyStats.requests.map { $0.components(separatedBy: "\r\n").first ?? "" }
        let originFirstLines = encodedOriginStats.requests.map { $0.components(separatedBy: "\r\n").first ?? "" }
        XCTAssertEqual(proxyFirstLines, [
            "HEAD http://example.org/encoded%20test/a%2Fb/?q=hello%20there HTTP/1.1",
            "GET http://example.org/encoded%20test/a%2Fb/?q=hello%20there HTTP/1.1"
        ], "Proxy request lines must preserve %20/%2F/trailing slash and strip #fragment identically for HEAD and GET")
        XCTAssertEqual(originFirstLines, [
            "HEAD /encoded%20test/a%2Fb/?q=hello%20there HTTP/1.1",
            "GET /encoded%20test/a%2Fb/?q=hello%20there HTTP/1.1"
        ])

        // ③ HEAD 405 后服务器同包或分包（间隔 250ms）先写 103 Early Hints 再写最终 200/206：
        //    URLSession 跳过 103，且分包等待时 calibratedRTTMs 以最终非 1xx 响应头时间校准 RTT >= 200ms（含 HEAD->GET 与记忆后直发 GET）
        let earlyHintsServer = try LoopbackHTTPServer(behavior: .head405Then103EarlyHints(delayBeforeFinalMs: 0, finalStatus: 200))
        defer { earlyHintsServer.stop() }
        let earlyHintsSite = ProbeSite(
            id: "early-hints-103",
            storageSlot: 13,
            name: "早期提示",
            url: "http://127.0.0.1:\(earlyHintsServer.port)/hints",
            routePolicy: .direct,
            isEnabled: true
        )
        let earlyHintsPlan = NetworkProber.buildProbePlan(
            for: earlyHintsSite, proxyMode: .disabled, systemProxies: [:]
        )
        let earlyHintsReport = await NetworkProber.executeHTTPProbeDetailed(earlyHintsPlan)
        XCTAssertNotNil(earlyHintsReport.rttMs, "103 Early Hints before 200 OK must be skipped rather than treated as failure")
        XCTAssertEqual(earlyHintsReport.statusCode, 200)
        XCTAssertTrue(earlyHintsReport.usedGETFallback)

        // 分包 103 -> sleep 250ms -> 200 OK（首次 HEAD 405 -> GET 回退）
        earlyHintsServer.setBehavior(.head405Then103EarlyHints(delayBeforeFinalMs: 250, finalStatus: 200))
        let splitFallbackReport = await NetworkProber.executeHTTPProbeDetailed(earlyHintsPlan)
        let splitFallbackRTT = try XCTUnwrap(splitFallbackReport.rttMs)
        XCTAssertEqual(splitFallbackReport.statusCode, 200)
        XCTAssertTrue(splitFallbackReport.usedGETFallback)
        XCTAssertGreaterThanOrEqual(splitFallbackRTT, 200.0, "Split 103 -> 250ms -> 200 OK must include wait for final 200 headers")

        // 分包 103 -> sleep 250ms -> 206 Partial Content（记忆 405 后 preferGETRange 直发 GET）
        earlyHintsServer.setBehavior(.head405Then103EarlyHints(delayBeforeFinalMs: 250, finalStatus: 206))
        let directGETEarlyPlan = NetworkProber.buildProbePlan(
            for: earlyHintsSite, proxyMode: .disabled, systemProxies: [:], preferGETRange: true
        )
        let splitDirectGETReport = await NetworkProber.executeHTTPProbeDetailed(directGETEarlyPlan)
        let splitDirectGETRTT = try XCTUnwrap(splitDirectGETReport.rttMs)
        XCTAssertEqual(splitDirectGETReport.statusCode, 206)
        XCTAssertTrue(splitDirectGETReport.usedGETFallback)
        XCTAssertGreaterThanOrEqual(splitDirectGETRTT, 200.0, "Direct GET Range after split 103 -> 250ms -> 206 must report >= 200ms")

        // ② 记忆 405/501 站点：首拍 HEAD(405)+GET，第二拍直接发 GET Range（不再重复发失败 HEAD），配置变更后重置
        let memory405Server = try LoopbackHTTPServer(behavior: .head405ThenGetRange(bodyBytes: 128, slowTailDelayMs: 0))
        defer { memory405Server.stop() }
        var memSite = ProbeSite(
            id: "remember-405",
            storageSlot: 10,
            name: "记忆405",
            url: "http://127.0.0.1:\(memory405Server.port)/check",
            routePolicy: .direct,
            isEnabled: true
        )
        let memProber = NetworkProber(proxySettingsReader: { [:] })
        let firstMemReadings = await runSingleProberTick(memProber, sites: [memSite], proxy: .disabled)
        XCTAssertNotNil(firstMemReadings.first?.measurement?.avgLatencyMs)
        XCTAssertEqual(memory405Server.stats().requests.count, 2) // HEAD + GET

        let secondMemReadings = await runSingleProberTick(memProber, sites: [memSite], proxy: .disabled)
        XCTAssertNotNil(secondMemReadings.first?.measurement?.avgLatencyMs)
        let allMemRequests = memory405Server.stats().requests
        XCTAssertEqual(allMemRequests.count, 3, "Second tick must send GET Range directly without repeating failed HEAD")
        XCTAssertTrue(allMemRequests[2].hasPrefix("GET "))
        XCTAssertTrue(allMemRequests[2].localizedCaseInsensitiveContains("Range: bytes=0-0"))

        // 修改站点 URL 后重置 405 记忆，重新先探 HEAD
        memory405Server.setBehavior(.status(200))
        memSite.url = "http://127.0.0.1:\(memory405Server.port)/updated"
        _ = await runSingleProberTick(memProber, sites: [memSite], proxy: .disabled)
        XCTAssertTrue(memory405Server.stats().requests.last?.hasPrefix("HEAD ") == true)

        // ③ HEAD -> GET 回退共享总重定向上限 2：HEAD 跳 1 次 + GET 跳 1 次（共 2 次）成功；HEAD 跳 1 次 + GET 跳 2 次（共 3 次）拒绝
        let sharedRedirServer = try LoopbackHTTPServer(
            behavior: .headRedirectThen405ThenGetRedirects(headHops: 1, getHops: 1, finalStatus: 200)
        )
        defer { sharedRedirServer.stop() }
        let sharedRedirSite = ProbeSite(
            id: "shared-redir",
            storageSlot: 11,
            name: "共享跳转",
            url: "http://127.0.0.1:\(sharedRedirServer.port)/start",
            routePolicy: .direct,
            isEnabled: true
        )
        let sharedPlan = NetworkProber.buildProbePlan(for: sharedRedirSite, proxyMode: .disabled, systemProxies: [:])
        let shared2Total = await NetworkProber.executeHTTPProbe(sharedPlan)
        XCTAssertNotNil(shared2Total, "1 HEAD redirect + 1 GET redirect (total 2) must succeed")

        sharedRedirServer.setBehavior(.headRedirectThen405ThenGetRedirects(headHops: 1, getHops: 2, finalStatus: 200))
        let shared3Total = await NetworkProber.executeHTTPProbe(sharedPlan)
        XCTAssertNil(shared3Total, "1 HEAD redirect + 2 GET redirects (total 3 > 2) must be rejected")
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

        // R4 精确回归序列 ①：30×95ms -> 3×nil 断流 (.critical) -> 3×95ms 恢复 (.healthy) -> 单次 520ms（无新增丢包）绝不重报丢包 Warning
        var postOutageTracker = SiteHealthTracker(capacity: 30, latencyLimitMs: 500.0)
        _ = postOutageTracker.append(Array(repeating: 95.0, count: 30))
        XCTAssertEqual(postOutageTracker.current.severity, .healthy)
        XCTAssertEqual(postOutageTracker.append([nil, nil, nil]).severity, .critical)
        XCTAssertEqual(postOutageTracker.append([95.0]).severity, .critical)
        XCTAssertEqual(postOutageTracker.append([95.0]).severity, .warning)
        XCTAssertEqual(postOutageTracker.append([95.0]).severity, .healthy)
        let singleHighAfterRecoveredOutage = postOutageTracker.append([520.0])
        XCTAssertEqual(
            singleHighAfterRecoveredOutage.severity,
            .healthy,
            "Single 520ms packet without new packet loss must NOT resurrect resolved outage into loss warning"
        )

        // R4 精确回归序列 ②：30×95ms 后重复「810, 100, 100, 100」，第 2 峰与第 3 峰均必须触发严重尖峰 Warning，且 3 次 100ms 正常恢复
        var periodicSpikeTracker = SiteHealthTracker(capacity: 30, latencyLimitMs: 500.0)
        _ = periodicSpikeTracker.append(Array(repeating: 95.0, count: 30))
        // 第 1 峰：最近 10 次仅 1 个 >= 750ms，保持 healthy
        XCTAssertEqual(periodicSpikeTracker.append([810.0]).severity, .healthy)
        XCTAssertEqual(periodicSpikeTracker.append([100.0, 100.0, 100.0]).severity, .healthy)
        // 第 2 峰：最近 10 次含 2 个 810ms -> 立即进入 warning，随后 3 次 100ms 恢复 healthy
        XCTAssertEqual(periodicSpikeTracker.append([810.0]).severity, .warning)
        XCTAssertEqual(periodicSpikeTracker.append([100.0]).severity, .warning)
        XCTAssertEqual(periodicSpikeTracker.append([100.0]).severity, .warning)
        XCTAssertEqual(periodicSpikeTracker.append([100.0]).severity, .healthy)
        // 恢复后继续正常 100ms 不回跳，但紧接着第 3 峰 810ms 与 10 次内第 2 峰组合必须立即告警！
        XCTAssertEqual(periodicSpikeTracker.append([810.0]).severity, .warning)
        XCTAssertEqual(periodicSpikeTracker.append([100.0, 100.0, 100.0]).severity, .healthy)
        XCTAssertEqual(periodicSpikeTracker.append([100.0]).severity, .healthy)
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

        // 纵轴只看折线均值：941.3ms 尖峰不参与，均值接近 878ms 时仍完整覆盖
        let lineTop = try XCTUnwrap(ChartPoint.points(from: hourBuckets, window: .hour).map(\.value).max())
        XCTAssertLessThan(lineTop, overallPeak)
        let scale878 = ChartScale.niceUpperBound(peak: 877.913237)
        XCTAssertEqual(scale878, 1000)
        XCTAssertEqual(ChartScale.yAxisValues(scale: scale878), [0, 500, 1000])
        XCTAssertGreaterThanOrEqual(scale878, 877.913237)

        let scale941 = ChartScale.niceUpperBound(peak: 941.3)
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
        let yAxisTop = ChartScale.niceUpperBound(peak: proxyMaxBucketAvg)

        XCTAssertEqual(proxyWeightedAvg, 210.913832, accuracy: 0.01)
        XCTAssertEqual(proxyMaxBucketAvg, 310.988676, accuracy: 0.01)
        XCTAssertEqual(proxyPeak, 877.913237, accuracy: 0.01)
        XCTAssertEqual(yAxisTop, 400.0)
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
        _ = try ProbeSiteStore.addSite(name: "代理三", url: "https://example.org", routePolicy: .proxy, defaults: defaults).get()
        let model = Monitor(defaults: defaults)
        let sites = model.sites
        model.selectedLayer = .proxy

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

        // 注入带告警的代理读数及三条折线的历史分桶
        model.readings = [
            SiteReading(site: sites[0], target: "直连 · connect.rom.miui.com", measurement: Measurement(avg: 14, jitter: 1.5, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[1], target: "直连 · detectportal.firefox.com", measurement: Measurement(avg: 198, jitter: 14, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[2], target: "127.0.0.1:8080 · www.gstatic.com", measurement: Measurement(avg: 215, jitter: 119, loss: 13.3, disconnected: false, severity: .warning))
        ]
        let end = Date(timeIntervalSince1970: 1_798_528_592)
        model.end = end
        model.series = [2, 4, 5].map {
            ChartFixture.series(slot: $0, level: 210, end: end, outageAt: 18)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        PopoverSizeSync.sync(controller: controller, popover: popover)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let syncedFitting = controller.view.fittingSize
        XCTAssertEqual(syncedFitting.height, initialEmptyHeight, accuracy: 1.0, "有无采样不改变弹窗高度")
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

            // 定位上下两排选中分段（层分段与时间窗分段，各高 >= 30px）；时间窗分段下方依次为图表与摘要表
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
            XCTAssertEqual(bands.count, 2, "\(schemeName) 应定位到层分段与时间分段")
            // 间距 7pt + 图表 100pt + 间距 5pt 后是摘要表：表头 14pt，三行各 16pt，行距 2pt
            let tableTop = bands[1].upperBound + (7 + 100 + 5) * 2
            let rows = [("表头", tableTop, 28)] + (0..<3).map { ("第\($0 + 1)行", tableTop + 32 + $0 * 36, 32) }
            let bg = rgba(8, tableTop)
            func hasInk(inCols cols: Range<Int>, row: Int) -> Bool {
                cols.contains { x in
                    let px = rgba(x, row)
                    return abs(px[0] - bg[0]) > 18 || abs(px[1] - bg[1]) > 18 || abs(px[2] - bg[2]) > 18
                }
            }

            // 名称列与四个数字列都须检出完整字形，且顶底各留白 >= 1px
            for (rowLabel, top, height) in rows {
                for (columnLabel, cols) in [("名称", 28..<300), ("数字", 340..<688)] {
                    let label = "\(schemeName) \(rowLabel) \(columnLabel)"
                    let inkedRows = (top..<(top + height)).filter { hasInk(inCols: cols, row: $0) }
                    let firstInk = try XCTUnwrap(inkedRows.first, "\(label) 未检出文字像素")
                    let lastInk = try XCTUnwrap(inkedRows.last)
                    XCTAssertGreaterThan(inkedRows.count, 10, "\(label) 字形不完整")
                    XCTAssertGreaterThanOrEqual(firstInk - top, 1, "\(label) 顶部被裁")
                    XCTAssertGreaterThanOrEqual(top + height - 1 - lastInk, 1, "\(label) 底部被裁")
                }
            }
        }
    }

    // MARK: - 429 限流

    func testRateLimitedResponseIsNotAFailure() async throws {
        let server = try LoopbackHTTPServer(behavior: .status(429, extraHeaders: ["Retry-After": "120"]))
        defer { server.stop() }
        func report(path: String, preferGETRange: Bool = false) async -> HTTPProbeReport {
            let site = ProbeSite(
                id: "limited", storageSlot: 9, name: "限流站", url: "http://127.0.0.1:\(server.port)/\(path)", routePolicy: .direct
            )
            return await NetworkProber.executeHTTPProbeDetailed(NetworkProber.buildProbePlan(
                for: site, proxyMode: .disabled, systemProxies: [:], preferGETRange: preferGETRange
            ))
        }
        for item in [await report(path: "generate_204"), await report(path: "ok"), await report(path: "ok", preferGETRange: true)] {
            XCTAssertTrue(item.isRateLimited)
            XCTAssertEqual(item.statusCode, 429)
            XCTAssertNil(item.rttMs)
            XCTAssertEqual(item.retryAfterSeconds, 120)
        }
        server.setBehavior(.status(429, extraHeaders: ["Retry-After": "0"]))
        let zero = await report(path: "ok")
        XCTAssertTrue(zero.isRateLimited)
        XCTAssertNil(zero.retryAfterSeconds)
        server.setBehavior(.status(503, extraHeaders: ["Retry-After": "120"]))
        let unavailable = await report(path: "ok")
        XCTAssertFalse(unavailable.isRateLimited)
    }

    // MARK: - 6. R1/R2/R6/R7/R8 调度隔离、在途慢探改配置防串线、HTTP/SOCKS 同端口签名与首拍 Pending 回归测试

    @MainActor
    func testMonitorPerSiteIndependentCadenceUnderSlowSite() async throws {
        let defaults = try makeIsolatedDefaults()
        let history = try HistoryStore(path: ":memory:")

        final class CadenceRecorder: @unchecked Sendable {
            let lock = NSLock()
            var counts: [String: Int] = [:]
            func record(_ siteID: String) {
                lock.withLock { counts[siteID, default: 0] += 1 }
            }
            func snapshot() -> [String: Int] {
                lock.withLock { counts }
            }
        }
        let recorder = CadenceRecorder()
        let prober = NetworkProber(
            proxySettingsReader: { [:] },
            executor: { plan in
                recorder.record(plan.site.id)
                if plan.site.id == "proxy-exit" {
                    try? await Task.sleep(nanoseconds: 2_800_000_000)
                    return 220.0
                }
                try? await Task.sleep(nanoseconds: 15_000_000)
                return plan.site.id == "cn-direct" ? 16.0 : 185.0
            }
        )

        let monitor = Monitor(defaults: defaults, prober: prober, gatewayProber: .stub, history: history)
        monitor.start()
        defer { monitor.stop() }

        // 运行约 6.5s（0s、2s、4s、6s 共 4 拍）：2.8s 慢站不应拖慢两个 15ms 快站的 2.0s 采样周期
        try await Task.sleep(nanoseconds: 6_500_000_000)
        let counts = recorder.snapshot()
        XCTAssertGreaterThanOrEqual(counts["cn-direct", default: 0], 4, "Fast site cn-direct must keep 2.0s cadence")
        XCTAssertGreaterThanOrEqual(counts["global-direct", default: 0], 4, "Fast site global-direct must keep 2.0s cadence")
        XCTAssertEqual(counts["proxy-exit", default: 0], 2, "2.8s slow site skips only its own overlapping 2s ticks")

        // readings 顺序必须严格保持 sites 配置顺序
        XCTAssertEqual(monitor.readings.map(\.site.id), ProbeSite.defaultSites.map(\.id))
    }

    @MainActor
    func testMonitorDiscardsStaleInFlightProbeAcrossRapidEditsAndDisable() async throws {
        let defaults = try makeIsolatedDefaults()
        let history = try HistoryStore(path: ":memory:")

        // ① 慢探期间连续 A -> B -> C 改地址：旧 A (900ms) / B (850ms) 返回后绝不污染新配置 C (24ms) 的读数或历史库，且不打断未变更兄弟站点
        _ = try ProbeSiteStore.updateSite(
            id: "proxy-exit",
            name: "代理",
            url: "https://a.example.com/probe",
            routePolicy: .proxy,
            defaults: defaults
        ).get()

        let prober = NetworkProber(
            proxySettingsReader: { [:] },
            executor: { plan in
                let host = plan.url.host ?? ""
                if host == "a.example.com" {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    return 900.0
                }
                if host == "b.example.com" {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    return 850.0
                }
                if host == "c.example.com" {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    return 24.0
                }
                if host == "slow-disable.example.com" {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    return 920.0
                }
                return 18.0
            }
        )

        let monitor = Monitor(defaults: defaults, prober: prober, gatewayProber: .stub, history: history)
        defer { monitor.stop() }
        monitor.refresh()
        try await Task.sleep(nanoseconds: 80_000_000) // A 已在途，cn-direct/global-direct 已完成首拍

        let sitesB = try ProbeSiteStore.updateSite(
            id: "proxy-exit", name: "代理", url: "https://b.example.com/probe", routePolicy: .proxy, defaults: defaults
        ).get()
        monitor.applyUpdatedSites(sitesB)
        try await Task.sleep(nanoseconds: 40_000_000) // B 也在途

        let sitesC = try ProbeSiteStore.updateSite(
            id: "proxy-exit", name: "代理", url: "https://c.example.com/probe", routePolicy: .proxy, defaults: defaults
        ).get()
        monitor.applyUpdatedSites(sitesC)

        // 等待超过 450ms 让旧 A/B 任务全部走到末尾
        try await Task.sleep(nanoseconds: 600_000_000)

        let proxyReading = try XCTUnwrap(monitor.reading(for: "proxy-exit"))
        XCTAssertTrue(proxyReading.target.contains("c.example.com"))
        XCTAssertEqual(proxyReading.measurement?.avgLatencyMs ?? -1, 24.0, accuracy: 0.1)
        XCTAssertEqual(proxyReading.severity, .healthy)

        let slot2Buckets = try await history.buckets(slot: 2, window: .hour, now: Date().addingTimeInterval(5))
        let maxRecorded = slot2Buckets.compactMap(\.maximum).max() ?? 0
        XCTAssertEqual(maxRecorded, 24.0, accuracy: 0.1, "Stale 900ms/850ms probes from A/B must NEVER be written to HistoryStore")

        // ② 慢探在途期间停用站点：迟到返回绝不让已停用站点重新出现在 readings 或复燃告警
        let sitesBeforeDisable = try ProbeSiteStore.updateSite(
            id: "proxy-exit", name: "代理", url: "https://slow-disable.example.com/probe", routePolicy: .proxy, defaults: defaults
        ).get()
        monitor.applyUpdatedSites(sitesBeforeDisable)
        try await Task.sleep(nanoseconds: 80_000_000) // slow-disable 已在途

        let disabledSites = try ProbeSiteStore.setSiteEnabled(id: "proxy-exit", isEnabled: false, defaults: defaults).get()
        monitor.applyUpdatedSites(disabledSites)
        XCTAssertNil(monitor.reading(for: "proxy-exit"))

        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertNil(monitor.reading(for: "proxy-exit"), "Late probe for disabled site must be discarded")
        XCTAssertEqual(NetworkVerdict(monitor.readings).severity, .healthy)
    }

    @MainActor
    func testMonitorPreservesPreStartExternalTimersAndFencesStopBeforePrepareTick() async throws {
        // ① 复审 #1：严格按 AppDelegate 顺序（先 monitor.repeatEvery 再 monitor.start()），验证外部定时器在 start()/stop() 后持续触发
        let defaults1 = try makeIsolatedDefaults()
        let history1 = try HistoryStore(path: ":memory:")
        let fastProber = NetworkProber(proxySettingsReader: { [:] }, executor: { _ in 18.0 })
        let monitor1 = Monitor(defaults: defaults1, prober: fastProber, gatewayProber: .stub, history: history1)
        var externalTicks = 0
        let externalTimer = monitor1.repeatEvery(0.05) {
            externalTicks += 1
        }
        defer {
            externalTimer.invalidate()
            monitor1.stop()
        }

        // CI 虚拟机的定时器调度有抖动：按截止时间轮询，不用固定等待。
        func waitForTicks(atLeast target: Int, timeout: TimeInterval) async throws {
            let deadline = Date().addingTimeInterval(timeout)
            while externalTicks < target && Date() < deadline {
                try await Task.sleep(nanoseconds: 40_000_000)
            }
        }

        monitor1.start()
        try await waitForTicks(atLeast: 3, timeout: 1.5)
        let ticksWhileStarted = externalTicks
        XCTAssertGreaterThanOrEqual(ticksWhileStarted, 3, "monitor.start() must NEVER invalidate pre-registered repeatEvery timers")

        monitor1.stop()
        try await waitForTicks(atLeast: ticksWhileStarted + 1, timeout: 1.0)
        XCTAssertGreaterThan(externalTicks, ticksWhileStarted, "monitor.stop() must only invalidate Monitor-owned probe/prune timers")

        // ② 复审 #8：同帧连续调用 monitor.refresh() + monitor.stop()，等待 150ms 后必须零新任务、零有效测量读数
        let defaults2 = try makeIsolatedDefaults()
        let history2 = try HistoryStore(path: ":memory:")
        final class CallCounter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func inc() { lock.withLock { count += 1 } }
            func get() -> Int { lock.withLock { count } }
        }
        let counter = CallCounter()
        let fencedProber = NetworkProber(
            proxySettingsReader: { [:] },
            executor: { _ in
                counter.inc()
                return 25.0
            }
        )
        let monitor2 = Monitor(defaults: defaults2, prober: fencedProber, gatewayProber: .stub, history: history2)
        monitor2.refresh()
        monitor2.stop()
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(counter.get(), 0, "stop() must fence in-flight prepareTick so zero probe tasks spawn")
        XCTAssertTrue(monitor2.readings.allSatisfy { $0.measurement == nil }, "stop() must prevent any late reading mutation")
        XCTAssertFalse(monitor2.busy)
    }

    @MainActor
    func testSystemAutoMidProbeProtocolSwitchAndPartialPendingVerdict() async throws {
        // ① 复审 #2 + R3 #1 + R3 #3：
        //    a) 单次 refresh() 在途 .systemAuto HTTP(900ms) -> SOCKS(30ms) 热切时：
        //       旧 HTTP 900ms 被拒收并仅将该代理站重置为 nil 占位，未受影响的两路 .direct 站点探测次数 0 额外增加（即使大陆首拍偶发单败也保持 healthy 绝不被连探两次误判断网）；
        //    b) 下一拍正常探测 SOCKS 首拍 30ms 落库后，沿用同一个已落库的 Monitor 与 HistoryStore 在 15s 窗口内改系统代理端口（7890 -> 7891, 42ms），
        //       验证 onUpdate 经过 measurement == nil 过渡且新端口首拍立刻落盘第 2 条记录；
        //    c) 连续 60 次交替抖动 HTTP/SOCKS 的 proxySettingsReader 在单次 refresh() 下每站最多 1 次探测、有界结束零失控重试。
        let defaults1 = try makeIsolatedDefaults()
        defaults1.set(ProxyChoice.systemAuto.rawValue, forKey: "proxyMode")
        let history1 = try HistoryStore(path: ":memory:")

        final class LiveProxyState: @unchecked Sendable {
            let lock = NSLock()
            var mode: String = "http-7890"
            var cnShouldFailFirst = true
            var observed900InUI = false
            var siteCalls: [String: Int] = [:]
        }
        let proxyState = LiveProxyState()
        let prober1 = NetworkProber(
            proxySettingsReader: {
                let current = proxyState.lock.withLock { proxyState.mode }
                switch current {
                case "socks-7890":
                    return ["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7890]
                case "http-7891":
                    return ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7891]
                default:
                    return ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890]
                }
            },
            executor: { plan in
                let failCN = proxyState.lock.withLock { () -> Bool in
                    proxyState.siteCalls[plan.site.id, default: 0] += 1
                    if plan.site.id == "cn-direct" && proxyState.cnShouldFailFirst {
                        proxyState.cnShouldFailFirst = false
                        return true
                    }
                    return false
                }
                if plan.site.routePolicy == .direct {
                    return failCN ? nil : 18.0
                }
                switch plan.proxyConfiguration {
                case .httpProxy(_, let port) where port == 7890:
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    return 900.0
                case .socksProxy:
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    return 30.0
                case .httpProxy(_, let port) where port == 7891:
                    try? await Task.sleep(nanoseconds: 90_000_000)
                    return 42.0
                default:
                    return nil
                }
            }
        )

        let monitor1 = Monitor(defaults: defaults1, prober: prober1, gatewayProber: .stub, history: history1)
        defer { monitor1.stop() }
        var sawNilProxyTransitionOnPortChange = false
        var trackingPortChangeTransition = false
        monitor1.onUpdate = { [weak monitor1] in
            if let avg = monitor1?.reading(for: "proxy-exit")?.measurement?.avgLatencyMs, avg > 500 {
                proxyState.lock.withLock { proxyState.observed900InUI = true }
            }
            if trackingPortChangeTransition, monitor1?.reading(for: "proxy-exit")?.measurement == nil {
                sawNilProxyTransitionOnPortChange = true
            }
        }

        // 第 1 拍单次 refresh()：60ms 时 HTTP -> SOCKS 热切，等待 260ms 让旧 HTTP(180ms) 返回被拒收
        monitor1.refresh()
        try await Task.sleep(nanoseconds: 60_000_000)
        proxyState.lock.withLock { proxyState.mode = "socks-7890" }
        try await Task.sleep(nanoseconds: 240_000_000)

        let callsAfterFirstRefresh = proxyState.lock.withLock { proxyState.siteCalls }
        XCTAssertEqual(callsAfterFirstRefresh["cn-direct"], 1, "Mid-probe proxy switch must NOT trigger extra direct probes in same tick")
        XCTAssertEqual(callsAfterFirstRefresh["global-direct"], 1, "Mid-probe proxy switch must NOT trigger extra direct probes in same tick")
        XCTAssertEqual(callsAfterFirstRefresh["proxy-exit"], 1)
        XCTAssertFalse(proxyState.lock.withLock { proxyState.observed900InUI }, "Stale HTTP 900ms must never publish")
        XCTAssertNil(monitor1.reading(for: "proxy-exit")?.measurement, "Stale site must reset to pending placeholder")
        XCTAssertEqual(NetworkVerdict(monitor1.readings).severity, .healthy, "Single transient cn-direct failure must not be double-probed into false Critical")
        let preSecondTickBuckets = try await history1.buckets(slot: 2, window: .hour, now: Date().addingTimeInterval(5))
        XCTAssertTrue(preSecondTickBuckets.isEmpty, "Stale HTTP 900ms must never write to SQLite")

        // 第 2 拍正常推进：SOCKS 30ms 发布并首次落库
        monitor1.refresh()
        try await Task.sleep(nanoseconds: 120_000_000)
        let socksReading = try XCTUnwrap(monitor1.reading(for: "proxy-exit"))
        XCTAssertEqual(socksReading.measurement?.avgLatencyMs ?? -1, 30.0, accuracy: 0.1)
        XCTAssertEqual(socksReading.severity, .healthy)

        let slot2AfterSocks = try await history1.buckets(slot: 2, window: .hour, now: Date().addingTimeInterval(5))
        XCTAssertEqual(slot2AfterSocks.reduce(0) { $0 + $1.samples }, 1)
        XCTAssertEqual(slot2AfterSocks.compactMap(\.maximum).max() ?? -1, 30.0, accuracy: 0.1)

        // 同一已落库 Monitor + HistoryStore 在 15s 冷却窗内（<1s）切系统代理端口至 7891 (42ms)：
        // 验证 onUpdate 先经过 measurement == nil 占位过渡，且新端口首拍立刻落盘第 2 条记录
        trackingPortChangeTransition = true
        proxyState.lock.withLock { proxyState.mode = "http-7891" }
        monitor1.refresh()
        try await Task.sleep(nanoseconds: 200_000_000)
        trackingPortChangeTransition = false

        XCTAssertTrue(sawNilProxyTransitionOnPortChange, "onUpdate must observe proxy-exit reset to nil placeholder upon context change")
        XCTAssertEqual(monitor1.reading(for: "proxy-exit")?.measurement?.avgLatencyMs ?? -1, 42.0, accuracy: 0.1)
        let slot2AfterPortChange = try await history1.buckets(slot: 2, window: .hour, now: Date().addingTimeInterval(5))
        XCTAssertEqual(slot2AfterPortChange.reduce(0) { $0 + $1.samples }, 2, "Resetting initial-record flag on context change must record new port immediately within 15s window")
        XCTAssertEqual(slot2AfterPortChange.compactMap(\.maximum).max() ?? -1, 42.0, accuracy: 0.1)

        // c) 连续 60 次交替抖动 HTTP/SOCKS 的 proxySettingsReader 在单次 refresh() 下有界结束（每站最多 1 次探测）
        final class FlappingProxyMock: @unchecked Sendable {
            let lock = NSLock()
            var readerCalls = 0
            var probeCalls: [String: Int] = [:]
        }
        let flap = FlappingProxyMock()
        let flapDefaults = try makeIsolatedDefaults()
        flapDefaults.set(ProxyChoice.systemAuto.rawValue, forKey: "proxyMode")
        let flapProber = NetworkProber(
            proxySettingsReader: {
                let idx = flap.lock.withLock { () -> Int in
                    flap.readerCalls += 1
                    return flap.readerCalls
                }
                if idx <= 60 && idx.isMultiple(of: 2) {
                    return ["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7890]
                }
                return ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890]
            },
            executor: { plan in
                flap.lock.withLock { flap.probeCalls[plan.site.id, default: 0] += 1 }
                try? await Task.sleep(nanoseconds: 1_000_000)
                return 25.0
            }
        )
        let flapMonitor = Monitor(defaults: flapDefaults, prober: flapProber, gatewayProber: .stub, history: try HistoryStore(path: ":memory:"))
        defer { flapMonitor.stop() }
        flapMonitor.refresh()
        try await Task.sleep(nanoseconds: 250_000_000)
        let flapCounts = flap.lock.withLock { flap.probeCalls }
        for site in ProbeSite.defaultSites {
            XCTAssertEqual(flapCounts[site.id], 1, "Single refresh() under flapping proxySettingsReader must run at most 1 probe for \(site.id)")
        }
        XCTAssertFalse(flapMonitor.busy)

        // ② 复审 #3：冷启动代理连败两拍、两路直连各需 2.8s 尚未返回时，第 2 拍代理断开必须判 Warning「代理断」而非 Critical「断网」
        let defaults2 = try makeIsolatedDefaults()
        let history2 = try HistoryStore(path: ":memory:")
        let slowDirectProber = NetworkProber(
            proxySettingsReader: { [:] },
            executor: { plan in
                if plan.site.id == "proxy-exit" {
                    return nil
                }
                try? await Task.sleep(nanoseconds: 2_800_000_000)
                return plan.site.id == "cn-direct" ? 20.0 : 180.0
            }
        )
        let monitor2 = Monitor(defaults: defaults2, prober: slowDirectProber, gatewayProber: .stub, history: history2)
        monitor2.start()
        defer { monitor2.stop() }

        // 2.25s 时：proxy-exit 已完成第 1 拍 (0s) 与第 2 拍 (2.0s) 连败进入 .critical，而两路直连首拍 (2.8s) 仍在途待测
        try await Task.sleep(nanoseconds: 2_250_000_000)
        XCTAssertEqual(monitor2.readings.map(\.site.id), ProbeSite.defaultSites.map(\.id))
        XCTAssertNil(monitor2.reading(for: "cn-direct")?.measurement)
        XCTAssertNil(monitor2.reading(for: "global-direct")?.measurement)
        XCTAssertEqual(monitor2.reading(for: "proxy-exit")?.severity, .critical)

        let partialVerdict = NetworkVerdict(monitor2.readings)
        XCTAssertEqual(partialVerdict.severity, .warning, "Pending direct sites must NOT be treated as down or omitted")
        XCTAssertEqual(partialVerdict.alert, "Google断")
        XCTAssertEqual(partialVerdict.culpritSiteID, "proxy-exit")
    }

    func testProxyProtocolSwitchBootstrapPendingAndNetworkCulpritUnderSystemAlert() async {
        // R6：相同 host:port 在 HTTP 与 SOCKS 系统代理之间切换时，SiteContextKey 必须区分协议并重置旧失败窗口
        final class ProxySwitchMock: @unchecked Sendable {
            let lock = NSLock()
            var socks = false
            var rtt: Double? = nil
        }
        let state = ProxySwitchMock()
        let prober = NetworkProber(
            proxySettingsReader: {
                let useSocks = state.lock.withLock { state.socks }
                if useSocks {
                    return ["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": 7890]
                }
                return ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 7890]
            },
            executor: { _ in state.lock.withLock { state.rtt } }
        )
        let proxySite = ProbeSite.defaultSites[2]
        _ = await runSingleProberTick(prober, sites: [proxySite], proxy: .systemAuto)
        let httpDown = await runSingleProberTick(prober, sites: [proxySite], proxy: .systemAuto)
        XCTAssertEqual(httpDown.first?.severity, .critical)
        XCTAssertEqual(httpDown.first?.measurement?.loss, 100)

        // 切换同端口 127.0.0.1:7890 为 SOCKS 且恢复连通 -> 必须视为全新代理上下文，loss 归零且立即 healthy
        state.lock.withLock {
            state.socks = true
            state.rtt = 85.0
        }
        let afterSocksSwitch = await runSingleProberTick(prober, sites: [proxySite], proxy: .systemAuto)
        XCTAssertEqual(afterSocksSwitch.first?.measurement?.loss, 0)
        XCTAssertEqual(afterSocksSwitch.first?.severity, .healthy)

        // R7：冷启动/唤醒首拍全部失败（单拍防抖仍为 .healthy 但无任何非空 avgLatencyMs）保持 pending「探测中」
        let sites = ProbeSite.defaultSites
        let coldFirstTickFailed = sites.map {
            SiteReading(
                site: $0,
                target: $0.url,
                measurement: Measurement(avg: nil, max: nil, jitter: nil, loss: 100, disconnected: false, severity: .healthy)
            )
        }
        XCTAssertTrue(NetworkVerdict.isPendingBootstrap(coldFirstTickFailed, system: nil))
        XCTAssertFalse(NetworkVerdict.isPendingBootstrap(coldFirstTickFailed, system: .cpuSustained(95)))

        let secondTickCritical = sites.map {
            SiteReading(site: $0, target: $0.url, measurement: Measurement())
        }
        XCTAssertFalse(NetworkVerdict.isPendingBootstrap(secondTickCritical, system: nil))

        var oneSiteMeasured = coldFirstTickFailed
        oneSiteMeasured[0] = SiteReading(
            site: sites[0],
            target: sites[0].url,
            measurement: Measurement(avg: 22, loss: 0, disconnected: false, severity: .healthy)
        )
        XCTAssertFalse(NetworkVerdict.isPendingBootstrap(oneSiteMeasured, system: nil))

        // R8：存在 CPU / 内存系统告警时，读取 NetworkVerdict(readings, system: nil).culpritSiteID 仍精准定位故障网络站点
        let mixedReadings = [
            SiteReading(site: sites[0], target: sites[0].url, measurement: Measurement(avg: 18, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[1], target: sites[1].url, measurement: Measurement(avg: 190, loss: 0, disconnected: false, severity: .healthy)),
            SiteReading(site: sites[2], target: sites[2].url, measurement: Measurement(avg: 540, loss: 13.3, disconnected: false, severity: .warning))
        ]
        XCTAssertEqual(NetworkVerdict(mixedReadings, system: .cpuSustained(96)).alert, "CPU")
        XCTAssertNil(NetworkVerdict(mixedReadings, system: .cpuSustained(96)).culpritSiteID)
        XCTAssertEqual(NetworkVerdict(mixedReadings, system: nil).culpritSiteID, "proxy-exit")
    }

    func testLiveSystemProxyDefaultSitesWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["NANOPARROT_RUN_LIVE_PROXY_CHECK"] == "1" else {
            return
        }
        let gateway = await GatewayProber().probe()
        XCTAssertNotNil(gateway?.reading.address, "Expected a default IPv4 route")
        print("[LIVE-GATEWAY] status=\(gateway?.reading.status.text ?? "nil")")

        let systemProxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        XCTAssertNotNil(Endpoint.discover(systemProxies), "Expected active host system proxy for live verification")

        for site in ProbeSite.defaultSites {
            let plan = NetworkProber.buildProbePlan(for: site, proxyMode: .systemAuto, systemProxies: systemProxies)
            let report = await NetworkProber.executeHTTPProbeDetailed(plan)
            let rtt = try XCTUnwrap(report.rttMs, "Live probe failed for \(site.id) (\(plan.targetDescription))")
            if site.routePolicy == .direct {
                XCTAssertFalse(report.isProxyConnection, "\(site.id) must bypass system proxy")
            } else {
                XCTAssertTrue(report.isProxyConnection, "\(site.id) must traverse system proxy")
            }
            XCTAssertLessThan(rtt, site.latencyLimitMs, "\(site.id) calibrated 1-RTT \(rtt)ms exceeded \(site.latencyLimitMs)ms")
            print(String(
                format: "[LIVE-SITES] id=%@ name=%@ policy=%@ isProxyConnection=%@ status=%d calibrated_rtt_ms=%.2f limit_ms=%.0f",
                site.id,
                site.name,
                site.routePolicy.rawValue,
                report.isProxyConnection ? "true" : "false",
                report.statusCode ?? -1,
                rtt,
                site.latencyLimitMs
            ))
        }
    }
}
