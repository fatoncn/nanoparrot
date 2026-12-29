import XCTest
@testable import NanoParrotCore

final class AnimationTests: XCTestCase {
    func testBusyAlertsKeepNoddingAndPreempt() {
        let cases: [(SystemAlert, Severity)] = [
            (.cpuSustained(97), .warning),
            (.cpuSustained(97, thermallyThrottled: true), .critical),
            (.memoryCritical, .critical)
        ]
        for (alert, expected) in cases {
            var animator = NodAnimator(now: 100)
            XCTAssertTrue(animator.setSeverity(.healthy))
            _ = animator.advance(now: 100, cpu: 0)
            let shown = animator.frame

            // 切到告警只换表情，点头位置不变；重复同步不再换图。
            let severity = NetworkVerdict([:], system: alert).severity
            XCTAssertEqual(severity, expected)
            XCTAssertTrue(animator.setSeverity(severity))
            XCTAssertFalse(animator.setSeverity(severity))
            XCTAssertEqual(animator.frame, shown)

            // 1 FPS 的长等待在告警态下同样被满载立即抢占。
            XCTAssertEqual(animator.preempt(now: 100.1, cpu: 100), 0)

            // 满载按 30 FPS 走完整 6 帧，且越过眨眼时刻也不眨眼。
            var now = 200.0
            var seen: [Int] = []
            for _ in 0..<6 {
                let delay = animator.advance(now: now, cpu: 100)
                XCTAssertEqual(delay, 1.0 / 30, accuracy: 0.0001)
                XCTAssertFalse(animator.showingBlink)
                seen.append(animator.frame)
                now += delay
            }
            XCTAssertEqual(Set(seen), Set(0..<6))
        }
    }

    func testPreemptionReschedulesPendingFrameOnce() throws {
        var animator = NodAnimator(now: 0)
        _ = animator.setSeverity(.critical)
        XCTAssertEqual(animator.advance(now: 1, cpu: 0), 1, accuracy: 0.0001)
        let interval = 1 / SystemMetrics.fps(cpu: 10)
        XCTAssertEqual(try XCTUnwrap(animator.preempt(now: 1.1, cpu: 10)), interval - 0.1, accuracy: 0.0001)
        // 已按新节奏排好，同负载或降载都不再重排。
        XCTAssertNil(animator.preempt(now: 1.11, cpu: 10))
        XCTAssertNil(animator.preempt(now: 1.11, cpu: 0))
    }

    /// 健康态并停在指定帧；`now` 不推进，定时眨眼不会触发。
    private func healthyAnimator(at frame: Int) -> NodAnimator {
        var animator = NodAnimator(now: 0)
        _ = animator.setSeverity(.healthy)
        while animator.frame != frame { _ = animator.advance(now: 0, cpu: 0) }
        return animator
    }

    func testBlinkWaitsForFrameZeroAndCoversOneFullNod() {
        for start in 0..<6 {
            for (cpu, blinkFPS) in [(0.0, 10.0), (100, 30)] {
                var animator = healthyAnimator(at: start)
                let normalFPS = SystemMetrics.fps(cpu: cpu)
                animator.requestBlink()
                XCTAssertTrue(animator.blinkPending)
                XCTAssertFalse(animator.showingBlink, "请求后不立即闭眼，start=\(start)")

                // 等待期间照常睁眼点头，帧率不变。
                while animator.frame != 5 {
                    XCTAssertEqual(animator.advance(now: 0, cpu: cpu), 1 / normalFPS, accuracy: 0.0001)
                    XCTAssertFalse(animator.showingBlink)
                }

                var seen: [Int] = []
                var closed = 0.0
                for _ in 0..<6 {
                    closed += animator.advance(now: 0, cpu: cpu)
                    XCTAssertTrue(animator.showingBlink)
                    XCTAssertEqual(animator.effectiveFPS(cpu: cpu), blinkFPS, accuracy: 0.0001)
                    animator.requestBlink()
                    XCTAssertFalse(animator.blinkPending, "眨眼期间不再累积")
                    seen.append(animator.frame)
                }
                XCTAssertEqual(seen, Array(0..<6))
                XCTAssertEqual(closed, 6 / blinkFPS, accuracy: 0.0001)

                XCTAssertEqual(animator.advance(now: 0, cpu: cpu), 1 / normalFPS, accuracy: 0.0001)
                XCTAssertEqual(animator.frame, 0)
                XCTAssertFalse(animator.showingBlink)
            }
        }
    }

    func testBlinkTimerFiresEveryFiveToTenSeconds() {
        for cpu in [0.0, 100] {
            var animator = NodAnimator(now: 0)
            _ = animator.setSeverity(.healthy)
            var now = 0.0
            var starts: [Double] = []
            var wasBlinking = false
            while now < 300 {
                let delay = animator.advance(now: now, cpu: cpu)
                if animator.showingBlink, !wasBlinking {
                    XCTAssertEqual(animator.frame, 0)
                    starts.append(now)
                }
                wasBlinking = animator.showingBlink
                now += delay
            }
            XCTAssertGreaterThanOrEqual(starts.first ?? 0, 5)
            // 到点后最多再等一整轮点头（外加一帧）才轮到第 0 帧。
            let wait = 7 / SystemMetrics.fps(cpu: cpu)
            for (previous, next) in zip(starts, starts.dropFirst()) {
                XCTAssertTrue((5...(10 + wait)).contains(next - previous), "间隔 \(next - previous) cpu=\(cpu)")
            }
            XCTAssertGreaterThan(starts.count, 15)
        }
    }

    func testAlertCancelsBlink() {
        for severity in [Severity.warning, .critical] {
            // 等待中的眨眼被清零，恢复健康后也不会补眨。
            var waiting = healthyAnimator(at: 2)
            waiting.requestBlink()
            XCTAssertTrue(waiting.setSeverity(severity))
            XCTAssertFalse(waiting.blinkPending)
            waiting.requestBlink()
            XCTAssertFalse(waiting.blinkPending, "告警态忽略眨眼请求")
            XCTAssertTrue(waiting.setSeverity(.healthy))
            for _ in 0..<12 {
                _ = waiting.advance(now: 0, cpu: 0)
                XCTAssertFalse(waiting.showingBlink)
            }

            // 进行中的眨眼立即结束，保留当前点头位置并恢复原帧率。
            var blinking = healthyAnimator(at: 5)
            blinking.requestBlink()
            for _ in 0..<3 { _ = blinking.advance(now: 0, cpu: 0) }
            XCTAssertTrue(blinking.showingBlink)
            XCTAssertTrue(blinking.setSeverity(severity))
            XCTAssertFalse(blinking.showingBlink)
            XCTAssertEqual(blinking.frame, 2)
            XCTAssertEqual(blinking.effectiveFPS(cpu: 0), 1, accuracy: 0.0001)
            for step in 0..<12 {
                XCTAssertEqual(blinking.advance(now: 100 + Double(step), cpu: 0), 1, accuracy: 0.0001)
                XCTAssertFalse(blinking.showingBlink)
            }
        }
    }

    func testLoadSpikeSpeedsUpBlinkWithoutSkippingFrames() throws {
        var animator = healthyAnimator(at: 5)
        animator.requestBlink()
        XCTAssertEqual(animator.advance(now: 1, cpu: 0), 0.1, accuracy: 0.0001)
        // 低于下限的负载变化不重排。
        XCTAssertNil(animator.preempt(now: 1.01, cpu: 10))
        XCTAssertEqual(try XCTUnwrap(animator.preempt(now: 1.01, cpu: 100)), 1.0 / 30 - 0.01, accuracy: 0.0001)
        XCTAssertTrue(animator.showingBlink)
        XCTAssertEqual(animator.frame, 0)
    }
}
