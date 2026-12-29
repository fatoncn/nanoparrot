import Foundation

/// 点头动画的纯状态机：所有告警级别都持续推进 6 帧，只有健康态会眨眼。
/// 眨眼以整轮点头为单位：到点后等到第 0 帧才开始，闭眼走完 6 帧，回到第 0 帧睁眼。
/// `now` 一律为单调时间（`ProcessInfo.systemUptime`），不受系统改时间影响。
public struct NodAnimator: Sendable {
    /// 眨眼轮的帧率下限：空闲 1 FPS 时也只闭眼约 0.6 秒。
    static let minimumBlinkFPS = 10.0

    public private(set) var severity: Severity?
    public private(set) var frame = 0
    public private(set) var showingBlink = false
    private(set) var blinkPending = false
    private var nextBlink: TimeInterval
    private var lastFrameAt = -TimeInterval.infinity
    private var nextFrameAt = -TimeInterval.infinity

    public init(now: TimeInterval) {
        nextBlink = now + .random(in: 5...10)
    }

    /// 切换表情但保留当前点头位置；返回是否需要立即换图。
    public mutating func setSeverity(_ updated: Severity) -> Bool {
        guard updated != severity else { return false }
        severity = updated
        showingBlink = false
        blinkPending = false
        return true
    }

    /// 预约一轮眨眼，下次步进到第 0 帧时开始；告警态和正在眨眼时忽略。
    public mutating func requestBlink() {
        guard severity == .healthy, !showingBlink else { return }
        blinkPending = true
    }

    /// 当前应有的帧率：随负载变化，眨眼轮期间不低于下限。
    public func effectiveFPS(cpu: Double) -> Double {
        let target = SystemMetrics.fps(cpu: cpu)
        return showingBlink ? max(target, Self.minimumBlinkFPS) : target
    }

    /// 推进一帧，返回距下一帧的秒数。
    public mutating func advance(now: TimeInterval, cpu: Double) -> TimeInterval {
        if now >= nextBlink { requestBlink() }
        frame = (frame + 1) % SystemMetrics.nodFrameCount
        if frame == 0 {
            showingBlink = blinkPending
            blinkPending = false
            // 从开始眨眼起算下一次，避免低帧率下等待第 0 帧时又攒出一次。
            if showingBlink { nextBlink = now + .random(in: 5...10) }
        }
        let delay = 1 / effectiveFPS(cpu: cpu)
        lastFrameAt = now
        nextFrameAt = now + delay
        return delay
    }

    /// 负载升高、下一帧应提前时返回新的等待秒数（`0` 表示立即换帧），否则返回 `nil`。
    public mutating func preempt(now: TimeInterval, cpu: Double) -> TimeInterval? {
        guard let delay = SystemMetrics.preemptedDelay(
            elapsed: now - lastFrameAt,
            remaining: nextFrameAt - now,
            targetInterval: 1 / effectiveFPS(cpu: cpu)
        ) else { return nil }
        nextFrameAt = now + delay
        return delay
    }
}
