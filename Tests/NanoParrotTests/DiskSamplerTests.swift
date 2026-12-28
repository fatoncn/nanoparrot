import XCTest
@testable import NanoParrotCore

final class DiskSamplerTests: XCTestCase {
    @MainActor
    private final class MetricsBox { var metrics = SystemMetrics() }

    @MainActor
    func testSlowDiskNeverQueuesMoreReads() async {
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []
            let gate = DispatchSemaphore(value: 0)
            var threads: [Bool] { lock.withLock { values } }
            func read() -> DiskSnapshot {
                lock.withLock { values.append(Thread.isMainThread) }
                gate.wait()
                return DiskSnapshot(used: 40, available: 60, strictAvailable: 50, total: 100, externalVolumes: [])
            }
        }
        let probe = Probe()
        let sampler = DiskSampler(read: { probe.read() })
        let first = expectation(description: "first")
        let box = MetricsBox()

        XCTAssertTrue(sampler.refresh(ifOlderThan: 0) { snapshot in
            XCTAssertTrue(Thread.isMainThread)
            box.metrics.applyDisk(snapshot)
            first.fulfill()
        })
        // 首次读取卡住期间的请求全部被丢弃，主线程不等待。
        for _ in 0..<200 {
            XCTAssertFalse(sampler.refresh(ifOlderThan: 0) { _ in XCTFail("Queued while in flight") })
        }
        XCTAssertEqual(box.metrics.diskTotal, 0)
        probe.gate.signal()
        await fulfillment(of: [first], timeout: 10)
        XCTAssertEqual(probe.threads, [false])
        XCTAssertEqual(box.metrics.diskUsed, 40)
        XCTAssertEqual(box.metrics.diskPurgeable, 10)

        // 未到间隔不采样；到期后可以再次采样。
        XCTAssertFalse(sampler.refresh(ifOlderThan: 3600) { _ in XCTFail("Too early") })
        let second = expectation(description: "second")
        probe.gate.signal()
        XCTAssertTrue(sampler.refresh(ifOlderThan: 0) { _ in second.fulfill() })
        await fulfillment(of: [second], timeout: 10)
        XCTAssertEqual(probe.threads, [false, false])

        // 读取失败保留上一次的值。
        box.metrics.applyDisk(DiskSnapshot())
        XCTAssertEqual(box.metrics.diskTotal, 100)
    }

    @MainActor
    func testCooldownStartsWhenSlowReadFinishes() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 100.0
            var now: TimeInterval {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let clock = Clock()
        // 首次读取耗时 18 秒，超过 15 秒的采样间隔。
        let sampler = DiskSampler(clock: { clock.now }) {
            clock.now += 18
            return DiskSnapshot(used: 40, available: 60, strictAvailable: 50, total: 100, externalVolumes: [])
        }
        let first = expectation(description: "first")
        XCTAssertTrue(sampler.refresh(ifOlderThan: 15) { _ in first.fulfill() })
        await fulfillment(of: [first], timeout: 10)
        XCTAssertEqual(clock.now, 118)
        XCTAssertFalse(sampler.refresh(ifOlderThan: 15) { _ in XCTFail("Back-to-back read") })
        clock.now = 132.9
        XCTAssertFalse(sampler.refresh(ifOlderThan: 15) { _ in XCTFail("Still cooling down") })
        clock.now = 133
        let second = expectation(description: "second")
        XCTAssertTrue(sampler.refresh(ifOlderThan: 15) { _ in second.fulfill() })
        await fulfillment(of: [second], timeout: 10)
    }

    func testLogThrottleReportsEdgesAndSummaries() {
        var throttle = DiskLogThrottle()
        XCTAssertNil(throttle.record(.succeeded, durationMs: 5))
        XCTAssertEqual(throttle.record(.failed, durationMs: 7), "status=failed consecutive=1 duration_ms=7")
        let repeated = (2...45).compactMap { _ in throttle.record(.failed, durationMs: 7) }
        XCTAssertEqual(repeated, [
            "status=failed consecutive=20 duration_ms=7", "status=failed consecutive=40 duration_ms=7"
        ])
        XCTAssertEqual(throttle.record(.slow, durationMs: 1200),
                       "status=slow consecutive=1 duration_ms=1200 previous=failed previous_count=45")
        XCTAssertEqual(throttle.record(.succeeded, durationMs: 5),
                       "status=succeeded consecutive=1 duration_ms=5 previous=slow previous_count=1")
        XCTAssertNil(throttle.record(.succeeded, durationMs: 5))
        XCTAssertEqual(throttle.record(.failed, durationMs: 9), "status=failed consecutive=1 duration_ms=9")
    }
}
