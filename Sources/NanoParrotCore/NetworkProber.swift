import Foundation
import SystemConfiguration

public enum ProxyMode: Sendable, Equatable {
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
        if socks {
            return ["SOCKSEnable": 1, "SOCKSProxy": host, "SOCKSPort": port,
                    "HTTPEnable": 0, "HTTPSEnable": 0, "ProxyAutoConfigEnable": 0]
        }
        return ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port,
                "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0]
    }
}

public struct SiteHealthTracker: Sendable, Equatable {
    private struct Entry: Sendable, Equatable {
        var rtt: Double?
        var resolvedOutageFailure: Bool
    }

    public let capacity: Int
    public var latencyLimitMs: Double
    private var entries: [Entry] = []
    private var state: Severity = .healthy
    private var latchedLossWarning = false
    private var latchedLatencyWarning = false

    public init(capacity: Int = 30, latencyLimitMs: Double = 500.0) {
        self.capacity = max(1, capacity)
        self.latencyLimitMs = latencyLimitMs
    }

    public var samples: [Double?] { entries.map(\.rtt) }
    public var isEmpty: Bool { entries.isEmpty }

    public mutating func reset() {
        entries.removeAll(keepingCapacity: true)
        state = .healthy
        latchedLossWarning = false
        latchedLatencyWarning = false
    }

    public mutating func append(_ attempts: [Double?]) -> Measurement {
        for attempt in attempts {
            step(attempt)
        }
        return current
    }

    private mutating func step(_ attempt: Double?) {
        entries.append(Entry(rtt: attempt, resolvedOutageFailure: false))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }

        let total = entries.count
        let valid = entries.compactMap(\.rtt)
        let successes = valid.count
        let allFailures = total - successes
        let trailingFailures = entries.reversed().prefix(while: { $0.rtt == nil }).count

        var trailingSuccessValues: [Double] = []
        for item in entries.reversed() {
            guard let value = item.rtt else { break }
            trailingSuccessValues.append(value)
        }
        let trailingSuccesses = trailingSuccessValues.count
        let trailingHealthyForLoss = trailingSuccessValues.prefix(while: { $0 < latencyLimitMs }).count
        let trailingHealthyForLatency = trailingSuccessValues.prefix(while: { $0 < latencyLimitMs * 0.9 }).count

        let enterCritical = trailingFailures >= 3 || (total >= 2 && successes == 0 && allFailures >= 2)
        if enterCritical {
            latchedLossWarning = true
            state = .critical
            return
        }
        if state == .critical && trailingSuccesses < 2 {
            state = .critical
            return
        }

        // 连续断流经 >= 3 次健康探测恢复后，将该段旧断流核销，不再被后续单次高延迟重新激活为随机丢包告警。
        let prefixEnd = total - trailingSuccesses
        let outageRun = entries[..<prefixEnd].reversed()
            .prefix(while: { $0.rtt == nil && !$0.resolvedOutageFailure }).count
        let wasOutage = outageRun >= 3 || (prefixEnd == outageRun && outageRun >= 2)
        if wasOutage && trailingHealthyForLoss >= 3 {
            for idx in (prefixEnd - outageRun)..<prefixEnd {
                entries[idx].resolvedOutageFailure = true
            }
            let remainingUnresolved = entries.filter { $0.rtt == nil && !$0.resolvedOutageFailure }.count
            let remainingUnresolvedLoss = 100.0 * Double(remainingUnresolved) / Double(total)
            if remainingUnresolved < 2 || remainingUnresolvedLoss < 6.5 {
                latchedLossWarning = false
            }
        }

        if latchedLatencyWarning && trailingHealthyForLatency >= 3 {
            latchedLatencyWarning = false
        }

        let recent5 = Array(valid.suffix(5))
        let avg5 = recent5.isEmpty ? 0.0 : recent5.reduce(0, +) / Double(recent5.count)
        let highLatencyTriggered = (attempt ?? 0) > latencyLimitMs
            && recent5.count >= 2
            && avg5 > latencyLimitMs
            && recent5.filter({ $0 > latencyLimitMs }).count >= 2

        let spikeThreshold = latencyLimitMs * 1.5
        let severeSpikeTriggered = (attempt ?? 0) >= spikeThreshold
            && entries.suffix(10).compactMap(\.rtt).filter({ $0 >= spikeThreshold }).count >= 2

        if highLatencyTriggered || severeSpikeTriggered {
            latchedLatencyWarning = true
        }

        if latchedLossWarning && trailingHealthyForLoss >= 10 {
            latchedLossWarning = false
        }

        let unresolvedFailures = entries.filter { $0.rtt == nil && !$0.resolvedOutageFailure }.count
        let unresolvedLoss = 100.0 * Double(unresolvedFailures) / Double(total)
        if attempt == nil && unresolvedFailures >= 2 && unresolvedLoss >= 6.5 {
            latchedLossWarning = true
        }

        state = (latchedLossWarning || latchedLatencyWarning) ? .warning : .healthy
    }

    public var current: Measurement {
        guard !entries.isEmpty else { return Measurement() }
        let failed = entries.filter { $0.rtt == nil }.count
        let loss = 100.0 * Double(failed) / Double(entries.count)
        let recentValid = Array(entries.compactMap(\.rtt).suffix(5))
        let isDown = state == .critical
        guard !recentValid.isEmpty else {
            return Measurement(avg: nil, max: nil, jitter: nil, loss: loss, disconnected: isDown, severity: state)
        }
        let avg = recentValid.reduce(0, +) / Double(recentValid.count)
        let variance = recentValid.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(recentValid.count)
        let peak = entries.suffix(10).compactMap(\.rtt).max() ?? recentValid.max()
        return Measurement(
            avg: avg,
            max: peak,
            jitter: sqrt(variance),
            loss: loss,
            disconnected: isDown,
            severity: state
        )
    }
}

struct IntervalBuffer: Sendable {
    private var samples: [Double?] = []

    var isEmpty: Bool { samples.isEmpty }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
    }

    mutating func append(_ attempts: [Double?]) {
        samples.append(contentsOf: attempts)
    }

    mutating func drain(fallbackSeverity: Severity = .healthy) -> Measurement? {
        guard !samples.isEmpty else { return nil }
        defer { samples.removeAll(keepingCapacity: true) }
        let failed = samples.filter { $0 == nil }.count
        let loss = 100.0 * Double(failed) / Double(samples.count)
        let valid = samples.compactMap { $0 }
        guard !valid.isEmpty else {
            return Measurement(avg: nil, max: nil, jitter: nil, loss: loss, disconnected: true, severity: .critical)
        }
        let avg = valid.reduce(0, +) / Double(valid.count)
        let variance = valid.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(valid.count)
        return Measurement(
            avg: avg,
            max: valid.max(),
            jitter: sqrt(variance),
            loss: loss,
            disconnected: false,
            severity: fallbackSeverity
        )
    }
}

public struct ProbeTransactionTiming: Sendable, Equatable {
    public let fetchStart: Date?
    public let requestStart: Date?
    public let responseStart: Date?
    public let responseEnd: Date?
    public let isProxyConnection: Bool

    public init(
        fetchStart: Date?,
        requestStart: Date? = nil,
        responseStart: Date?,
        responseEnd: Date?,
        isProxyConnection: Bool = false
    ) {
        self.fetchStart = fetchStart
        self.requestStart = requestStart
        self.responseStart = responseStart
        self.responseEnd = responseEnd
        self.isProxyConnection = isProxyConnection
    }
}

public enum ProbeProxyConfiguration: Sendable, Equatable {
    case direct
    case systemDefault
    case httpProxy(host: String, port: Int)
    case socksProxy(host: String, port: Int)
    case invalidManual

    public var connectionProxyDictionary: [AnyHashable: Any]? {
        switch self {
        case .direct:
            return NetworkProber.directProxyDictionary
        case .systemDefault, .invalidManual:
            return nil
        case .httpProxy(let host, let port):
            return Endpoint(host: host, port: port, socks: false).dictionary
        case .socksProxy(let host, let port):
            return Endpoint(host: host, port: port, socks: true).dictionary
        }
    }
}

public struct SiteContextKey: Sendable, Equatable {
    public let siteID: String
    public let url: String
    public let routePolicy: ProbeRoutePolicy
    public let isEnabled: Bool
    public let proxyConfiguration: ProbeProxyConfiguration

    public init(
        siteID: String,
        url: String,
        routePolicy: ProbeRoutePolicy,
        isEnabled: Bool,
        proxyConfiguration: ProbeProxyConfiguration
    ) {
        self.siteID = siteID
        self.url = url
        self.routePolicy = routePolicy
        self.isEnabled = isEnabled
        self.proxyConfiguration = proxyConfiguration
    }
}

public struct HTTPProbePlan: Sendable, Equatable {
    public let site: ProbeSite
    public let url: URL
    public let targetDescription: String
    public let proxyConfiguration: ProbeProxyConfiguration
    public let timeoutSeconds: TimeInterval
    public let invalidReason: String?
    public let preferGETRange: Bool

    public var proxyDictionary: [AnyHashable: Any]? {
        proxyConfiguration.connectionProxyDictionary
    }

    public init(
        site: ProbeSite,
        url: URL,
        targetDescription: String,
        proxyConfiguration: ProbeProxyConfiguration,
        timeoutSeconds: TimeInterval = NetworkProber.probeTimeoutSeconds,
        invalidReason: String? = nil,
        preferGETRange: Bool = false
    ) {
        self.site = site
        self.url = url
        self.targetDescription = targetDescription
        self.proxyConfiguration = proxyConfiguration
        self.timeoutSeconds = timeoutSeconds
        self.invalidReason = invalidReason
        self.preferGETRange = preferGETRange
    }
}

public struct HTTPProbeReport: Sendable, Equatable {
    public let rttMs: Double?
    public let isProxyConnection: Bool
    public let statusCode: Int?
    public let usedGETFallback: Bool

    public init(
        rttMs: Double?,
        isProxyConnection: Bool,
        statusCode: Int? = nil,
        usedGETFallback: Bool = false
    ) {
        self.rttMs = rttMs
        self.isProxyConnection = isProxyConnection
        self.statusCode = statusCode
        self.usedGETFallback = usedGETFallback
    }
}

public struct PreparedSiteProbe: Sendable, Equatable {
    public let site: ProbeSite
    public let plan: HTTPProbePlan
    public let context: SiteContextKey
    public let generation: Int
    public let epoch: Int
}

public struct PreparedProbeTick: Sendable {
    public let epoch: Int
    public let activeSiteIDs: Set<String>
    public let contexts: [String: SiteContextKey]
    public let generations: [String: Int]
    public let dispatches: [PreparedSiteProbe]
    public let didResetForWakeOrGap: Bool
}

public enum SiteCommitResult: Sendable {
    case committed(live: SiteReading, drainedForHistory: SiteReading?)
    case stale
    case interruptedBySleep
}

public typealias HTTPProbeExecutor = @Sendable (HTTPProbePlan) async -> Double?

private final class SingleAttemptDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let cancelBodyOnHeaders: Bool
    private let maxRedirects: Int
    private var redirectCount = 0
    private var rejectedRedirect = false
    private var cancelledAfterHeaders = false
    private var headerResponse: HTTPURLResponse?
    private var headerReceivedUptime: TimeInterval?
    private var timings: [ProbeTransactionTiming] = []
    private var continuation: CheckedContinuation<(URLResponse?, Error?), Never>?
    private var externallyCancelled = false

    init(cancelBodyOnHeaders: Bool, maxRedirects: Int = 2) {
        self.cancelBodyOnHeaders = cancelBodyOnHeaders
        self.maxRedirects = maxRedirects
    }

    func installContinuation(_ cont: CheckedContinuation<(URLResponse?, Error?), Never>) -> Bool {
        let alreadyCancelled = lock.withLock { () -> Bool in
            if externallyCancelled { return true }
            continuation = cont
            return false
        }
        if alreadyCancelled {
            cont.resume(returning: (nil, URLError(.cancelled)))
            return false
        }
        return true
    }

    func cancelExternally() {
        let pending = lock.withLock { () -> CheckedContinuation<(URLResponse?, Error?), Never>? in
            externallyCancelled = true
            let current = continuation
            continuation = nil
            return current
        }
        pending?.resume(returning: (nil, URLError(.cancelled)))
    }

    func resumeIfPending(response: URLResponse?, error: Error?) {
        let pending = lock.withLock { () -> CheckedContinuation<(URLResponse?, Error?), Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        pending?.resume(returning: (response, error))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let sourceScheme = (response.url ?? task.currentRequest?.url)?.scheme?.lowercased()
        guard let nextURL = request.url,
              let nextScheme = nextURL.scheme?.lowercased(),
              (nextScheme == "http" || nextScheme == "https"),
              nextURL.host != nil,
              nextURL.user == nil,
              nextURL.password == nil else {
            lock.withLock { rejectedRedirect = true }
            completionHandler(nil)
            return
        }
        if sourceScheme == "https" && nextScheme == "http" {
            lock.withLock { rejectedRedirect = true }
            completionHandler(nil)
            return
        }
        let allowed = lock.withLock { () -> Bool in
            guard redirectCount < maxRedirects else {
                rejectedRedirect = true
                return false
            }
            redirectCount += 1
            return true
        }
        guard allowed else {
            completionHandler(nil)
            return
        }
        var forwarded = request
        forwarded.cachePolicy = .reloadIgnoringLocalCacheData
        forwarded.httpMethod = task.originalRequest?.httpMethod ?? request.httpMethod
        forwarded.setValue("close", forHTTPHeaderField: "Connection")
        forwarded.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let range = task.originalRequest?.value(forHTTPHeaderField: "Range") {
            forwarded.setValue(range, forHTTPHeaderField: "Range")
        }
        completionHandler(forwarded)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldCancel = cancelBodyOnHeaders
        lock.withLock {
            headerResponse = response as? HTTPURLResponse
            headerReceivedUptime = now
            if shouldCancel {
                cancelledAfterHeaders = true
            }
        }
        completionHandler(shouldCancel ? .cancel : .allow)
        if shouldCancel {
            dataTask.cancel()
            resumeIfPending(response: response, error: URLError(.cancelled))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let collected = metrics.transactionMetrics
            .filter { $0.resourceFetchType != .localCache }
            .map {
                ProbeTransactionTiming(
                    fetchStart: $0.fetchStartDate,
                    requestStart: $0.requestStartDate,
                    responseStart: $0.responseStartDate,
                    responseEnd: $0.responseEndDate,
                    isProxyConnection: $0.isProxyConnection
                )
            }
        lock.withLock {
            timings = collected
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        resumeIfPending(response: task.response, error: error)
    }

    func snapshot() -> (
        redirectCount: Int,
        rejectedRedirect: Bool,
        cancelledAfterHeaders: Bool,
        headerResponse: HTTPURLResponse?,
        headerReceivedUptime: TimeInterval?,
        timings: [ProbeTransactionTiming]
    ) {
        lock.withLock {
            (redirectCount, rejectedRedirect, cancelledAfterHeaders, headerResponse, headerReceivedUptime, timings)
        }
    }
}

public actor NetworkProber {
    public static let probeIntervalSeconds: TimeInterval = 2.0
    public static let probeTimeoutSeconds: TimeInterval = 3.0
    /// 空字典 `[:]` 让 macOS `CFNetwork` 显式绕过 `scutil --proxy` 系统代理直连。
    public static let directProxyDictionary: [AnyHashable: Any] = [:]

    private let clock: @Sendable () -> Date
    private let proxySettingsReader: @Sendable () -> [String: Any]
    private let detailedExecutor: @Sendable (HTTPProbePlan) async -> HTTPProbeReport
    private var epoch = 0
    private var lastProbeAt: Date?
    private var trackers: [String: SiteHealthTracker] = [:]
    private var intervals: [String: IntervalBuffer] = [:]
    private var contexts: [String: SiteContextKey] = [:]
    private var siteGenerations: [String: Int] = [:]
    private var getFallbackSites: Set<String> = []
    private var latestReadings: [SiteReading] = []

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        proxySettingsReader: @escaping @Sendable () -> [String: Any] = {
            SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        }
    ) {
        self.clock = now
        self.proxySettingsReader = proxySettingsReader
        self.detailedExecutor = { plan in
            await NetworkProber.executeHTTPProbeDetailed(plan)
        }
    }

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        proxySettingsReader: @escaping @Sendable () -> [String: Any] = {
            SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        },
        executor: @escaping HTTPProbeExecutor
    ) {
        self.clock = now
        self.proxySettingsReader = proxySettingsReader
        self.detailedExecutor = { plan in
            let rtt = await executor(plan)
            return HTTPProbeReport(
                rttMs: rtt,
                isProxyConnection: plan.proxyConfiguration != .direct && plan.proxyConfiguration != .systemDefault
            )
        }
    }

    public static func validHost(_ host: String) -> Bool {
        !host.isEmpty && host.count <= 253 && !host.hasPrefix("-") &&
            host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }
    }

    public static func validProxySettings(manual: Bool, host: String = "", port: String = "") -> Bool {
        guard manual else { return true }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return validHost(cleanHost) && (1...65535).contains(Int(cleanPort) ?? 0)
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

    public static func expects204Status(for url: URL) -> Bool {
        let lowerPath = url.path.lowercased()
        return lowerPath.contains("generate_204") || lowerPath.contains("status_204")
    }

    public static func isAcceptableStatusCode(_ statusCode: Int, for originalURL: URL) -> Bool {
        if expects204Status(for: originalURL) {
            return statusCode == 204
        }
        return (200..<300).contains(statusCode)
    }

    public static func violatesDirectRoutePolicy(
        proxyConfiguration: ProbeProxyConfiguration,
        transactions: [ProbeTransactionTiming]
    ) -> Bool {
        proxyConfiguration == .direct && transactions.contains(where: \.isProxyConnection)
    }

    /// 新建冷连接上的有效延迟校准：1-RTT 应用层往返 + 超出正常冷握手预算的卡顿耗时。
    public static func calibratedRTTMs(
        _ transactions: [ProbeTransactionTiming],
        isHTTPS: Bool,
        cancelledAfterHeaders: Bool = false,
        fallback: Double
    ) -> Double {
        calibrateTimings(
            transactions,
            isHTTPS: isHTTPS,
            cancelledAfterHeaders: cancelledAfterHeaders,
            fallback: fallback
        ).rttMs
    }

    private static func calibrateTimings(
        _ transactions: [ProbeTransactionTiming],
        isHTTPS: Bool,
        cancelledAfterHeaders: Bool,
        fallback: Double
    ) -> (rttMs: Double, excessHandshakeMs: Double) {
        let safeFallback = fallback.isFinite ? max(0, fallback) : 0
        if let first = transactions.first,
           let last = transactions.last,
           let fetchStart = first.fetchStart,
           let requestStart = last.requestStart,
           let httpEnd = (cancelledAfterHeaders ? last.responseStart : last.responseEnd) {
            let httpRTT = httpEnd.timeIntervalSince(requestStart) * 1000.0
            let preRequestMs = requestStart.timeIntervalSince(fetchStart) * 1000.0
            if httpRTT.isFinite, preRequestMs.isFinite, httpRTT >= 0, preRequestMs >= 0 {
                let allowance = (isHTTPS ? 2.5 : 1.5) * httpRTT + (isHTTPS ? 40.0 : 25.0)
                let excess = max(0.0, preRequestMs - allowance)
                return (httpRTT + excess, excess)
            }
        }
        return (safeFallback, 0.0)
    }

    public static func buildProbePlan(
        for site: ProbeSite,
        proxyMode: ProxyMode,
        systemProxies: [String: Any],
        timeoutSeconds: TimeInterval = probeTimeoutSeconds,
        preferGETRange: Bool = false
    ) -> HTTPProbePlan {
        func plan(_ url: URL, _ desc: String, _ cfg: ProbeProxyConfiguration, invalid: String? = nil) -> HTTPProbePlan {
            let useGET = preferGETRange && invalid == nil && !expects204Status(for: url)
            return HTTPProbePlan(
                site: site,
                url: url,
                targetDescription: desc,
                proxyConfiguration: cfg,
                timeoutSeconds: timeoutSeconds,
                invalidReason: invalid,
                preferGETRange: useGET
            )
        }
        let fallbackURL = URL(string: "https://invalid.local")!
        guard case .success(let validRaw) = ProbeSite.validateURL(site.url),
              let url = URL(string: validRaw), let rawHost = url.host else {
            return plan(fallbackURL, "探测地址无效", .direct, invalid: "invalid_url")
        }
        let hostDisplay = if let port = url.port { "\(rawHost):\(port)" } else { rawHost }
        if site.routePolicy == .direct {
            return plan(url, "直连 · \(hostDisplay)", .direct)
        }
        switch proxyMode {
        case .disabled:
            return plan(url, "直连 · \(hostDisplay)", .direct)
        case .manual(let rawProxyHost, let proxyPort):
            let cleanHost = rawProxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validHost(cleanHost), (1...65535).contains(proxyPort) else {
                return plan(url, "代理配置无效 · \(hostDisplay)", .invalidManual, invalid: "invalid_manual_proxy")
            }
            return plan(url, "\(cleanHost):\(proxyPort) · \(hostDisplay)", .httpProxy(host: cleanHost, port: proxyPort))
        case .systemAuto:
            guard let ep = Endpoint.discover(systemProxies) else {
                return plan(url, "系统路由 · \(hostDisplay)", .systemDefault)
            }
            let cfg: ProbeProxyConfiguration = ep.socks
                ? .socksProxy(host: ep.host, port: ep.port)
                : .httpProxy(host: ep.host, port: ep.port)
            return plan(url, "\(ep.host):\(ep.port) · \(hostDisplay)", cfg)
        }
    }

    public static func executeHTTPProbe(_ plan: HTTPProbePlan) async -> Double? {
        await executeHTTPProbeDetailed(plan, protocolClasses: []).rttMs
    }

    public static func executeHTTPProbeDetailed(_ plan: HTTPProbePlan) async -> HTTPProbeReport {
        await executeHTTPProbeDetailed(plan, protocolClasses: [])
    }

    static func executeHTTPProbe(_ plan: HTTPProbePlan, protocolClasses: [AnyClass]) async -> Double? {
        await executeHTTPProbeDetailed(plan, protocolClasses: protocolClasses).rttMs
    }

    static func executeHTTPProbeDetailed(
        _ plan: HTTPProbePlan,
        protocolClasses: [AnyClass],
        syntheticTransactions: [ProbeTransactionTiming]? = nil
    ) async -> HTTPProbeReport {
        guard plan.invalidReason == nil else {
            return HTTPProbeReport(rttMs: nil, isProxyConnection: false)
        }
        let totalBudget = max(0.05, plan.timeoutSeconds)
        let startedUptime = ProcessInfo.processInfo.systemUptime
        let expects204 = expects204Status(for: plan.url)
        let isHTTPS = plan.url.scheme?.lowercased() == "https"

        if plan.preferGETRange && !expects204 {
            let directGET = await performGETRangeProbe(
                url: plan.url,
                proxyConfiguration: plan.proxyConfiguration,
                timeoutSeconds: totalBudget,
                maxRedirects: 2,
                protocolClasses: protocolClasses
            )
            switch directGET {
            case .succeeded(let status, let rttMs, _, _, let usedProxy, let collectedTimings):
                let timings = syntheticTransactions ?? collectedTimings
                if violatesDirectRoutePolicy(proxyConfiguration: plan.proxyConfiguration, transactions: timings) {
                    return HTTPProbeReport(rttMs: nil, isProxyConnection: true, statusCode: status, usedGETFallback: true)
                }
                guard isAcceptableStatusCode(status, for: plan.url) else {
                    return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy, statusCode: status, usedGETFallback: true)
                }
                return HTTPProbeReport(rttMs: rttMs, isProxyConnection: usedProxy, statusCode: status, usedGETFallback: true)
            case .failed(let usedProxy):
                return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy, usedGETFallback: true)
            }
        }

        let headResult = await performSingleDataTaskRequest(
            url: plan.url,
            method: "HEAD",
            extraHeaders: [:],
            cancelBodyOnHeaders: false,
            proxyConfiguration: plan.proxyConfiguration,
            timeoutSeconds: totalBudget,
            maxRedirects: 2,
            protocolClasses: protocolClasses
        )

        switch headResult {
        case .succeeded(let statusCode, let rttMs, let headExcessMs, let headRedirects, let usedProxy, let collectedTimings):
            let timings = syntheticTransactions ?? collectedTimings
            if violatesDirectRoutePolicy(proxyConfiguration: plan.proxyConfiguration, transactions: timings) {
                return HTTPProbeReport(rttMs: nil, isProxyConnection: true, statusCode: statusCode)
            }
            if isAcceptableStatusCode(statusCode, for: plan.url) {
                return HTTPProbeReport(rttMs: rttMs, isProxyConnection: usedProxy, statusCode: statusCode)
            }
            if !expects204 && (statusCode == 405 || statusCode == 501) {
                let headElapsedSec = ProcessInfo.processInfo.systemUptime - startedUptime
                let remaining = totalBudget - headElapsedSec
                guard remaining > 0.05 else {
                    return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy, statusCode: statusCode, usedGETFallback: true)
                }
                let remainingRedirects = max(0, 2 - headRedirects)
                let getResult = await performGETRangeProbe(
                    url: plan.url,
                    proxyConfiguration: plan.proxyConfiguration,
                    timeoutSeconds: remaining,
                    maxRedirects: remainingRedirects,
                    protocolClasses: protocolClasses
                )
                if case .succeeded(let getStatus, let getRTTMs, _, _, let getUsedProxy, let getTimings) = getResult {
                    let combinedProxy = usedProxy || getUsedProxy
                    if violatesDirectRoutePolicy(proxyConfiguration: plan.proxyConfiguration, transactions: getTimings) {
                        return HTTPProbeReport(rttMs: nil, isProxyConnection: true, statusCode: getStatus, usedGETFallback: true)
                    }
                    if isAcceptableStatusCode(getStatus, for: plan.url) {
                        let headWallMs = headElapsedSec * 1000.0
                        let normalHeadWallBudget = (isHTTPS ? 3.5 : 2.5) * getRTTMs + (isHTTPS ? 40.0 : 25.0)
                        let foldedHeadStall = max(headExcessMs, max(0.0, headWallMs - normalHeadWallBudget))
                        return HTTPProbeReport(
                            rttMs: getRTTMs + foldedHeadStall,
                            isProxyConnection: combinedProxy,
                            statusCode: getStatus,
                            usedGETFallback: true
                        )
                    }
                    return HTTPProbeReport(rttMs: nil, isProxyConnection: combinedProxy, statusCode: getStatus, usedGETFallback: true)
                }
                return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy, statusCode: statusCode, usedGETFallback: true)
            }
            return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy, statusCode: statusCode)
        case .failed(let usedProxy):
            return HTTPProbeReport(rttMs: nil, isProxyConnection: usedProxy)
        }
    }

    private enum SingleRequestOutcome: Sendable {
        case succeeded(
            statusCode: Int,
            rttMs: Double,
            excessHandshakeMs: Double,
            redirectCount: Int,
            isProxyConnection: Bool,
            timings: [ProbeTransactionTiming]
        )
        case failed(isProxyConnection: Bool)
    }

    private static func performGETRangeProbe(
        url: URL,
        proxyConfiguration: ProbeProxyConfiguration,
        timeoutSeconds: TimeInterval,
        maxRedirects: Int,
        protocolClasses: [AnyClass]
    ) async -> SingleRequestOutcome {
        if !protocolClasses.isEmpty {
            return await performSingleDataTaskRequest(
                url: url,
                method: "GET",
                extraHeaders: ["Range": "bytes=0-0"],
                cancelBodyOnHeaders: true,
                proxyConfiguration: proxyConfiguration,
                timeoutSeconds: timeoutSeconds,
                maxRedirects: maxRedirects,
                protocolClasses: protocolClasses
            )
        }
        return await performStreamHeaderGET(
            url: url,
            extraHeaders: ["Range": "bytes=0-0"],
            proxyConfiguration: proxyConfiguration,
            timeoutSeconds: timeoutSeconds,
            maxRedirects: maxRedirects
        )
    }

    private static func performSingleDataTaskRequest(
        url: URL,
        method: String,
        extraHeaders: [String: String],
        cancelBodyOnHeaders: Bool,
        proxyConfiguration: ProbeProxyConfiguration,
        timeoutSeconds: TimeInterval,
        maxRedirects: Int,
        protocolClasses: [AnyClass] = []
    ) async -> SingleRequestOutcome {
        let delegate = SingleAttemptDelegate(cancelBodyOnHeaders: cancelBodyOnHeaders, maxRedirects: maxRedirects)
        let config = URLSessionConfiguration.ephemeral
        if let proxyDictionary = proxyConfiguration.connectionProxyDictionary {
            config.connectionProxyDictionary = proxyDictionary
        }
        if !protocolClasses.isEmpty {
            config.protocolClasses = protocolClasses
        }
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        for (header, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }

        let isHTTPS = url.scheme?.lowercased() == "https"
        let startUptime = ProcessInfo.processInfo.systemUptime
        let guardrailNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)

        return await withTaskGroup(of: SingleRequestOutcome?.self) { group in
            group.addTask {
                let (response, error) = await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<(URLResponse?, Error?), Never>) in
                        guard delegate.installContinuation(cont) else { return }
                        let task = session.dataTask(with: request)
                        task.resume()
                    }
                } onCancel: {
                    session.invalidateAndCancel()
                    delegate.cancelExternally()
                }
                let endUptime = ProcessInfo.processInfo.systemUptime
                let snap = delegate.snapshot()
                let usedProxy = snap.timings.contains(where: \.isProxyConnection)
                if error == nil {
                    guard !snap.rejectedRedirect,
                          let http = (response as? HTTPURLResponse) ?? snap.headerResponse else {
                        return .failed(isProxyConnection: usedProxy)
                    }
                    let fallbackMs = (endUptime - startUptime) * 1000.0
                    let calibrated = calibrateTimings(
                        snap.timings,
                        isHTTPS: isHTTPS,
                        cancelledAfterHeaders: false,
                        fallback: fallbackMs
                    )
                    return .succeeded(
                        statusCode: http.statusCode,
                        rttMs: calibrated.rttMs,
                        excessHandshakeMs: calibrated.excessHandshakeMs,
                        redirectCount: snap.redirectCount,
                        isProxyConnection: usedProxy,
                        timings: snap.timings
                    )
                } else {
                    if snap.cancelledAfterHeaders, !snap.rejectedRedirect, let http = snap.headerResponse {
                        let headerEnd = snap.headerReceivedUptime ?? endUptime
                        let fallbackMs = (headerEnd - startUptime) * 1000.0
                        let calibrated = calibrateTimings(
                            snap.timings,
                            isHTTPS: isHTTPS,
                            cancelledAfterHeaders: true,
                            fallback: fallbackMs
                        )
                        return .succeeded(
                            statusCode: http.statusCode,
                            rttMs: calibrated.rttMs,
                            excessHandshakeMs: calibrated.excessHandshakeMs,
                            redirectCount: snap.redirectCount,
                            isProxyConnection: usedProxy,
                            timings: snap.timings
                        )
                    }
                    return .failed(isProxyConnection: usedProxy)
                }
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: guardrailNs)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            if let outcome = first {
                return outcome
            }
            session.invalidateAndCancel()
            let usedProxy = delegate.snapshot().timings.contains(where: \.isProxyConnection)
            return .failed(isProxyConnection: usedProxy)
        }
    }

    /// 基于 `URLSessionStreamTask` 的只读响应头 `GET` 探测：一旦收到 `\r\n\r\n` 立即关闭连接，不等待首字节正文。
    private static func performStreamHeaderGET(
        url: URL,
        extraHeaders: [String: String],
        proxyConfiguration: ProbeProxyConfiguration,
        timeoutSeconds: TimeInterval,
        maxRedirects: Int
    ) async -> SingleRequestOutcome {
        guard proxyConfiguration != .invalidManual else {
            return .failed(isProxyConnection: false)
        }
        let overallStartUptime = ProcessInfo.processInfo.systemUptime
        let deadlineUptime = overallStartUptime + max(0.05, timeoutSeconds)
        var currentURL = url
        var redirectsUsed = 0
        var collectedTimings: [ProbeTransactionTiming] = []
        var anyProxy = false

        while true {
            let remaining = deadlineUptime - ProcessInfo.processInfo.systemUptime
            guard remaining > 0.03,
                  let scheme = currentURL.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let rawHost = currentURL.host, !rawHost.isEmpty,
                  currentURL.user == nil,
                  currentURL.password == nil else {
                return .failed(isProxyConnection: anyProxy)
            }
            let isHTTPS = scheme == "https"
            let defaultPort = isHTTPS ? 443 : 80
            let targetPort = currentURL.port ?? defaultPort

            let connectHost: String
            let connectPort: Int
            let proxyDictionary: [AnyHashable: Any]?
            let requestTarget: String
            let useTLS: Bool
            let hopUsesProxy: Bool

            let originTarget: String = {
                let path = currentURL.path.isEmpty ? "/" : currentURL.path
                if let query = currentURL.query {
                    return "\(path)?\(query)"
                }
                return path
            }()

            switch proxyConfiguration {
            case .direct:
                connectHost = rawHost
                connectPort = targetPort
                proxyDictionary = directProxyDictionary
                requestTarget = originTarget
                useTLS = isHTTPS
                hopUsesProxy = false
            case .systemDefault:
                connectHost = rawHost
                connectPort = targetPort
                proxyDictionary = nil
                requestTarget = originTarget
                useTLS = isHTTPS
                hopUsesProxy = false
            case .socksProxy(let pHost, let pPort):
                connectHost = rawHost
                connectPort = targetPort
                proxyDictionary = Endpoint(host: pHost, port: pPort, socks: true).dictionary
                requestTarget = originTarget
                useTLS = isHTTPS
                hopUsesProxy = true
            case .httpProxy(let pHost, let pPort):
                if isHTTPS {
                    connectHost = rawHost
                    connectPort = targetPort
                    proxyDictionary = Endpoint(host: pHost, port: pPort, socks: false).dictionary
                    requestTarget = originTarget
                    useTLS = true
                } else {
                    connectHost = pHost
                    connectPort = pPort
                    proxyDictionary = directProxyDictionary
                    requestTarget = currentURL.absoluteString
                    useTLS = false
                }
                hopUsesProxy = true
            case .invalidManual:
                return .failed(isProxyConnection: anyProxy)
            }

            let hostLiteral = (rawHost.contains(":") && !rawHost.hasPrefix("[")) ? "[\(rawHost)]" : rawHost
            let hostHeader = (targetPort == defaultPort) ? hostLiteral : "\(hostLiteral):\(targetPort)"
            var requestLines = [
                "GET \(requestTarget) HTTP/1.1",
                "Host: \(hostHeader)",
                "User-Agent: NanoParrot",
                "Accept: */*",
                "Connection: close",
                "Cache-Control: no-cache"
            ]
            for (header, value) in extraHeaders {
                requestLines.append("\(header): \(value)")
            }
            let requestData = Data((requestLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

            let hopOutcome = await executeSingleStreamHop(
                connectHost: connectHost,
                connectPort: connectPort,
                useTLS: useTLS,
                proxyDictionary: proxyDictionary,
                requestData: requestData,
                hopUsesProxy: hopUsesProxy,
                timeoutSeconds: remaining
            )

            guard let (statusCode, location, timing) = hopOutcome else {
                return .failed(isProxyConnection: anyProxy || hopUsesProxy)
            }
            collectedTimings.append(timing)
            anyProxy = anyProxy || hopUsesProxy

            if [301, 302, 303, 307, 308].contains(statusCode), let location {
                guard let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL,
                      let nextScheme = nextURL.scheme?.lowercased(),
                      (nextScheme == "http" || nextScheme == "https"),
                      nextURL.host != nil,
                      nextURL.user == nil,
                      nextURL.password == nil else {
                    return .failed(isProxyConnection: anyProxy)
                }
                if isHTTPS && nextScheme == "http" {
                    return .failed(isProxyConnection: anyProxy)
                }
                guard redirectsUsed < maxRedirects else {
                    return .failed(isProxyConnection: anyProxy)
                }
                redirectsUsed += 1
                currentURL = nextURL
                continue
            }

            let wallMs = (ProcessInfo.processInfo.systemUptime - overallStartUptime) * 1000.0
            let calibrated = calibrateTimings(
                collectedTimings,
                isHTTPS: url.scheme?.lowercased() == "https",
                cancelledAfterHeaders: true,
                fallback: wallMs
            )
            return .succeeded(
                statusCode: statusCode,
                rttMs: calibrated.rttMs,
                excessHandshakeMs: calibrated.excessHandshakeMs,
                redirectCount: redirectsUsed,
                isProxyConnection: anyProxy,
                timings: collectedTimings
            )
        }
    }

    private static func executeSingleStreamHop(
        connectHost: String,
        connectPort: Int,
        useTLS: Bool,
        proxyDictionary: [AnyHashable: Any]?,
        requestData: Data,
        hopUsesProxy: Bool,
        timeoutSeconds: TimeInterval
    ) async -> (statusCode: Int, location: String?, timing: ProbeTransactionTiming)? {
        let config = URLSessionConfiguration.ephemeral
        if let proxyDictionary {
            config.connectionProxyDictionary = proxyDictionary
        }
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds

        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let stream = session.streamTask(withHostName: connectHost, port: connectPort)
        if useTLS {
            stream.startSecureConnection()
        }
        let fetchStart = Date()
        stream.resume()
        let guardrailNs = UInt64(max(0.03, timeoutSeconds) * 1_000_000_000)

        return await withTaskGroup(of: (Int, String?, ProbeTransactionTiming)?.self) { group in
            group.addTask {
                await withTaskCancellationHandler {
                    let writeError = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
                        stream.write(requestData, timeout: timeoutSeconds) { err in
                            cont.resume(returning: err)
                        }
                    }
                    guard writeError == nil else {
                        stream.cancel()
                        return nil
                    }
                    let requestStart = Date()
                    var buffer = Data()
                    let crlfcrlf = Data("\r\n\r\n".utf8)
                    let lflf = Data("\n\n".utf8)

                    while buffer.count < 32_768 {
                        let (chunk, eof, readError) = await withCheckedContinuation {
                            (cont: CheckedContinuation<(Data?, Bool, Error?), Never>) in
                            stream.readData(ofMinLength: 1, maxLength: 8192, timeout: timeoutSeconds) { data, atEOF, err in
                                cont.resume(returning: (data, atEOF, err))
                            }
                        }
                        if let chunk, !chunk.isEmpty {
                            buffer.append(chunk)
                            if let endRange = buffer.range(of: crlfcrlf) ?? buffer.range(of: lflf) {
                                let responseStart = Date()
                                stream.closeRead()
                                stream.closeWrite()
                                stream.cancel()
                                guard let parsed = parseHTTPResponseHeaders(buffer[..<endRange.lowerBound]) else {
                                    return nil
                                }
                                let timing = ProbeTransactionTiming(
                                    fetchStart: fetchStart,
                                    requestStart: requestStart,
                                    responseStart: responseStart,
                                    responseEnd: nil,
                                    isProxyConnection: hopUsesProxy
                                )
                                return (parsed.statusCode, parsed.location, timing)
                            }
                        }
                        if readError != nil || eof {
                            break
                        }
                    }
                    stream.cancel()
                    return nil
                } onCancel: {
                    stream.cancel()
                    session.invalidateAndCancel()
                }
            }

            group.addTask {
                try? await Task.sleep(nanoseconds: guardrailNs)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            stream.cancel()
            session.invalidateAndCancel()
            return first
        }
    }

    private static func parseHTTPResponseHeaders(_ headerBytes: Data.SubSequence) -> (statusCode: Int, location: String?)? {
        let raw = String(decoding: headerBytes, as: UTF8.self)
        let lines = raw.split(whereSeparator: \.isNewline)
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2,
              parts[0].uppercased().hasPrefix("HTTP/"),
              let code = Int(parts[1]),
              (100...599).contains(code) else {
            return nil
        }
        var location: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            if name.caseInsensitiveCompare("Location") == .orderedSame {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    location = value
                    break
                }
            }
        }
        return (code, location)
    }

    public func discardPendingInterval() {
        for key in intervals.keys {
            intervals[key]?.reset()
        }
    }

    /// 为按站点独立调度的 `Monitor` 准备当前周期的站点计划与配置代次。
    public func prepareTick(
        sites: [ProbeSite],
        proxy: ProxyMode,
        forceRestartAll: Bool = false,
        wake: Bool = false
    ) -> PreparedProbeTick {
        let now = clock()
        let staleGap = lastProbeAt.map { now.timeIntervalSince($0) > 30 || now < $0 } ?? false
        let shouldResetAll = wake || staleGap
        if shouldResetAll {
            epoch &+= 1
            trackers.removeAll(keepingCapacity: true)
            intervals.removeAll(keepingCapacity: true)
            contexts.removeAll(keepingCapacity: true)
            getFallbackSites.removeAll(keepingCapacity: true)
            latestReadings.removeAll(keepingCapacity: true)
        }

        let enabledSites = sites.filter(\.isEnabled)
        let activeIDs = Set(enabledSites.map(\.id))
        for removedID in contexts.keys where !activeIDs.contains(removedID) {
            siteGenerations[removedID, default: 0] &+= 1
        }
        trackers = trackers.filter { activeIDs.contains($0.key) }
        intervals = intervals.filter { activeIDs.contains($0.key) }
        contexts = contexts.filter { activeIDs.contains($0.key) }
        getFallbackSites = getFallbackSites.filter { activeIDs.contains($0) }

        let systemProxies = proxySettingsReader()
        var dispatches: [PreparedSiteProbe] = []
        dispatches.reserveCapacity(enabledSites.count)

        for site in enabledSites {
            let preferGET = getFallbackSites.contains(site.id)
            let initialPlan = Self.buildProbePlan(
                for: site,
                proxyMode: proxy,
                systemProxies: systemProxies,
                preferGETRange: preferGET
            )
            let key = SiteContextKey(
                siteID: site.id,
                url: site.url,
                routePolicy: site.routePolicy,
                isEnabled: true,
                proxyConfiguration: initialPlan.proxyConfiguration
            )
            let finalPlan: HTTPProbePlan
            if contexts[site.id] != key {
                contexts[site.id] = key
                siteGenerations[site.id, default: 0] &+= 1
                trackers[site.id] = SiteHealthTracker(capacity: 30, latencyLimitMs: site.latencyLimitMs)
                intervals[site.id] = IntervalBuffer()
                getFallbackSites.remove(site.id)
                finalPlan = initialPlan.preferGETRange
                    ? Self.buildProbePlan(for: site, proxyMode: proxy, systemProxies: systemProxies, preferGETRange: false)
                    : initialPlan
            } else {
                trackers[site.id]?.latencyLimitMs = site.latencyLimitMs
                if forceRestartAll && !shouldResetAll {
                    siteGenerations[site.id, default: 0] &+= 1
                }
                finalPlan = initialPlan
            }
            let gen = max(1, siteGenerations[site.id, default: 1])
            siteGenerations[site.id] = gen
            dispatches.append(PreparedSiteProbe(
                site: site,
                plan: finalPlan,
                context: key,
                generation: gen,
                epoch: epoch
            ))
        }

        return PreparedProbeTick(
            epoch: epoch,
            activeSiteIDs: activeIDs,
            contexts: contexts,
            generations: siteGenerations,
            dispatches: dispatches,
            didResetForWakeOrGap: shouldResetAll
        )
    }

    public func runSingleProbe(_ dispatch: PreparedSiteProbe) async -> HTTPProbeReport {
        if dispatch.plan.invalidReason != nil {
            return HTTPProbeReport(rttMs: nil, isProxyConnection: false)
        }
        return await detailedExecutor(dispatch.plan)
    }

    public func commitSiteProbe(
        _ dispatch: PreparedSiteProbe,
        report: HTTPProbeReport,
        startedAt: Date,
        wake: Bool,
        shouldDrainHistory: Bool
    ) -> SiteCommitResult {
        let finishedAt = clock()
        if Self.isProbeInterruptedBySleep(
            generation: dispatch.epoch,
            currentGeneration: epoch,
            wake: wake,
            startedAt: startedAt,
            now: finishedAt
        ) {
            if dispatch.epoch == epoch {
                epoch &+= 1
                discardPendingInterval()
            }
            return .interruptedBySleep
        }

        guard dispatch.epoch == epoch,
              contexts[dispatch.site.id] == dispatch.context,
              siteGenerations[dispatch.site.id] == dispatch.generation else {
            return .stale
        }

        lastProbeAt = finishedAt
        if report.usedGETFallback {
            getFallbackSites.insert(dispatch.site.id)
        }

        var tracker = trackers[dispatch.site.id] ?? SiteHealthTracker(
            capacity: 30,
            latencyLimitMs: dispatch.site.latencyLimitMs
        )
        let liveMeasurement = tracker.append([report.rttMs])
        trackers[dispatch.site.id] = tracker

        var interval = intervals[dispatch.site.id] ?? IntervalBuffer()
        interval.append([report.rttMs])

        var historyReading: SiteReading?
        if shouldDrainHistory {
            let drained = interval.drain(fallbackSeverity: liveMeasurement.severity) ?? liveMeasurement
            historyReading = SiteReading(
                site: dispatch.site,
                target: dispatch.plan.targetDescription,
                measurement: drained
            )
        }
        intervals[dispatch.site.id] = interval

        let liveReading = SiteReading(
            site: dispatch.site,
            target: dispatch.plan.targetDescription,
            measurement: liveMeasurement
        )
        if let idx = latestReadings.firstIndex(where: { $0.site.id == dispatch.site.id }) {
            latestReadings[idx] = liveReading
        } else {
            latestReadings.append(liveReading)
        }
        return .committed(live: liveReading, drainedForHistory: historyReading)
    }

    public func probe(
        sites: [ProbeSite],
        proxy: ProxyMode,
        wake: Bool = false
    ) async -> [SiteReading] {
        let startedAt = clock()
        let tick = prepareTick(sites: sites, proxy: proxy, forceRestartAll: false, wake: wake)
        let runner = detailedExecutor
        let reportsByID = await withTaskGroup(
            of: (String, HTTPProbeReport).self,
            returning: [String: HTTPProbeReport].self
        ) { group in
            for dispatch in tick.dispatches {
                group.addTask {
                    if dispatch.plan.invalidReason != nil {
                        return (dispatch.site.id, HTTPProbeReport(rttMs: nil, isProxyConnection: false))
                    }
                    return (dispatch.site.id, await runner(dispatch.plan))
                }
            }
            var collected: [String: HTTPProbeReport] = [:]
            for await (siteID, report) in group {
                collected[siteID] = report
            }
            return collected
        }

        var output: [SiteReading] = []
        output.reserveCapacity(sites.count)
        for site in sites {
            guard site.isEnabled,
                  let dispatch = tick.dispatches.first(where: { $0.site.id == site.id }) else {
                output.append(SiteReading(site: site, target: "已停用", measurement: nil))
                continue
            }
            let report = reportsByID[site.id] ?? HTTPProbeReport(rttMs: nil, isProxyConnection: false)
            if report.usedGETFallback {
                getFallbackSites.insert(site.id)
            }
            var tracker = trackers[site.id] ?? SiteHealthTracker(
                capacity: 30,
                latencyLimitMs: site.latencyLimitMs
            )
            let measurement = tracker.append([report.rttMs])
            trackers[site.id] = tracker

            var interval = intervals[site.id] ?? IntervalBuffer()
            interval.append([report.rttMs])
            intervals[site.id] = interval

            output.append(SiteReading(site: site, target: dispatch.plan.targetDescription, measurement: measurement))
        }

        latestReadings = output
        lastProbeAt = clock()
        _ = startedAt
        return output
    }

    public func drainIntervalReadings() -> [SiteReading] {
        var snapshot: [SiteReading] = []
        snapshot.reserveCapacity(latestReadings.count)
        for reading in latestReadings {
            guard reading.site.isEnabled, let fallback = reading.measurement else {
                snapshot.append(reading)
                continue
            }
            let drained = intervals[reading.site.id]?.drain(fallbackSeverity: fallback.severity)
            snapshot.append(SiteReading(
                site: reading.site,
                target: reading.target,
                measurement: drained ?? fallback
            ))
        }
        return snapshot
    }
}
