import Foundation

public struct DiskSnapshot: Sendable, Equatable {
    public var used: UInt64 = 0
    public var available: UInt64 = 0
    public var strictAvailable: UInt64 = 0
    /// `0` 表示内置盘读取失败。
    public var total: UInt64 = 0
    /// `nil` 表示无法枚举已挂载卷。
    public var externalVolumes: [VolumeUsage]?

    /// 会触发 `CacheDelete` 同步 IPC，可能耗时较长，不要在主线程调用。
    public static func read() -> DiskSnapshot {
        var snapshot = DiskSnapshot()
        var root = URL(fileURLWithPath: "/")
        root.removeAllCachedResourceValues()
        if let values = try? root.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            let total = UInt64(max(0, values.volumeTotalCapacity ?? 0))
            let strictRaw = UInt64(max(0, values.volumeAvailableCapacity ?? 0))
            let availRaw = values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)
            let available = min(total, UInt64(max(0, availRaw)))
            let strict = min(available, strictRaw)
            let used = total > available ? total - available : 0
            if total > 0 {
                snapshot.total = total
                snapshot.available = available
                snapshot.strictAvailable = strict
                snapshot.used = used
            }
        }

        let idKeys: [URLResourceKey] = [
            .volumeNameKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey,
            .volumeIsInternalKey, .volumeIsBrowsableKey
        ]
        let capKeys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: idKeys,
            options: [.skipHiddenVolumes]
        ) else { return snapshot }
        var vols: [VolumeUsage] = []
        let idKeySet = Set(idKeys)
        for url in urls {
            guard let id = try? url.resourceValues(forKeys: idKeySet),
                  id.volumeIsLocal == true,
                  id.volumeIsRootFileSystem != true,
                  id.volumeIsInternal == false,
                  id.volumeIsBrowsable != false,
                  let cap = try? url.resourceValues(forKeys: capKeys) else { continue }
            let total = UInt64(max(0, cap.volumeTotalCapacity ?? 0))
            guard total > 0 else { continue }
            let availRaw = cap.volumeAvailableCapacityForImportantUsage ?? Int64(cap.volumeAvailableCapacity ?? 0)
            let avail = min(total, UInt64(max(0, availRaw)))
            let used = total > avail ? total - avail : 0
            let name = (id.volumeName?.isEmpty == false) ? id.volumeName! : url.lastPathComponent
            vols.append(VolumeUsage(
                path: url.path,
                name: name,
                used: used,
                available: avail,
                total: total,
                usage: min(1, max(0, Double(used) / Double(total)))
            ))
        }
        snapshot.externalVolumes = vols.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return snapshot
    }
}

/// 磁盘采样日志节流：状态变化立即记一条，同一异常持续时每 20 次汇总一条，恢复时附上累计次数。
struct DiskLogThrottle {
    enum Status: String { case succeeded, slow, failed }

    static let summaryInterval = 20
    private var status = Status.succeeded
    private var consecutive = 0

    /// 返回需要写入的日志字段；`nil` 表示本次只计数。
    mutating func record(_ updated: Status, durationMs: Int) -> String? {
        let (previous, count) = (status, consecutive)
        consecutive = updated == previous ? count + 1 : 1
        status = updated
        var fields = "status=\(updated.rawValue) consecutive=\(consecutive) duration_ms=\(durationMs)"
        if updated != previous {
            if previous != .succeeded { fields += " previous=\(previous.rawValue) previous_count=\(count)" }
            return fields
        }
        return updated != .succeeded && consecutive % Self.summaryInterval == 0 ? fields : nil
    }
}

/// 在后台串行队列读取磁盘容量，主线程交付结果；上一次未完成时不再排新任务。
@MainActor
public final class DiskSampler {
    private let queue = DispatchQueue(
        label: "com.fatoncn.nanoparrot.disk", qos: .utility, autoreleaseFrequency: .workItem
    )
    private let clock: @Sendable () -> TimeInterval
    private let read: @Sendable () -> DiskSnapshot
    private var inFlight = false
    private var lastFinishedAt = -TimeInterval.infinity
    private var logThrottle = DiskLogThrottle()

    public init(
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        read: @escaping @Sendable () -> DiskSnapshot = { DiskSnapshot.read() }
    ) {
        self.clock = clock
        self.read = read
    }

    /// 距上次采样完成不足 `age` 秒，或上次尚未完成时不采样并返回 `false`。
    @discardableResult
    public func refresh(
        ifOlderThan age: TimeInterval,
        completion: @escaping @MainActor @Sendable (DiskSnapshot) -> Void
    ) -> Bool {
        let startedAt = clock()
        guard !inFlight, startedAt - lastFinishedAt >= age else { return false }
        inFlight = true
        queue.async { [clock, read] in
            let snapshot = read()
            let duration = clock() - startedAt
            Task { @MainActor in
                self.finish(snapshot, duration: duration)
                completion(snapshot)
            }
        }
        return true
    }

    private func finish(_ snapshot: DiskSnapshot, duration: TimeInterval) {
        inFlight = false
        lastFinishedAt = clock()
        let failed = snapshot.total == 0 || snapshot.externalVolumes == nil
        let status: DiskLogThrottle.Status = failed ? .failed : (duration >= 1 ? .slow : .succeeded)
        if let fields = logThrottle.record(status, durationMs: Int(duration * 1000)) {
            NSLog("module=NanoParrot component=disk operation=sample %@", fields)
        }
    }
}
