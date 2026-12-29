import Darwin
import Foundation

public struct GatewayProbeResult: Sendable, Equatable {
    public let reading: GatewayReading
    /// 到达落库周期时的区间汇总；没有实际探测时为空。
    public let history: Measurement?
}

/// 自动识别默认 IPv4 网关并用 ICMP 探测。与 HTTP 站点互不等待。
public actor GatewayProber {
    private let clock: @Sendable () -> Date
    private let fetchRoute: @Sendable () async -> String
    private let pingOne: @Sendable (String) async -> Double?
    private var address: String?
    private var lastRouteAt: Date?
    private var lastProbeAt: Date?
    private var lastRecordAt: Date?
    private var generation = 0
    private var tracker = SiteHealthTracker(capacity: 30, latencyLimitMs: GatewayReading.latencyLimitMs)
    private var interval = IntervalBuffer()

    public init() {
        self.init(
            now: { Date() },
            fetchRoute: { await Self.run("/sbin/route", ["-n", "get", "default"]) },
            pingOne: { Self.parsePing(await Self.run("/sbin/ping", ["-n", "-q", "-c", "1", "-W", "800", $0])) }
        )
    }

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        fetchRoute: @escaping @Sendable () async -> String,
        pingOne: @escaping @Sendable (String) async -> Double?
    ) {
        clock = now
        self.fetchRoute = fetchRoute
        self.pingOne = pingOne
    }

    /// 返回 `nil` 表示结果已过期：被更新的一次探测取代、被取消，或期间发生睡眠与时钟回退。
    public func probe(manual: Bool = false, wake: Bool = false) async -> GatewayProbeResult? {
        generation &+= 1
        let current = generation
        let startedAt = clock()
        let isGap = lastProbeAt.map { startedAt.timeIntervalSince($0) > 30 || startedAt < $0 } ?? false
        if wake || isGap { resetWindow() }
        let force = manual || wake || isGap

        let routeExpired = lastRouteAt.map { startedAt.timeIntervalSince($0) >= 60 || startedAt < $0 } ?? true
        if force || address == nil || routeExpired {
            let resolved = Self.parseRoute(await fetchRoute())
            guard current == generation, !Task.isCancelled else { return nil }
            lastRouteAt = startedAt
            if resolved != address {
                address = resolved
                resetWindow()
            }
        }
        guard let address else {
            lastProbeAt = clock()
            return GatewayProbeResult(reading: .noRoute, history: nil)
        }

        var attempts: [Double?] = []
        for _ in 0..<(force || tracker.isEmpty ? 3 : 1) {
            attempts.append(await pingOne(address))
            guard current == generation, !Task.isCancelled else { return nil }
        }
        let finishedAt = clock()
        if NetworkProber.isProbeInterruptedBySleep(
            generation: current, currentGeneration: generation, wake: false, startedAt: startedAt, now: finishedAt
        ) {
            resetWindow()
            return nil
        }
        lastProbeAt = finishedAt

        let live = tracker.append(attempts)
        interval.append(attempts)
        var history: Measurement?
        if NetworkProber.shouldRecordHistory(
            manual: manual, wake: wake, hasRecordedInitial: lastRecordAt != nil,
            now: finishedAt, lastRecordAt: lastRecordAt ?? .distantPast
        ) {
            history = interval.drain(fallbackSeverity: live.severity)
            lastRecordAt = finishedAt
        }
        return GatewayProbeResult(
            reading: GatewayReading(state: .active(address: address), measurement: live), history: history
        )
    }

    private func resetWindow() {
        tracker.reset()
        interval.reset()
        lastRecordAt = nil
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

    /// 解析 `round-trip min/avg/max/stddev = …` 中的平均值；无应答时为空。
    static func parsePing(_ output: String) -> Double? {
        guard let line = output.split(separator: "\n").first(where: { $0.contains("round-trip") }),
              let values = line.split(separator: "=").last?.split(whereSeparator: \.isWhitespace).first else { return nil }
        let numbers = values.split(separator: "/").map { Double($0) }
        guard numbers.count == 4, let average = numbers[1], average.isFinite, average >= 0 else { return nil }
        return average
    }

    /// 两个命令输出都很小；等待子进程放在全局队列，不占用并发线程池。
    private static func run(_ path: String, _ arguments: [String]) async -> String {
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
                } catch {
                    NSLog("module=NanoParrot component=gateway operation=%@ status=launch_failed", path)
                    continuation.resume(returning: "")
                    return
                }
                if ended.wait(timeout: .now() + 6) == .timedOut, task.isRunning {
                    NSLog("module=NanoParrot component=gateway operation=%@ status=timeout", path)
                    kill(task.processIdentifier, SIGKILL)
                }
                task.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }
}
