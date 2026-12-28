import Foundation

/// 点头动画的纯状态机：所有告警级别都持续推进 6 帧，只有健康态会眨眼。
/// `now` 一律为单调时间（`ProcessInfo.systemUptime`），不受系统改时间影响。
public struct NodAnimator: Sendable {
    public private(set) var severity: Severity?
    public private(set) var frame = 0
    public private(set) var showingBlink = false
    private var nextBlink: TimeInterval
    private var lastFrameAt = -TimeInterval.infinity
    private var nextFrameAt = -TimeInterval.infinity

    public init(now: TimeInterval) {
        nextBlink = now + 5
    }

    /// 切换表情但保留当前点头位置；返回是否需要立即换图。
    public mutating func setSeverity(_ updated: Severity) -> Bool {
        guard updated != severity else { return false }
        severity = updated
        showingBlink = false
        return true
    }

    /// 推进一帧，返回距下一帧的秒数。
    public mutating func advance(now: TimeInterval, cpu: Double) -> TimeInterval {
        showingBlink = severity == .healthy && now >= nextBlink
        if showingBlink { nextBlink = now + .random(in: 5...10) }
        else { frame = (frame + 1) % SystemMetrics.nodFrameCount }
        let delay = showingBlink ? 0.11 : 1 / SystemMetrics.fps(cpu: cpu)
        lastFrameAt = now
        nextFrameAt = now + delay
        return delay
    }

    /// 负载升高、下一帧应提前时返回新的等待秒数（`0` 表示立即换帧），否则返回 `nil`。
    public mutating func preempt(now: TimeInterval, cpu: Double) -> TimeInterval? {
        guard !showingBlink, let delay = SystemMetrics.preemptedDelay(
            elapsed: now - lastFrameAt,
            remaining: nextFrameAt - now,
            targetInterval: 1 / SystemMetrics.fps(cpu: cpu)
        ) else { return nil }
        nextFrameAt = now + delay
        return delay
    }
}
