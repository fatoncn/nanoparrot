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
    public let capacity: Int
    public var latencyLimitMs: Double
    public private(set) var samples: [Double?] = []
    private var state: Severity = .healthy
    private var latchedLossWarning = false
    private var latchedLatencyWarning = false
    private var samplesSinceLatencyRecovery: Int

    public init(capacity: Int = 30, latencyLimitMs: Double = 500.0) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.latencyLimitMs = latencyLimitMs
        self.samplesSinceLatencyRecovery = cap
    }

    public var isEmpty: Bool { samples.isEmpty }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        state = .healthy
        latchedLossWarning = false
        latchedLatencyWarning = false
        samplesSinceLatencyRecovery = capacity
    }

    public mutating func append(_ attempts: [Double?]) -> Measurement {
        for attempt in attempts {
            step(attempt)
        }
        return current
    }

    private mutating func step(_ attempt: Double?) {
        samples.append(attempt)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
        samplesSinceLatencyRecovery = min(capacity, samplesSinceLatencyRecovery + 1)

        let total = samples.count
        let failures = samples.filter { $0 == nil }.count
        let valid = samples.compactMap { $0 }
        let successes = valid.count
        let loss = 100.0 * Double(failures) / Double(total)
        let trailingFailures = samples.reversed().prefix(while: { $0 == nil }).count

        var trailingSuccessValues: [Double] = []
        for item in samples.reversed() {
            guard let value = item else { break }
            trailingSuccessValues.append(value)
        }
        let trailingSuccesses = trailingSuccessValues.count
        let trailingHealthyForLoss = trailingSuccessValues.prefix(while: { $0 < latencyLimitMs }).count
        let trailingHealthyForLatency = trailingSuccessValues.prefix(while: { $0 < latencyLimitMs * 0.9 }).count

        let prefixEnd = total - trailingSuccesses
        let outageRun = samples[..<prefixEnd].reversed().prefix(while: { $0 == nil }).count
        let wasOutage = outageRun >= 3 || (prefixEnd == outageRun && outageRun >= 2)
        let allFailuresFromSingleOutage = failures > 0 && outageRun == failures && wasOutage

        let enterCritical = trailingFailures >= 3 || (total >= 2 && successes == 0 && failures >= 2)
        if enterCritical {
            state = .critical
            return
        }
        if state == .critical && trailingSuccesses < 2 {
            state = .critical
            return
        }

        if latchedLatencyWarning && trailingHealthyForLatency >= 3 {
            latchedLatencyWarning = false
            samplesSinceLatencyRecovery = 3
        }

        let recent5 = Array(valid.suffix(5))
        let avg5 = recent5.isEmpty ? 0.0 : recent5.reduce(0, +) / Double(recent5.count)
        let highLatencyActive = trailingHealthyForLatency < 3
            && recent5.count >= 2
            && avg5 > latencyLimitMs
            && recent5.filter({ $0 > latencyLimitMs }).count >= 2

        let recentAttemptsForSpikes = samples.suffix(min(10, samplesSinceLatencyRecovery)).compactMap { $0 }
        let severeSpikeActive = trailingHealthyForLatency < 3
            && recentAttemptsForSpikes.filter({ $0 >= latencyLimitMs * 1.5 }).count >= 2

        if highLatencyActive || severeSpikeActive {
            latchedLatencyWarning = true
        }

        if latchedLossWarning && trailingHealthyForLoss >= 10 {
            latchedLossWarning = false
        }
        if allFailuresFromSingleOutage && trailingHealthyForLoss >= 3 {
            latchedLossWarning = false
        }

        let randomLossActive = failures >= 2
            && loss >= 6.5
            && !(allFailuresFromSingleOutage && trailingHealthyForLoss >= 3)
            && trailingSuccesses < 10
        if randomLossActive {
            latchedLossWarning = true
        }

        state = (latchedLossWarning || latchedLatencyWarning) ? .warning : .healthy
    }

    public var current: Measurement {
        guard !samples.isEmpty else { return Measurement() }
        let failed = samples.filter { $0 == nil }.count
        let loss = 100.0 * Double(failed) / Double(samples.count)
        let recentValid = Array(samples.compactMap { $0 }.suffix(5))
        let isDown = state == .critical
        guard !recentValid.isEmpty else {
            return Measurement(avg: nil, max: nil, jitter: nil, loss: loss, disconnected: isDown, severity: state)
        }
        let avg = recentValid.reduce(0, +) / Double(recentValid.count)
        let variance = recentValid.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(recentValid.count)
        let peak = samples.suffix(min(10, samplesSinceLatencyRecovery)).compactMap { $0 }.max() ?? recentValid.max()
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
    public let responseStart: Date?
    public let responseEnd: Date?

    public init(fetchStart: Date?, responseStart: Date?, responseEnd: Date?) {
        self.fetchStart = fetchStart
        self.responseStart = responseStart
        self.responseEnd = responseEnd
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

public struct HTTPProbePlan: Sendable, Equatable {
    public let site: ProbeSite
    public let url: URL
    public let targetDescription: String
    public let proxyConfiguration: ProbeProxyConfiguration
    public let timeoutSeconds: TimeInterval
    public let invalidReason: String?

    public var proxyDictionary: [AnyHashable: Any]? {
        proxyConfiguration.connectionProxyDictionary
    }

    public init(
        site: ProbeSite,
        url: URL,
        targetDescription: String,
        proxyConfiguration: ProbeProxyConfiguration,
        timeoutSeconds: TimeInterval = NetworkProber.probeTimeoutSeconds,
        invalidReason: String? = nil
    ) {
        self.site = site
        self.url = url
        self.targetDescription = targetDescription
        self.proxyConfiguration = proxyConfiguration
        self.timeoutSeconds = timeoutSeconds
        self.invalidReason = invalidReason
    }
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
                    responseStart: $0.responseStartDate,
                    responseEnd: $0.responseEndDate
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
        rejectedRedirect: Bool,
        cancelledAfterHeaders: Bool,
        headerResponse: HTTPURLResponse?,
        headerReceivedUptime: TimeInterval?,
        timings: [ProbeTransactionTiming]
    ) {
        lock.withLock {
            (rejectedRedirect, cancelledAfterHeaders, headerResponse, headerReceivedUptime, timings)
        }
    }
}

public actor NetworkProber {
    public static let probeIntervalSeconds: TimeInterval = 2.0
    public static let probeTimeoutSeconds: TimeInterval = 3.0
    public static let directProxyDictionary: [AnyHashable: Any] = [
        "HTTPEnable": 0,
        "HTTPSEnable": 0,
        "SOCKSEnable": 0,
        "ProxyAutoConfigEnable": 0
    ]

    private struct SiteContextKey: Equatable {
        let url: String
        let routePolicy: ProbeRoutePolicy
        let proxySignature: String
    }

    private let clock: @Sendable () -> Date
    private let proxySettingsReader: @Sendable () -> [String: Any]
    private let executor: HTTPProbeExecutor
    private var lastProbeAt: Date?
    private var trackers: [String: SiteHealthTracker] = [:]
    private var intervals: [String: IntervalBuffer] = [:]
    private var contexts: [String: SiteContextKey] = [:]
    private var latestReadings: [SiteReading] = []

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        proxySettingsReader: @escaping @Sendable () -> [String: Any] = {
            SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:]
        },
        executor: @escaping HTTPProbeExecutor = { plan in
            await NetworkProber.executeHTTPProbe(plan)
        }
    ) {
        self.clock = now
        self.proxySettingsReader = proxySettingsReader
        self.executor = executor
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

    public static func endToEndRTTMs(_ transactions: [ProbeTransactionTiming], fallback: Double) -> Double {
        if let first = transactions.first,
           let last = transactions.last,
           let start = first.fetchStart,
           let end = last.responseEnd ?? last.responseStart {
            let ms = end.timeIntervalSince(start) * 1000
            if ms.isFinite && ms >= 0 {
                return ms
            }
        }
        return fallback.isFinite ? max(0, fallback) : 0
    }

    public static func buildProbePlan(
        for site: ProbeSite,
        proxyMode: ProxyMode,
        systemProxies: [String: Any],
        timeoutSeconds: TimeInterval = probeTimeoutSeconds
    ) -> HTTPProbePlan {
        func plan(_ url: URL, _ desc: String, _ cfg: ProbeProxyConfiguration, invalid: String? = nil) -> HTTPProbePlan {
            HTTPProbePlan(site: site, url: url, targetDescription: desc,
                          proxyConfiguration: cfg, timeoutSeconds: timeoutSeconds, invalidReason: invalid)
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
        await executeHTTPProbe(plan, protocolClasses: [])
    }

    static func executeHTTPProbe(_ plan: HTTPProbePlan, protocolClasses: [AnyClass]) async -> Double? {
        guard plan.invalidReason == nil else { return nil }
        let totalBudget = max(0.05, plan.timeoutSeconds)
        let startedUptime = ProcessInfo.processInfo.systemUptime
        let expects204 = expects204Status(for: plan.url)

        let headResult = await performSingleRequest(
            url: plan.url,
            method: "HEAD",
            extraHeaders: [:],
            cancelBodyOnHeaders: false,
            proxyDictionary: plan.proxyDictionary,
            timeoutSeconds: totalBudget,
            protocolClasses: protocolClasses
        )

        switch headResult {
        case .succeeded(let statusCode, let rttMs):
            if isAcceptableStatusCode(statusCode, for: plan.url) {
                return rttMs
            }
            if !expects204 && (statusCode == 405 || statusCode == 501) {
                let used = ProcessInfo.processInfo.systemUptime - startedUptime
                let remaining = totalBudget - used
                guard remaining > 0.05 else { return nil }
                let getResult = await performSingleRequest(
                    url: plan.url,
                    method: "GET",
                    extraHeaders: ["Range": "bytes=0-0"],
                    cancelBodyOnHeaders: true,
                    proxyDictionary: plan.proxyDictionary,
                    timeoutSeconds: remaining,
                    protocolClasses: protocolClasses
                )
                if case .succeeded(let getStatus, let getRTTMs) = getResult,
                   isAcceptableStatusCode(getStatus, for: plan.url) {
                    return getRTTMs
                }
            }
            return nil
        case .failed:
            return nil
        }
    }

    private enum SingleRequestOutcome: Sendable {
        case succeeded(statusCode: Int, rttMs: Double)
        case failed
    }

    private static func performSingleRequest(
        url: URL,
        method: String,
        extraHeaders: [String: String],
        cancelBodyOnHeaders: Bool,
        proxyDictionary: [AnyHashable: Any]?,
        timeoutSeconds: TimeInterval,
        protocolClasses: [AnyClass] = []
    ) async -> SingleRequestOutcome {
        let delegate = SingleAttemptDelegate(cancelBodyOnHeaders: cancelBodyOnHeaders)
        let config = URLSessionConfiguration.ephemeral
        if let proxyDictionary {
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
                if error == nil {
                    guard !snap.rejectedRedirect,
                          let http = (response as? HTTPURLResponse) ?? snap.headerResponse else {
                        return .failed
                    }
                    let fallbackMs = (endUptime - startUptime) * 1000
                    let rtt = endToEndRTTMs(snap.timings, fallback: fallbackMs)
                    return .succeeded(statusCode: http.statusCode, rttMs: rtt)
                } else {
                    if snap.cancelledAfterHeaders, !snap.rejectedRedirect, let http = snap.headerResponse {
                        let headerEnd = snap.headerReceivedUptime ?? endUptime
                        let fallbackMs = (headerEnd - startUptime) * 1000
                        let rtt = endToEndRTTMs(snap.timings, fallback: fallbackMs)
                        return .succeeded(statusCode: http.statusCode, rttMs: rtt)
                    }
                    return .failed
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
            return .failed
        }
    }

    public func discardPendingInterval() {
        for key in intervals.keys {
            intervals[key]?.reset()
        }
    }

    public func probe(
        sites: [ProbeSite],
        proxy: ProxyMode,
        refresh: Bool = false,
        wake: Bool = false
    ) async -> [SiteReading] {
        let startedAt = clock()
        let staleGap = lastProbeAt.map { startedAt.timeIntervalSince($0) > 30 || startedAt < $0 } ?? false
        if wake || staleGap {
            trackers.removeAll(keepingCapacity: true)
            intervals.removeAll(keepingCapacity: true)
            contexts.removeAll(keepingCapacity: true)
        }

        let activeIDs = Set(sites.filter(\.isEnabled).map(\.id))
        trackers = trackers.filter { activeIDs.contains($0.key) }
        intervals = intervals.filter { activeIDs.contains($0.key) }
        contexts = contexts.filter { activeIDs.contains($0.key) }

        let systemProxies = proxySettingsReader()
        var plansByID: [String: HTTPProbePlan] = [:]
        for site in sites where site.isEnabled {
            let plan = Self.buildProbePlan(for: site, proxyMode: proxy, systemProxies: systemProxies)
            plansByID[site.id] = plan
            let sig = SiteContextKey(
                url: site.url,
                routePolicy: site.routePolicy,
                proxySignature: plan.targetDescription
            )
            if contexts[site.id] != sig {
                contexts[site.id] = sig
                trackers[site.id] = SiteHealthTracker(
                    capacity: 30,
                    latencyLimitMs: site.routePolicy.latencyLimitMs
                )
                intervals[site.id] = IntervalBuffer()
            } else {
                trackers[site.id]?.latencyLimitMs = site.routePolicy.latencyLimitMs
            }
        }

        let runner = executor
        let sampledRTTs = await withTaskGroup(of: (String, Double?).self, returning: [String: Double?].self) { group in
            for (siteID, plan) in plansByID {
                group.addTask {
                    if plan.invalidReason != nil {
                        return (siteID, nil)
                    }
                    return (siteID, await runner(plan))
                }
            }
            var collected: [String: Double?] = [:]
            for await (siteID, rtt) in group {
                collected[siteID] = rtt
            }
            return collected
        }

        var output: [SiteReading] = []
        output.reserveCapacity(sites.count)
        for site in sites {
            guard site.isEnabled, let plan = plansByID[site.id] else {
                output.append(SiteReading(site: site, target: "已停用", measurement: nil))
                continue
            }
            let rtt = sampledRTTs[site.id] ?? nil
            var tracker = trackers[site.id] ?? SiteHealthTracker(
                capacity: 30,
                latencyLimitMs: site.routePolicy.latencyLimitMs
            )
            let measurement = tracker.append([rtt])
            trackers[site.id] = tracker

            var interval = intervals[site.id] ?? IntervalBuffer()
            interval.append([rtt])
            intervals[site.id] = interval

            output.append(SiteReading(site: site, target: plan.targetDescription, measurement: measurement))
        }

        latestReadings = output
        lastProbeAt = clock()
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
