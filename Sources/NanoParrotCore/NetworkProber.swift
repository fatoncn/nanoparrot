import Foundation
import SystemConfiguration
import Darwin

public enum ProxyMode: Sendable {
    case systemAuto, manual(String, Int), disabled
}

struct Endpoint: Equatable, Sendable {
    let host: String
    let port: Int
    var socks = false

    static func discover(_ settings: [String: Any]) -> Endpoint? {
        for key in ["HTTPS", "HTTP", "SOCKS"] {
            guard (settings[key + "Enable"] as? NSNumber)?.boolValue == true,
                  let host = settings[key + "Proxy"] as? String, !host.isEmpty,
                  let port = settings[key + "Port"] as? Int, (1...65535).contains(port) else { continue }
            return Endpoint(host: host, port: port, socks: key == "SOCKS")
        }
        return nil
    }

    var dictionary: [AnyHashable: Any] {
        if socks { return ["SOCKSEnable": 1, "SOCKSProxy": host, "SOCKSPort": port] }
        return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
    }
}

struct SampleWindow {
    let capacity: Int
    private var samples: [Double?] = []

    init(capacity: Int = 20) {
        self.capacity = max(1, capacity)
    }

    var isEmpty: Bool { samples.isEmpty }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    mutating func append(_ attempts: [Double?]) -> Measurement {
        guard !attempts.isEmpty else { return current }
        samples.append(contentsOf: attempts)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
        return current
    }

    private var current: Measurement {
        guard !samples.isEmpty else { return Measurement() }
        let failed = samples.filter { $0 == nil }.count
        let loss = 100 * Double(failed) / Double(samples.count)
        let trailingFailures = samples.reversed().prefix(while: { $0 == nil }).count
        let recentValid = Array(samples.compactMap { $0 }.suffix(5))
        guard !recentValid.isEmpty else {
            return Measurement(loss: loss, disconnected: true)
        }
        let avg = recentValid.reduce(0, +) / Double(recentValid.count)
        let variance = recentValid.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(recentValid.count)
        return Measurement(
            avg: avg,
            jitter: sqrt(variance),
            loss: loss,
            disconnected: loss == 100 || trailingFailures >= 3
        )
    }
}

struct IntervalBuffer {
    private var samples: [Double?] = []

    var isEmpty: Bool { samples.isEmpty }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    mutating func append(_ attempts: [Double?]) {
        samples.append(contentsOf: attempts)
    }

    mutating func drain() -> Measurement? {
        guard !samples.isEmpty else { return nil }
        defer { samples.removeAll(keepingCapacity: true) }
        let failed = samples.filter { $0 == nil }.count
        let loss = 100 * Double(failed) / Double(samples.count)
        let valid = samples.compactMap { $0 }
        guard !valid.isEmpty else {
            return Measurement(loss: loss, disconnected: true)
        }
        let avg = valid.reduce(0, +) / Double(valid.count)
        let variance = valid.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(valid.count)
        return Measurement(avg: avg, jitter: sqrt(variance), loss: loss, disconnected: loss == 100)
    }
}

struct ProxyTransactionTiming: Sendable, Equatable {
    let requestStart: Date?
    let responseStart: Date?
    let responseEnd: Date?
}

private final class ProxyMetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var timings: [ProxyTransactionTiming] = []

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let collected = metrics.transactionMetrics
            .filter { $0.resourceFetchType != .localCache }
            .map {
                ProxyTransactionTiming(
                    requestStart: $0.requestStartDate,
                    responseStart: $0.responseStartDate,
                    responseEnd: $0.responseEndDate
                )
            }
        lock.lock()
        timings = collected
        lock.unlock()
    }

    func rttMs(fallback: Double) -> Double {
        lock.lock()
        let snapshot = timings
        lock.unlock()
        return NetworkProber.transactionRTTMs(snapshot, fallback: fallback)
    }
}

public actor NetworkProber {
    public static let defaultHost = "223.5.5.5"
    public static let defaultURL = "https://www.gstatic.com/generate_204"
    private let clock: @Sendable () -> Date
    private let fetchRoute: @Sendable () async -> String
    private let pingOne: @Sendable (String) async -> Double?
    private var gateway: String?
    private var lastRoute: Date?
    private var lastProbeAt: Date?
    private var lastGateway: String?
    private var lastDirect: String?
    private var lastEndpoint: Endpoint?
    private var lastURL: String?
    private var proxySession: URLSession?
    private var sessionEndpoint: Endpoint?
    private var sessionTarget: URL?
    private var gatewayWindow = SampleWindow()
    private var directWindow = SampleWindow()
    private var proxyWindow = SampleWindow()
    private var gatewayInterval = IntervalBuffer()
    private var directInterval = IntervalBuffer()
    private var proxyInterval = IntervalBuffer()
    private var latestReadings: Samples = [:]

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        clock = now
        fetchRoute = { await Self.command("/sbin/route", ["-n", "get", "default"]) }
        pingOne = { await Self.singlePing($0) }
    }

    init(
        now: @escaping @Sendable () -> Date,
        fetchRoute: @escaping @Sendable () async -> String,
        pingOne: @escaping @Sendable (String) async -> Double? = { await NetworkProber.singlePing($0) }
    ) {
        clock = now
        self.fetchRoute = fetchRoute
        self.pingOne = pingOne
    }

    deinit {
        proxySession?.finishTasksAndInvalidate()
    }

    public static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 253 && !host.hasPrefix("-") &&
            host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }
    }

    public static func validSettings(direct: String, manual: Bool, host: String = "", port: String = "") -> Bool {
        let cleanDirect = direct.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return validHost(cleanDirect) &&
            (!manual || (validHost(cleanHost) && (1...65535).contains(Int(cleanPort) ?? 0)))
    }

    public static func isProbeInterruptedBySleep(
        generation: Int, currentGeneration: Int, wake: Bool, startedAt: Date, now: Date
    ) -> Bool {
        generation != currentGeneration || (!wake && (now.timeIntervalSince(startedAt) > 20 || now < startedAt))
    }

    public static func shouldRecordHistory(
        manual: Bool, wake: Bool, hasRecordedInitial: Bool, now: Date, lastRecordAt: Date
    ) -> Bool {
        manual || wake || !hasRecordedInitial || now.timeIntervalSince(lastRecordAt) >= 14.5 || now < lastRecordAt
    }

    public func discardPendingInterval() {
        gatewayInterval.reset()
        directInterval.reset()
        proxyInterval.reset()
    }

    func resolveGateway(refresh: Bool = false) async -> String? {
        let current = clock()
        let expired = lastRoute.map { current.timeIntervalSince($0) >= 60 || current < $0 } ?? true
        if refresh || gateway == nil || expired {
            let route = await fetchRoute()
            gateway = Self.parseRoute(route)
            lastRoute = current
        }
        return gateway
    }

    public func probe(direct: String, proxy: ProxyMode, url: String, refresh: Bool = false, wake: Bool = false) async -> Samples {
        let startedAt = clock()
        let staleGap = lastProbeAt.map { startedAt.timeIntervalSince($0) > 30 || startedAt < $0 } ?? false
        if wake || staleGap {
            gatewayWindow.reset()
            directWindow.reset()
            proxyWindow.reset()
            gatewayInterval.reset()
            directInterval.reset()
            proxyInterval.reset()
            invalidateProxySession()
        }
        let forceRefresh = refresh || wake || staleGap
        let local = await resolveGateway(refresh: forceRefresh)
        let validLocal = (local != nil && Self.validHost(local!)) ? local : nil
        if validLocal != lastGateway {
            gatewayWindow.reset()
            gatewayInterval.reset()
            lastGateway = validLocal
        }
        let cleanDirect = direct.trimmingCharacters(in: .whitespacesAndNewlines)
        let validDirect = Self.validHost(cleanDirect) ? cleanDirect : nil
        if validDirect != lastDirect {
            directWindow.reset()
            directInterval.reset()
            lastDirect = validDirect
        }
        let gatewayCount = (forceRefresh || gatewayWindow.isEmpty) ? 3 : 1
        let directCount = (forceRefresh || directWindow.isEmpty) ? 3 : 1
        let runner = pingOne

        async let icmp = Self.probeICMPStaggered(
            gateway: validLocal, gatewayCount: gatewayCount,
            direct: validDirect, directCount: directCount,
            pingOne: runner
        )
        let exit = await probeProxy(proxy, url: url, refresh: forceRefresh)
        let (lanAttempts, ispAttempts) = await icmp

        let lan: Reading
        if let validLocal, let lanAttempts {
            gatewayInterval.append(lanAttempts)
            lan = .active(validLocal, gatewayWindow.append(lanAttempts))
        } else {
            gatewayInterval.reset()
            lan = .active("无有效路由或目标", Measurement())
        }
        let isp: Reading
        if let validDirect, let ispAttempts {
            directInterval.append(ispAttempts)
            isp = .active(validDirect, directWindow.append(ispAttempts))
        } else {
            directInterval.reset()
            isp = .active("无有效路由或目标", Measurement())
        }
        let result: Samples = [.gateway: lan, .direct: isp, .proxy: exit]
        latestReadings = result
        lastProbeAt = clock()
        return result
    }

    public func drainIntervalReadings() -> Samples {
        var snapshot: Samples = [:]
        for layer in Layer.allCases {
            guard let reading = latestReadings[layer] else { continue }
            switch reading {
            case .notConfigured, .disabled:
                snapshot[layer] = reading
            case .active(let target, let fallback):
                let drained: Measurement? = switch layer {
                case .gateway: gatewayInterval.drain()
                case .direct: directInterval.drain()
                case .proxy: proxyInterval.drain()
                }
                snapshot[layer] = .active(target, drained ?? fallback)
            }
        }
        return snapshot
    }

    static func parseRoute(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "gateway:" else { continue }
            let address = String(fields[1])
            var ip = in_addr()
            if inet_pton(AF_INET, address, &ip) == 1 { return address }
        }
        return nil
    }

    private static func singlePing(_ host: String) async -> Double? {
        let output = await command("/sbin/ping", ["-n", "-q", "-c", "1", "-W", "800", host])
        let parsed = parsePing(output)
        return parsed.disconnected ? nil : parsed.avgLatencyMs
    }

    private static func pingSamples(
        _ host: String,
        count: Int,
        pingOne: @Sendable (String) async -> Double?
    ) async -> [Double?] {
        var results: [Double?] = []
        results.reserveCapacity(count)
        for _ in 0..<count {
            results.append(await pingOne(host))
        }
        return results
    }

    private static func probeICMPStaggered(
        gateway: String?, gatewayCount: Int,
        direct: String?, directCount: Int,
        pingOne: @Sendable (String) async -> Double?
    ) async -> ([Double?]?, [Double?]?) {
        let lan: [Double?]? = if let gateway {
            await pingSamples(gateway, count: gatewayCount, pingOne: pingOne)
        } else {
            nil
        }
        let isp: [Double?]? = if let direct {
            await pingSamples(direct, count: directCount, pingOne: pingOne)
        } else {
            nil
        }
        return (lan, isp)
    }

    static func parsePing(_ output: String) -> Measurement {
        guard let range = output.range(of: "% packet loss"),
              let token = output[..<range.lowerBound].split(whereSeparator: \.isWhitespace).last,
              let loss = Double(token), (0...100).contains(loss) else { return Measurement() }
        guard loss < 100, let line = output.split(separator: "\n").first(where: { $0.contains("round-trip") }),
              let values = line.split(separator: "=").last?.split(whereSeparator: \.isWhitespace).first
        else { return Measurement(loss: loss) }
        let numbers = values.split(separator: "/").map { Double($0) }
        guard numbers.count == 4,
              let minMs = numbers[0], minMs.isFinite, minMs >= 0,
              let avgMs = numbers[1], avgMs.isFinite, avgMs >= 0,
              let maxMs = numbers[2], maxMs.isFinite, maxMs >= 0 else {
            return Measurement(loss: loss)
        }
        let rawJitter = numbers[3] ?? 0
        let jitterMs = (rawJitter.isFinite && rawJitter >= 0) ? rawJitter : 0
        return Measurement(avg: avgMs, jitter: jitterMs, loss: loss)
    }

    // Both commands have small bounded output. Keep all process waits off the cooperative pool.
    private static func command(_ path: String, _ arguments: [String]) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let task = Process()
                let pipe = Pipe()
                task.executableURL = URL(fileURLWithPath: path)
                task.arguments = arguments
                task.environment = ["LC_ALL": "C"]
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice
                let ended = DispatchSemaphore(value: 0)
                task.terminationHandler = { _ in ended.signal() }
                do {
                    try task.run()
                    if ended.wait(timeout: .now() + 6) == .timedOut, task.isRunning {
                        NSLog("module=NanoParrot component=probe operation=%@ status=timeout", path)
                        kill(task.processIdentifier, SIGKILL)
                    }
                    task.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                } catch {
                    NSLog("module=NanoParrot component=probe operation=%@ status=launch_failed", path)
                    continuation.resume(returning: "")
                }
            }
        }
    }

    static func transactionRTTMs(_ transactions: [ProxyTransactionTiming], fallback: Double) -> Double {
        if let last = transactions.last,
           let start = last.requestStart,
           let end = last.responseEnd ?? last.responseStart {
            let ms = end.timeIntervalSince(start) * 1000
            if ms.isFinite { return max(0, ms) }
        }
        return fallback.isFinite ? max(0, fallback) : 0
    }

    private func invalidateProxySession() {
        proxySession?.finishTasksAndInvalidate()
        proxySession = nil
        sessionEndpoint = nil
        sessionTarget = nil
    }

    private func session(for endpoint: Endpoint, target: URL) -> URLSession {
        if let existing = proxySession, sessionEndpoint == endpoint, sessionTarget == target {
            return existing
        }
        invalidateProxySession()
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = endpoint.dictionary
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 2.2
        config.timeoutIntervalForResource = 2.5
        config.urlCredentialStorage = nil
        let created = URLSession(configuration: config)
        proxySession = created
        sessionEndpoint = endpoint
        sessionTarget = target
        return created
    }

    private func probeProxy(_ mode: ProxyMode, url: String, refresh: Bool) async -> Reading {
        let endpoint: Endpoint?
        switch mode {
        case .disabled:
            invalidateProxySession()
            proxyWindow.reset()
            proxyInterval.reset()
            lastEndpoint = nil
            return .disabled
        case .manual(let host, let port):
            guard Self.validHost(host), (1...65535).contains(port) else {
                invalidateProxySession()
                proxyWindow.reset()
                proxyInterval.reset()
                lastEndpoint = nil
                return .active("配置无效", Measurement())
            }
            endpoint = Endpoint(host: host, port: port)
        case .systemAuto:
            endpoint = Endpoint.discover(SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:])
        }
        if endpoint != lastEndpoint || url != lastURL {
            proxyWindow.reset()
            proxyInterval.reset()
        }
        lastEndpoint = endpoint
        lastURL = url
        guard let endpoint else {
            invalidateProxySession()
            proxyWindow.reset()
            proxyInterval.reset()
            return .notConfigured
        }
        let label = "\(endpoint.host):\(endpoint.port)"
        guard let target = URL(string: url), target.scheme == "https", target.host != nil,
              target.user == nil, target.password == nil else {
            invalidateProxySession()
            proxyWindow.reset()
            proxyInterval.reset()
            return .active("探测网址无效", Measurement())
        }
        let activeSession = session(for: endpoint, target: target)
        let count = (refresh || proxyWindow.isEmpty) ? 3 : 1
        var times: [Double?] = []
        times.reserveCapacity(count)
        for _ in 0..<count {
            let collector = ProxyMetricsCollector()
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let (_, response) = try await activeSession.data(from: target, delegate: collector)
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                guard let http = response as? HTTPURLResponse, http.statusCode == 204,
                      http.url == target else {
                    times.append(nil)
                    continue
                }
                times.append(collector.rttMs(fallback: elapsed))
            } catch {
                times.append(nil)
            }
        }
        proxyInterval.append(times)
        return .active(label, proxyWindow.append(times))
    }
}
