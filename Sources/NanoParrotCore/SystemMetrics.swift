import Foundation
import Darwin

public struct SystemMetrics {
    public private(set) var cpu = 0.0
    public private(set) var download = 0.0
    public private(set) var upload = 0.0
    public private(set) var memoryPressure = 1
    public private(set) var systemAlert: SystemAlert?
    private var previousTicks: [UInt32] = []
    private var counters: [String: (UInt32, UInt32)] = [:]
    private var timestamp = ProcessInfo.processInfo.systemUptime
    private var alertTracker = SystemAlertTracker()

    public init() {}

    public static func fps(cpu: Double) -> Double {
        let clamped = min(100, max(0, cpu))
        return 4.5 + 31.5 * pow(clamped / 100, 0.7)
    }

    public mutating func sample(recordAlert: Bool = true) {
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
        memoryPressure = Self.readMemoryPressure()
        if recordAlert && hasCPUDiff {
            systemAlert = alertTracker.update(cpu: cpu, memoryPressure: memoryPressure)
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
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(now - timestamp, 0.001)
        download = 0
        upload = 0
        for (name, pair) in current {
            guard let old = counters[name] else { continue }
            download += Self.delta(pair.0, old.0) / elapsed
            upload += Self.delta(pair.1, old.1) / elapsed
        }
        counters = current
        timestamp = now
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
