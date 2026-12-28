import XCTest
@testable import NanoParrotCore

final class AnimationTests: XCTestCase {
    func testBusyAlertsKeepNoddingAndPreempt() {
        for (alert, expected) in [(SystemAlert.cpuSustained(97), Severity.warning), (.memoryCritical, .critical)] {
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

    func testAlertCancelsBlink() {
        var animator = NodAnimator(now: 0)
        _ = animator.setSeverity(.healthy)
        XCTAssertEqual(animator.advance(now: 5, cpu: 50), 0.11, accuracy: 0.0001)
        XCTAssertTrue(animator.showingBlink)
        XCTAssertNil(animator.preempt(now: 5.01, cpu: 100))
        XCTAssertTrue(animator.setSeverity(.warning))
        XCTAssertFalse(animator.showingBlink)
        XCTAssertNotNil(animator.preempt(now: 5.02, cpu: 100))
    }
}
