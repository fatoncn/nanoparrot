import Foundation

public enum Layer: Int, CaseIterable, Sendable {
    case gateway, direct, proxy

    public var name: String { ["内网网关", "直连宽带", "代理出口"][rawValue] }
    public var chartMinScale: Double { [40, 90, 450][rawValue] }
    public var warningLimit: Double { limit }
    var label: String { ["Wi-Fi", "宽带", "代理"][rawValue] }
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

public struct NetworkVerdict {
    public let severity: Severity
    public let alert: String

    public init(_ samples: Samples) {
        for layer in Layer.allCases {
            guard let m = samples[layer]?.measurement else { continue }
            let reason: String
            if m.disconnected {
                reason = layer == .gateway ? " 断" : "断"
            } else if m.loss >= 20 {
                reason = " \(Int(m.loss.rounded()))%"
            } else if let ms = m.avgLatencyMs, ms >= layer.limit {
                reason = " \(Int(ms.rounded()))ms"
            } else {
                continue
            }
            severity = m.disconnected ? .critical : .warning
            alert = layer.label + reason
            return
        }
        severity = .healthy
        alert = ""
    }
}

public enum DisplayMode: String, CaseIterable {
    case iconOnlyAlertOnIssue, iconAndLatency, iconLatencyAndSpeed

    public var name: String {
        switch self {
        case .iconOnlyAlertOnIssue: "仅异常时提示"
        case .iconAndLatency: "延迟"
        case .iconLatencyAndSpeed: "延迟与网速"
        }
    }

    public func title(_ samples: Samples, download: Double) -> String {
        let verdict = NetworkVerdict(samples)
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
