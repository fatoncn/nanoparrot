import Foundation

public enum Layer: Int, CaseIterable, Sendable {
    case gateway, direct, proxy

    public var name: String { ["内网网关", "直连宽带", "代理出口"][rawValue] }
    public var label: String { ["内网", "宽带", "代理"][rawValue] }
    public var chartMinScale: Double { [40, 90, 450][rawValue] }
    public var warningLimit: Double { limit }
    var limit: Double { [80, 180, 900][rawValue] }
}

public struct Measurement: Sendable, Equatable {
    public let avgLatencyMs: Double?
    public let jitterMs: Double?
    public let loss: Double
    public let disconnected: Bool

    init(avg: Double? = nil, jitter: Double? = nil, loss: Double = 100, disconnected: Bool? = nil) {
        avgLatencyMs = avg
        jitterMs = jitter
        self.loss = loss
        self.disconnected = disconnected ?? (loss == 100 || avg == nil)
    }
}

public enum Reading: Sendable, Equatable {
    case notConfigured, disabled
    case active(String, Measurement)

    public var target: String {
        switch self {
        case .notConfigured: "未开启系统代理"
        case .disabled: "已关闭"
        case .active(let target, _): target
        }
    }

    public var measurement: Measurement? {
        if case .active(_, let value) = self { return value }
        return nil
    }
}

public typealias Samples = [Layer: Reading]

public enum Severity: Sendable { case healthy, warning, critical }

public enum SystemAlert: Sendable, Equatable {
    case memoryCritical
    case cpuSustained(Double)
}

public struct SystemAlertTracker: Sendable, Equatable {
    private var criticalMemoryStreak = 0
    private var cpuSamples: [Double] = []
    private var cpuAlertActive = false

    public init() {}

    public mutating func reset() {
        criticalMemoryStreak = 0
        cpuSamples.removeAll(keepingCapacity: true)
        cpuAlertActive = false
    }

    @discardableResult
    public mutating func update(cpu: Double?, memoryPressure: Int) -> SystemAlert? {
        if memoryPressure >= 4 {
            criticalMemoryStreak += 1
        } else {
            criticalMemoryStreak = 0
        }

        if let cpu {
            cpuSamples.append(min(100, max(0, cpu)))
            if cpuSamples.count > 30 {
                cpuSamples.removeFirst(cpuSamples.count - 30)
            }
            let avg30 = cpuSamples.reduce(0, +) / Double(cpuSamples.count)
            let recent5 = cpuSamples.suffix(5)
            let avg5 = recent5.reduce(0, +) / Double(recent5.count)
            if !cpuAlertActive {
                if cpuSamples.count == 30 && avg30 >= 92 && recent5.count == 5 && avg5 >= 85 {
                    cpuAlertActive = true
                }
            } else if avg30 < 85 || (recent5.count == 5 && avg5 < 75) {
                cpuAlertActive = false
            }
        }

        if criticalMemoryStreak >= 5 {
            return .memoryCritical
        }
        if cpuAlertActive, !cpuSamples.isEmpty {
            let avg30 = cpuSamples.reduce(0, +) / Double(cpuSamples.count)
            return .cpuSustained(avg30)
        }
        return nil
    }
}

public struct NetworkVerdict: Sendable, Equatable {
    public let severity: Severity
    public let alert: String
    public let detail: String
    public let culprit: Layer?

    public init(_ samples: Samples, system: SystemAlert? = nil) {
        for layer in Layer.allCases {
            guard let m = samples[layer]?.measurement, m.disconnected else { continue }
            severity = .critical
            alert = "\(layer.label)断"
            detail = "\(layer.label)断开"
            culprit = layer
            return
        }
        if case .memoryCritical = system {
            severity = .critical
            alert = "内存"
            detail = "内存压力严重"
            culprit = nil
            return
        }
        if case .cpuSustained(let avg) = system {
            severity = .warning
            alert = "CPU"
            detail = "CPU 持续满载 \(Int(avg.rounded()))%"
            culprit = nil
            return
        }
        for layer in Layer.allCases {
            guard let m = samples[layer]?.measurement else { continue }
            if m.loss >= 20 {
                severity = .warning
                alert = layer.label
                detail = "\(layer.label)丢包 \(Int(m.loss.rounded()))%"
                culprit = layer
                return
            }
            if let ms = m.avgLatencyMs, ms >= layer.limit {
                severity = .warning
                alert = layer.label
                detail = "\(layer.label)延迟 \(Int(ms.rounded()))ms"
                culprit = layer
                return
            }
        }
        severity = .healthy
        alert = ""
        detail = ""
        culprit = nil
    }
}

public enum DisplayMode: String, CaseIterable {
    case iconOnlyAlertOnIssue, iconAndLatency, iconLatencyAndSpeed

    public var name: String {
        switch self {
        case .iconOnlyAlertOnIssue: "仅异常"
        case .iconAndLatency: "延迟"
        case .iconLatencyAndSpeed: "延迟+网速"
        }
    }

    public func title(_ samples: Samples, download: Double, system: SystemAlert? = nil) -> String {
        let verdict = NetworkVerdict(samples, system: system)
        guard verdict.severity == .healthy, self != .iconOnlyAlertOnIssue else { return verdict.alert }
        let times = [Layer.direct, .proxy].compactMap { samples[$0]?.measurement?.avgLatencyMs }
        guard !times.isEmpty else { return "" }
        let latency = times.map { String(Int($0.rounded())) }.joined(separator: "/") + "ms"
        return self == .iconAndLatency ? latency : latency + " ↓" + Self.speed(download)
    }

    public static func speed(_ bytes: Double) -> String {
        for (scale, suffix) in [(1e9, "G"), (1e6, "M"), (1e3, "K")] where bytes >= scale {
            return String(format: "%.1f", bytes / scale) + suffix
        }
        return "\(Int(bytes))B"
    }
}
