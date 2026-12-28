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

/// 在后台串行队列读取磁盘容量，主线程交付结果；上一次未完成时不再排新任务。
@MainActor
public final class DiskSampler {
    private let queue = DispatchQueue(
        label: "com.fatoncn.nanoparrot.disk", qos: .utility, autoreleaseFrequency: .workItem
    )
    private let read: @Sendable () -> DiskSnapshot
    private var inFlight = false
    private var lastStartedAt = -TimeInterval.infinity

    public init(read: @escaping @Sendable () -> DiskSnapshot = { DiskSnapshot.read() }) {
        self.read = read
    }

    /// 距上次开始采样不足 `age` 秒，或上次尚未完成时不采样并返回 `false`。
    @discardableResult
    public func refresh(ifOlderThan age: TimeInterval, completion: @escaping @MainActor (DiskSnapshot) -> Void) -> Bool {
        let startedAt = ProcessInfo.processInfo.systemUptime
        guard !inFlight, startedAt - lastStartedAt >= age else { return false }
        inFlight = true
        lastStartedAt = startedAt
        queue.async { [read] in
            let snapshot = read()
            let duration = ProcessInfo.processInfo.systemUptime - startedAt
            if snapshot.total == 0 || snapshot.externalVolumes == nil || duration >= 1 {
                NSLog("module=NanoParrot component=disk operation=sample status=%@ duration_ms=%d",
                      snapshot.total == 0 || snapshot.externalVolumes == nil ? "failed" : "slow", Int(duration * 1000))
            }
            Task { @MainActor in
                self.inFlight = false
                completion(snapshot)
            }
        }
        return true
    }
}
