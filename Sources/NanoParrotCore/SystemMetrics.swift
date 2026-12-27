import Foundation
import Darwin

public struct ProcessUsage: Identifiable, Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let value: String
    public var id: Int32 { pid }
}

public struct VolumeUsage: Identifiable, Sendable, Equatable {
    public let path: String
    public let name: String
    public let used: UInt64
    public let available: UInt64
    public let total: UInt64
    public let usage: Double
    public var id: String { path }
}

public struct SystemMetrics {
    public private(set) var cpu = 0.0
    public private(set) var cpuUser = 0.0
    public private(set) var cpuSystem = 0.0
    public private(set) var cpuIdle = 100.0
    public private(set) var loadAverage: (Double, Double, Double) = (0, 0, 0)
    public private(set) var topCPUProcesses: [ProcessUsage] = []
    public private(set) var cpuProcessesReady = false
    public private(set) var download = 0.0
    public private(set) var upload = 0.0
    public private(set) var memoryUsed: UInt64 = 0
    public private(set) var memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    public private(set) var memoryApp: UInt64 = 0
    public private(set) var memoryWired: UInt64 = 0
    public private(set) var memoryCompressed: UInt64 = 0
    public private(set) var memoryCache: UInt64 = 0
    public private(set) var swapUsed: UInt64 = 0
    public private(set) var swapTotal: UInt64 = 0
    public private(set) var memoryPressure = 1
    public private(set) var memoryPressurePercent: Int = 0
    public private(set) var topMemoryProcesses: [ProcessUsage] = []
    public private(set) var diskUsed: UInt64 = 0
    public private(set) var diskAvailable: UInt64 = 0
    public private(set) var diskStrictAvailable: UInt64 = 0
    public private(set) var diskTotal: UInt64 = 0
    public private(set) var externalVolumes: [VolumeUsage] = []
    public private(set) var systemAlert: SystemAlert?
    private let wallClock: () -> Date
    private let pressureReader: () -> Int
    private var lastWallDate: Date?
    private var previousTicks: [UInt32] = []
    private var counters: [String: (UInt32, UInt32)] = [:]
    private var timestamp = ProcessInfo.processInfo.systemUptime
    private var lastDiskSample = -Double.infinity
    private var alertTracker = SystemAlertTracker()
    private var processCPUTicks: [Int32: UInt64] = [:]
    private var lastProcessMachTicks: UInt64 = 0

    public var memoryUsage: Double {
        guard memoryTotal > 0 else { return 0 }
        return min(1, max(0, Double(memoryUsed) / Double(memoryTotal)))
    }

    public var memoryPressureLabel: String {
        memoryPressure >= 4 ? "严重" : (memoryPressure >= 2 ? "警告" : "正常")
    }

    public var memoryPressureSummary: String {
        Self.formatMemoryPressure(percent: memoryPressurePercent, level: memoryPressure)
    }

    public var diskUsage: Double {
        guard diskTotal > 0 else { return 0 }
        return min(1, max(0, Double(diskUsed) / Double(diskTotal)))
    }

    public var diskPurgeable: UInt64 {
        diskAvailable > diskStrictAvailable ? diskAvailable - diskStrictAvailable : 0
    }

    public var secondsSinceLastDiskSample: Double {
        ProcessInfo.processInfo.systemUptime - lastDiskSample
    }

    public init() {
        wallClock = { Date() }
        pressureReader = { Self.readMemoryPressure() }
    }

    init(
        wallClock: @escaping () -> Date,
        pressureReader: @escaping () -> Int = { SystemMetrics.readMemoryPressure() }
    ) {
        self.wallClock = wallClock
        self.pressureReader = pressureReader
    }

    public mutating func resetAfterWake() {
        previousTicks.removeAll(keepingCapacity: true)
        counters.removeAll(keepingCapacity: true)
        alertTracker.reset()
        systemAlert = nil
        lastWallDate = nil
        clearProcessBaseline()
    }

    public mutating func clearCPUBaseline() {
        processCPUTicks.removeAll(keepingCapacity: false)
        lastProcessMachTicks = 0
        cpuProcessesReady = false
        topCPUProcesses = []
    }

    public mutating func clearMemoryProcesses() {
        topMemoryProcesses = []
    }

    public mutating func clearProcessBaseline() {
        clearCPUBaseline()
        topMemoryProcesses = []
    }

    public static let nodFrameCount = 6

    public static func fps(cpu: Double) -> Double {
        let minFPS = 1.0
        let maxFPS = 5.0 * Double(nodFrameCount)
        guard cpu.isFinite else { return cpu > 0 ? maxFPS : minFPS }
        let clamped = min(100, max(0, cpu))
        return minFPS + (maxFPS - minFPS) * (clamped / 100)
    }

    public static func preemptedDelay(elapsed: Double, remaining: Double, targetInterval: Double) -> Double? {
        let desired = max(0, targetInterval - max(0, elapsed))
        guard remaining > desired + 0.005 else { return nil }
        return desired
    }

    public static func formatMemoryPressure(percent: Int, level: Int) -> String {
        let label = level >= 4 ? "严重" : (level >= 2 ? "警告" : "正常")
        return "压力 \(min(100, max(0, percent)))% · \(label)"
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

    public static func formatBytesCompact(_ bytes: UInt64) -> String {
        let gib = 1_073_741_824.0
        let mib = 1_048_576.0
        let kib = 1024.0
        let b = Double(bytes)
        if b >= gib { return String(format: b >= 100 * gib ? "%.0fG" : "%.1fG", b / gib) }
        if b >= mib { return String(format: "%.0fM", b / mib) }
        if b >= kib { return String(format: "%.0fK", b / kib) }
        return "\(bytes)B"
    }

    public static func formatDiskCompact(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        if b >= 1_000_000_000_000 { return String(format: "%.2fT", b / 1_000_000_000_000.0) }
        if b >= 1_000_000_000 { return String(format: "%.1fG", b / 1_000_000_000.0) }
        if b >= 1_000_000 { return String(format: "%.0fM", b / 1_000_000.0) }
        return "0.0G"
    }

    static func processCPUPercent(
        currentTicks: UInt64,
        previousTicks: UInt64,
        numer: UInt32,
        denom: UInt32,
        elapsedNs: Double,
        coreCount: Int
    ) -> Double {
        guard currentTicks >= previousTicks, elapsedNs > 0 else { return 0 }
        let deltaNs = Double(currentTicks &- previousTicks) * Double(numer) / Double(max(1, denom))
        let capacityNs = elapsedNs * Double(max(1, coreCount))
        return min(100, max(0, deltaNs / capacityNs * 100))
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
                var user = 0.0, sys = 0.0, idle = 0.0
                for i in ticks.indices {
                    let delta = Double(ticks[i] &- previousTicks[i])
                    switch Int32(i % Int(CPU_STATE_MAX)) {
                    case CPU_STATE_USER, CPU_STATE_NICE: user += delta
                    case CPU_STATE_SYSTEM: sys += delta
                    case CPU_STATE_IDLE: idle += delta
                    default: break
                    }
                }
                let total = user + sys + idle
                if total > 0 {
                    cpu = (user + sys) / total * 100
                    cpuUser = user / total * 100
                    cpuSystem = sys / total * 100
                    cpuIdle = idle / total * 100
                    hasCPUDiff = true
                }
            }
            previousTicks = ticks
        }

        var loads = [Double](repeating: 0, count: 3)
        if getloadavg(&loads, 3) == 3 {
            loadAverage = (max(0, loads[0]), max(0, loads[1]), max(0, loads[2]))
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
            let ps = UInt64(pageSize)
            let internalPages = UInt64(vm.internal_page_count)
            let purgeablePages = UInt64(vm.purgeable_count)
            let appPages = internalPages - min(internalPages, purgeablePages)
            let wiredPages = UInt64(vm.wire_count)
            let compressedPages = UInt64(vm.compressor_page_count)
            memoryApp = min(memoryTotal, appPages * ps)
            memoryWired = min(memoryTotal, wiredPages * ps)
            memoryCompressed = min(memoryTotal, compressedPages * ps)
            memoryCache = (UInt64(vm.external_page_count) + purgeablePages) * ps
            memoryUsed = min(memoryTotal, (appPages + wiredPages + compressedPages) * ps)
        }
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            swapUsed = swap.xsu_used
            swapTotal = swap.xsu_total
        }
        memoryPressure = pressureReader()
        memoryPressurePercent = Self.readMemoryPressurePercent(fallbackLevel: memoryPressure)
        if recordAlert {
            systemAlert = alertTracker.update(cpu: hasCPUDiff ? cpu : nil, memoryPressure: memoryPressure)
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastDiskSample >= 15 {
            refreshDiskNow()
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

    public mutating func refreshDiskNow() {
        lastDiskSample = ProcessInfo.processInfo.systemUptime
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
                diskTotal = total
                diskAvailable = available
                diskStrictAvailable = strict
                diskUsed = used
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
        ) else { return }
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
        externalVolumes = vols.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public mutating func sampleProcesses(includeCPU: Bool, includeMemory: Bool, appNames: [Int32: String]) {
        if !includeCPU { clearCPUBaseline() }
        if !includeMemory { clearMemoryProcesses() }
        guard includeCPU || includeMemory else { return }

        let estimate = max(64, Int(proc_listallpids(nil, 0)) + 32)
        var pids = [pid_t](repeating: 0, count: estimate)
        let filled = pids.withUnsafeMutableBytes { buf in
            Int(proc_listallpids(buf.baseAddress, Int32(buf.count)))
        }
        let count = min(pids.count, max(0, filled))
        guard count > 0 else { return }

        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let nowMach = mach_absolute_time()
        let hasPrev = includeCPU && lastProcessMachTicks > 0 && nowMach > lastProcessMachTicks
        let elapsedNs = hasPrev
            ? Double(nowMach &- lastProcessMachTicks) * Double(tb.numer) / Double(max(1, tb.denom))
            : 0
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)

        var nextTicks: [Int32: UInt64] = includeCPU ? Dictionary(minimumCapacity: count) : [:]
        var cpuRanked: [(Int32, Double)] = []
        var memRanked: [(Int32, UInt64)] = []

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            var ri = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &ri) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }
            if includeCPU {
                let ticks = ri.ri_user_time &+ ri.ri_system_time
                nextTicks[pid] = ticks
                if hasPrev, elapsedNs >= 50_000_000, let oldTicks = processCPUTicks[pid] {
                    let pct = Self.processCPUPercent(
                        currentTicks: ticks,
                        previousTicks: oldTicks,
                        numer: tb.numer,
                        denom: tb.denom,
                        elapsedNs: elapsedNs,
                        coreCount: cores
                    )
                    if pct >= 0.1 { cpuRanked.append((pid, pct)) }
                }
            }
            if includeMemory && ri.ri_phys_footprint > 0 {
                memRanked.append((pid, ri.ri_phys_footprint))
            }
        }

        if includeCPU {
            if hasPrev && elapsedNs >= 50_000_000 {
                cpuRanked.sort { $0.1 > $1.1 }
                topCPUProcesses = cpuRanked.prefix(3).map { pid, pct in
                    ProcessUsage(pid: pid, name: Self.processName(pid: pid, appNames: appNames), value: String(format: "%.1f%%", pct))
                }
                cpuProcessesReady = true
                processCPUTicks = nextTicks
                lastProcessMachTicks = nowMach
            } else if !hasPrev {
                processCPUTicks = nextTicks
                lastProcessMachTicks = nowMach
                cpuProcessesReady = false
                topCPUProcesses = []
            }
        }

        if includeMemory {
            memRanked.sort { $0.1 > $1.1 }
            topMemoryProcesses = memRanked.prefix(3).map { pid, bytes in
                ProcessUsage(pid: pid, name: Self.processName(pid: pid, appNames: appNames), value: Self.formatBytesCompact(bytes))
            }
        }
    }

    private static func processName(pid: Int32, appNames: [Int32: String]) -> String {
        if let app = appNames[pid], !app.isEmpty { return app }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            let path = String(cString: pathBuf)
            let last = URL(fileURLWithPath: path).lastPathComponent
            if !last.isEmpty { return last }
        }
        var nameBuf = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 {
            let short = String(cString: nameBuf)
            if !short.isEmpty { return short }
        }
        return "PID \(pid)"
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

    private static func readMemoryPressurePercent(fallbackLevel: Int) -> Int {
        var freeLevel: Int32 = -1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_level", &freeLevel, &size, nil, 0) == 0,
           (0...100).contains(freeLevel) {
            return min(100, max(0, 100 - Int(freeLevel)))
        }
        return fallbackLevel >= 4 ? 90 : (fallbackLevel >= 2 ? 65 : 25)
    }
}
