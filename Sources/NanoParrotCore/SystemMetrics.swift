import Foundation
import Darwin

public struct SystemMetrics {
    public private(set) var cpu = 0.0
    public private(set) var download = 0.0
    public private(set) var upload = 0.0
    public private(set) var memoryUsed: UInt64 = 0
    public private(set) var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    public private(set) var memoryPressure = 1
    public private(set) var diskUsed: UInt64 = 0
    public private(set) var diskAvailable: UInt64 = 0
    public private(set) var diskTotal: UInt64 = 0
    public private(set) var systemAlert: SystemAlert?
    private let wallClock: () -> Date
    private var lastWallDate: Date?
    private var previousTicks: [UInt32] = []
    private var counters: [String: (UInt32, UInt32)] = [:]
    private var timestamp = ProcessInfo.processInfo.systemUptime
    private var lastDiskSample = -Double.infinity
    private var alertTracker = SystemAlertTracker()

    public var memoryUsage: Double {
        guard memoryTotal > 0 else { return 0 }
        return min(1, max(0, Double(memoryUsed) / Double(memoryTotal)))
    }

    public var diskUsage: Double {
        guard diskTotal > 0 else { return 0 }
        return min(1, max(0, Double(diskUsed) / Double(diskTotal)))
    }

    public init() {
        wallClock = { Date() }
    }

    init(wallClock: @escaping () -> Date) {
        self.wallClock = wallClock
    }

    public mutating func resetAfterWake() {
        previousTicks.removeAll(keepingCapacity: true)
        counters.removeAll(keepingCapacity: true)
        alertTracker.reset()
        systemAlert = nil
        lastWallDate = nil
    }

    public static func fps(cpu: Double) -> Double {
        let clamped = min(100, max(0, cpu))
        return 4.0 + 16.0 * pow(clamped / 100, 0.65)
    }

    public static func formatMemory(used: UInt64, total: UInt64) -> String {
        let gib = 1_073_741_824.0
        let usedG = Double(used) / gib
        let totalG = Double(total) / gib
        let totalText = abs(totalG - totalG.rounded()) < 0.05
            ? "\(Int(totalG.rounded()))G"
            : String(format: "%.1fG", totalG)
        let pct = total > 0 ? Int((min(1, max(0, Double(used) / Double(total))) * 100).rounded()) : 0
        return String(format: "%.1f/%@ · %d%%", usedG, totalText, pct)
    }

    public static func formatDisk(used: UInt64, total: UInt64) -> String {
        let pct = total > 0 ? Int((min(1, max(0, Double(used) / Double(total))) * 100).rounded()) : 0
        if total >= 1_000_000_000_000 {
            let tb = 1_000_000_000_000.0
            let usedT = Double(used) / tb
            let totalT = Double(total) / tb
            let totalText = abs(totalT - totalT.rounded()) < 0.05
                ? "\(Int(totalT.rounded()))T"
                : String(format: "%.1fT", totalT)
            return String(format: "%.1f/%@ · %d%%", usedT, totalText, pct)
        }
        let gb = 1_000_000_000.0
        let usedG = Int((Double(used) / gb).rounded())
        let totalG = Int((Double(total) / gb).rounded())
        return "\(usedG)/\(totalG)G · \(pct)%"
    }

    public static func formatDiskAvailable(_ bytes: UInt64) -> String {
        if bytes >= 1_000_000_000_000 {
            return String(format: "%.2f TB", Double(bytes) / 1_000_000_000_000.0)
        }
        return String(format: "%.1f GB", Double(bytes) / 1_000_000_000.0)
    }

    public mutating func sample(recordAlert: Bool = true) {
        let wallNow = wallClock()
        if let prev = lastWallDate, wallNow.timeIntervalSince(prev) > 5 || wallNow < prev {
            resetAfterWake()
        }
        defer { lastWallDate = wallNow }

        var count: mach_msg_type_number_t = 0
        var processors: natural_t = 0
        var buffer: processor_info_array_t?
        var hasCPUDiff = false
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        if host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &processors, &buffer, &count) == KERN_SUCCESS,
           let buffer {
            defer {
                vm_deallocate(mach_task_self_, vm_address_t(bitPattern: buffer),
                              vm_size_t(count) * UInt(MemoryLayout<integer_t>.stride))
            }
            let ticks = UnsafeBufferPointer(start: buffer, count: Int(count)).map(UInt32.init(bitPattern:))
            if ticks.count == previousTicks.count {
                var busy = 0.0, total = 0.0
                for i in ticks.indices {
                    let delta = Double(ticks[i] &- previousTicks[i])
                    total += delta
                    if i % Int(CPU_STATE_MAX) != Int(CPU_STATE_IDLE) { busy += delta }
                }
                if total > 0 { cpu = busy / total * 100 }
                hasCPUDiff = true
            }
            previousTicks = ticks
        }

        var pageSize: vm_size_t = 0
        if host_page_size(host, &pageSize) != KERN_SUCCESS || pageSize == 0 {
            pageSize = vm_size_t(vm_kernel_page_size)
        }
        var vm = vm_statistics64()
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &vmCount)
            }
        }
        memoryTotal = ProcessInfo.processInfo.physicalMemory
        if vmResult == KERN_SUCCESS, pageSize > 0 {
            let internalPages = UInt64(vm.internal_page_count)
            let purgeablePages = UInt64(vm.purgeable_count)
            let appPages = internalPages - min(internalPages, purgeablePages)
            let usedBytes = (appPages + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * UInt64(pageSize)
            memoryUsed = min(memoryTotal, usedBytes)
        }
        memoryPressure = Self.readMemoryPressure()
        if recordAlert && hasCPUDiff {
            systemAlert = alertTracker.update(cpu: cpu, memoryPressure: memoryPressure)
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastDiskSample >= 15 {
            lastDiskSample = now
            var root = URL(fileURLWithPath: "/")
            root.removeAllCachedResourceValues()
            if let values = try? root.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ]) {
                let total = UInt64(max(0, values.volumeTotalCapacity ?? 0))
                let availRaw = values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)
                let available = min(total, UInt64(max(0, availRaw)))
                let used = total > available ? total - available : 0
                if total > 0 {
                    diskTotal = total
                    diskAvailable = available
                    diskUsed = used
                }
            }
        }

        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return }
        defer { freeifaddrs(first) }
        var current: [String: (UInt32, UInt32)] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard item.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_UP) == UInt32(IFF_UP),
                  let data = item.ifa_data else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let values = data.assumingMemoryBound(to: if_data.self).pointee
            current[name] = (values.ifi_ibytes, values.ifi_obytes)
        }
        let netNow = ProcessInfo.processInfo.systemUptime
        let elapsed = max(netNow - timestamp, 0.001)
        download = 0
        upload = 0
        for (name, pair) in current {
            guard let old = counters[name] else { continue }
            download += Self.delta(pair.0, old.0) / elapsed
            upload += Self.delta(pair.1, old.1) / elapsed
        }
        counters = current
        timestamp = netNow
    }

    static func delta(_ new: UInt32, _ old: UInt32) -> Double {
        guard new >= old || (old > 0xE0000000 && new < 0x20000000) else { return 0 }
        return Double(new &- old)
    }

    private static func readMemoryPressure() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0, level > 0 {
            return Int(level)
        }
        return 1
    }
}
