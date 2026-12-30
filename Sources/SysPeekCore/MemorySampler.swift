import Darwin
import Foundation

/// Static facts about the machine, resolved once at process start.
public enum SystemProbe {
    public static let logicalCores: Int = Int(sysctlInt64("hw.logicalcpu") ?? 0)
    public static let physicalCores: Int = Int(sysctlInt64("hw.physicalcpu") ?? 0)
    public static let performanceCores: Int = Int(sysctlInt64("hw.perflevel0.logicalcpu") ?? 0)
    public static let efficiencyCores: Int = Int(sysctlInt64("hw.perflevel1.logicalcpu") ?? 0)

    public static let memoryTotal: UInt64 = UInt64(sysctlInt64("hw.memsize") ?? 0)

    public static let pageSize: UInt64 = {
        var size: vm_size_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        if host_page_size(host, &size) == KERN_SUCCESS, size > 0 {
            return UInt64(size)
        }
        return UInt64(sysconf(_SC_PAGESIZE))
    }()

    public static let chipName: String = {
        if let brand = sysctlString("machdep.cpu.brand_string"), !brand.isEmpty {
            return brand
        }
        return sysctlString("hw.model") ?? "Unknown"
    }()

    public static let modelIdentifier: String = sysctlString("hw.model") ?? ""

    public static let hostName: String = {
        var name = [CChar](repeating: 0, count: 256)
        if gethostname(&name, name.count - 1) == 0 {
            return String(cString: name)
        }
        return ProcessInfo.processInfo.hostName
    }()

    public static let osVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }()

    /// Seconds since boot, including time spent asleep.
    ///
    /// `mach_continuous_time` is monotonic and unaffected by wall-clock
    /// adjustments. The earlier `kern.boottime` subtraction jumped when the
    /// system clock was changed, and its fallback (`systemUptime`, based on
    /// `mach_absolute_time`) silently dropped every hour the Mac had slept.
    public static func uptime() -> TimeInterval {
        machDeltaToSeconds(mach_continuous_time())
    }

    public static func info() -> SystemInfo {
        var info = SystemInfo()
        info.model = modelIdentifier
        info.chip = chipName
        info.osVersion = osVersion
        info.hostName = hostName
        info.uptime = uptime()
        info.logicalCores = logicalCores
        info.physicalCores = physicalCores
        info.memoryTotal = memoryTotal
        return info
    }
}

/// Reads virtual-memory statistics via `host_statistics64`.
///
/// This is a single Mach trap returning a stack struct — no allocation, no
/// syscall into the BSD layer. It provides the same numbers `vm_stat` prints.
public final class MemorySampler {
    private let host: host_t
    private let pageSize: UInt64

    public init() {
        host = mach_host_self()
        pageSize = SystemProbe.pageSize
    }

    deinit {
        mach_port_deallocate(mach_task_self_, host)
    }

    public func sample() -> MemorySample {
        var result = MemorySample()
        result.pageSize = pageSize
        result.total = SystemProbe.memoryTotal

        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )

        let status = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(host, HOST_VM_INFO64, rebound, &count)
            }
        }

        if status == KERN_SUCCESS {
            let page = pageSize
            let purgeable = UInt64(stats.purgeable_count) * page
            let internalPages = UInt64(stats.internal_page_count) * page
            let externalPages = UInt64(stats.external_page_count) * page

            result.purgeable = purgeable
            result.app = internalPages > purgeable ? internalPages - purgeable : 0
            result.wired = UInt64(stats.wire_count) * page
            result.compressed = UInt64(stats.compressor_page_count) * page
            result.cached = externalPages
            // `free_count` already includes speculative pages (see
            // mach/vm_statistics.h: "speculative pages are already accounted
            // for in free_count"). Adding speculative_count again double-counts
            // them; vm_stat's "Pages free" is free_count - speculative_count.
            result.free = UInt64(stats.free_count) * page
            result.used = result.app + result.wired + result.compressed

            // `top` counts the file cache as used. Verified against `top`'s own
            // "PhysMem" line: active + inactive + wired + compressor matches it
            // to within one page.
            result.usedIncludingCached =
                (UInt64(stats.active_count) + UInt64(stats.inactive_count)
                    + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        }

        // Swap: single sysctl, and the value is tiny.
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            result.swapTotal = swap.xsu_total
            result.swapUsed = swap.xsu_used
            result.swapFree = swap.xsu_avail
        }

        result.pressure = readPressure()

        result.usedFraction = result.total == 0 ? 0 : Double(result.used) / Double(result.total)
        result.swapFraction = result.swapTotal == 0 ? 0 : Double(result.swapUsed) / Double(result.swapTotal)
        return result
    }

    private func readPressure() -> MemoryPressure {
        // `kern.memorystatus_vm_pressure_level` mirrors the value the kernel
        // feeds to dispatch's memory-pressure source.
        guard let level = sysctlUInt32("kern.memorystatus_vm_pressure_level") else {
            return .unknown
        }
        switch level {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unknown
        }
    }
}
