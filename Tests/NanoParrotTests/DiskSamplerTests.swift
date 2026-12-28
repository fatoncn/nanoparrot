import XCTest
@testable import NanoParrotCore

final class DiskSamplerTests: XCTestCase {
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
        let sampler = DiskSampler { probe.read() }
        let first = expectation(description: "first")
        var metrics = SystemMetrics()

        XCTAssertTrue(sampler.refresh(ifOlderThan: 0) { snapshot in
            XCTAssertTrue(Thread.isMainThread)
            metrics.applyDisk(snapshot)
            first.fulfill()
        })
        // 首次读取卡住期间的请求全部被丢弃，主线程不等待。
        for _ in 0..<200 {
            XCTAssertFalse(sampler.refresh(ifOlderThan: 0) { _ in XCTFail("Queued while in flight") })
        }
        XCTAssertEqual(metrics.diskTotal, 0)
        probe.gate.signal()
        await fulfillment(of: [first], timeout: 10)
        XCTAssertEqual(probe.threads, [false])
        XCTAssertEqual(metrics.diskUsed, 40)
        XCTAssertEqual(metrics.diskPurgeable, 10)

        // 未到间隔不采样；到期后可以再次采样。
        XCTAssertFalse(sampler.refresh(ifOlderThan: 3600) { _ in XCTFail("Too early") })
        let second = expectation(description: "second")
        probe.gate.signal()
        XCTAssertTrue(sampler.refresh(ifOlderThan: 0) { _ in second.fulfill() })
        await fulfillment(of: [second], timeout: 10)
        XCTAssertEqual(probe.threads, [false, false])

        // 读取失败保留上一次的值。
        metrics.applyDisk(DiskSnapshot())
        XCTAssertEqual(metrics.diskTotal, 100)
    }
}
