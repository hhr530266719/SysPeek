import Foundation

// MARK: - Enumerations

public enum MemoryPressure: String, Codable, Sendable {
    case normal, warning, critical, unknown

    public var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "警告"
        case .critical: return "严重"
        case .unknown: return "未知"
        }
    }
}

public enum ThermalState: String, Codable, Sendable {
    case nominal, fair, serious, critical, unknown

    public var label: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "偏高"
        case .serious: return "严重"
        case .critical: return "临界"
        case .unknown: return "未知"
        }
    }
}

/// Which metric the process table is ranked by.
public enum ProcessSort: String, Codable, Sendable, CaseIterable {
    case cpu, memory, disk, energy, wakeups, pid, name

    public var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .disk: return "磁盘"
        case .energy: return "能耗"
        case .wakeups: return "唤醒"
        case .pid: return "PID"
        case .name: return "名称"
        }
    }
}

// MARK: - CPU

/// Which kind of core a logical CPU is.
public enum CoreClass: String, Codable, Sendable, Hashable, CaseIterable {
    case performance
    case efficiency
    /// Intel Macs and any machine that does not report performance levels.
    case unknown

    /// One-character tag used in dense layouts.
    public var shortLabel: String {
        switch self {
        case .performance: return "P"
        case .efficiency: return "E"
        case .unknown: return "C"
        }
    }

    public var label: String {
        switch self {
        case .performance: return "性能核"
        case .efficiency: return "能效核"
        case .unknown: return "核心"
        }
    }
}

/// Works out which logical CPUs are performance cores and which are efficiency
/// cores.
///
/// Apple Silicon numbers the efficiency block **first**. That was measured, not
/// assumed: pinning four threads at `background` QoS lights up CPUs 0-3 on an
/// M1 (4E+4P) and 0-5 on an M5 (6E+4P), while `userInteractive` threads light up
/// 4-7 and 6-9 respectively. The sysctls give the counts (`hw.perflevel0` is
/// Performance, `hw.perflevel1` is Efficiency) but not the mapping.
///
/// Runtime detection by that method is not an option -- it would mean burning
/// every core for seconds at startup, which is indefensible in a tool whose
/// whole purpose is to watch power. So the convention is encoded here, guarded
/// by the count check: if the blocks do not add up to the logical CPU count the
/// answer degrades to `unknown` rather than colouring cores by a guess.
public enum CoreTopology {
    public static func classes(count: Int, efficiencyCores: Int, performanceCores: Int) -> [CoreClass] {
        guard count > 0 else { return [] }
        guard efficiencyCores > 0, performanceCores > 0,
              efficiencyCores + performanceCores == count
        else {
            return Array(repeating: .unknown, count: count)
        }
        return (0..<count).map { $0 < efficiencyCores ? .efficiency : .performance }
    }

    /// Splits an array parallel to `classes` into contiguous groups, preserving
    /// the original index of every element.
    public static func group<T>(_ values: [T], by classes: [CoreClass]) -> [(coreClass: CoreClass, items: [(index: Int, value: T)])] {
        guard values.count == classes.count else { return [] }
        var order = [CoreClass]()
        var buckets = [CoreClass: [(index: Int, value: T)]]()
        for (index, value) in values.enumerated() {
            let coreClass = classes[index]
            if buckets[coreClass] == nil {
                order.append(coreClass)
                buckets[coreClass] = []
            }
            buckets[coreClass]?.append((index: index, value: value))
        }
        // Performance first: it is the block people are actually asking about.
        order.sort { lhs, rhs in
            let rank: (CoreClass) -> Int = { $0 == .performance ? 0 : ($0 == .efficiency ? 1 : 2) }
            return rank(lhs) < rank(rhs)
        }
        return order.map { (coreClass: $0, items: buckets[$0] ?? []) }
    }
}

public struct CPUSample: Codable, Sendable {
    /// Fraction of the whole machine (0...1). 1.0 means every core saturated.
    public var usage: Double = 0
    public var user: Double = 0
    public var system: Double = 0
    public var nice: Double = 0
    public var idle: Double = 1
    /// Per-logical-core usage, 0...1. Populated only when the scope asks for it.
    public var perCore: [Double] = []
    /// Core class parallel to `perCore`. Empty when per-core data is not
    /// collected; all `.unknown` on machines without performance levels.
    public var perCoreClass: [CoreClass] = []
    public var coreCount: Int = 0
    public var physicalCores: Int = 0
    public var performanceCores: Int = 0
    public var efficiencyCores: Int = 0
    public var loadAverage1: Double = 0
    public var loadAverage5: Double = 0
    public var loadAverage15: Double = 0

    public init() {}

    public static let zero = CPUSample()
}

// MARK: - Memory

public struct MemorySample: Codable, Sendable {
    public var total: UInt64 = 0
    /// Activity Monitor's "Memory Used": app + wired + compressed. Cached files
    /// are reported separately, so this reads *lower* than `top`.
    public var used: UInt64 = 0
    /// `top`'s "PhysMem: N used": everything that is not free, cached files
    /// included. The two conventions differ by roughly the size of the file
    /// cache — on a quiet 8 GB machine that is over a gigabyte — so both are
    /// exposed rather than picking one and looking wrong to half the people
    /// who cross-check.
    public var usedIncludingCached: UInt64 = 0
    public var app: UInt64 = 0
    public var wired: UInt64 = 0
    public var compressed: UInt64 = 0
    public var cached: UInt64 = 0
    /// `free_count` pages, which already include speculative pages. This is
    /// what `vm_stat` prints as "Pages free + Pages speculative".
    public var free: UInt64 = 0
    public var purgeable: UInt64 = 0
    public var swapTotal: UInt64 = 0
    public var swapUsed: UInt64 = 0
    public var swapFree: UInt64 = 0
    public var pressure: MemoryPressure = .unknown
    public var pageSize: UInt64 = 4096
    /// Derived at sample time rather than computed on access, so that JSON
    /// consumers get the ratio without having to reimplement it.
    public var usedFraction: Double = 0
    public var swapFraction: Double = 0

    public init() {}
}

// MARK: - Processes

public struct ProcessSample: Codable, Sendable, Identifiable {
    public var pid: Int32 = 0
    public var name: String = ""
    public var path: String = ""
    /// Percent of a single core, matching the convention used by `top`.
    public var cpu: Double = 0
    public var cpuTime: Double = 0
    /// `ri_phys_footprint` — the metric Activity Monitor labels "Memory".
    public var memory: UInt64 = 0
    public var memoryFraction: Double = 0
    public var threads: Int = 0
    public var diskRead: Double = 0
    public var diskWrite: Double = 0
    /// `ri_energy_nj` delta converted to watts.
    public var energyWatts: Double = 0
    /// Interrupt + package-idle wakeups per second. The single best proxy for
    /// how much a background process costs you in battery life.
    public var wakeups: Double = 0
    /// Instructions retired per cycle over the interval.
    public var ipc: Double = 0
    public var userTime: Double = 0
    public var systemTime: Double = 0
    /// Kernel start timestamp for this PID. Used internally to detect PID reuse
    /// so a recycled PID can never produce a bogus counter delta.
    public var startToken: UInt64 = 0

    public init() {}

    public var id: Int32 { pid }

    public var diskTotal: Double { diskRead + diskWrite }
}

// MARK: - Network

public struct NetworkInterfaceSample: Codable, Sendable, Identifiable {
    public var name: String = ""
    public var received: Double = 0
    public var sent: Double = 0
    public var totalReceived: UInt64 = 0
    public var totalSent: UInt64 = 0
    public var packetsReceived: UInt64 = 0
    public var packetsSent: UInt64 = 0
    public var inputErrors: UInt64 = 0
    public var outputErrors: UInt64 = 0
    public var isLoopback: Bool = false
    public var isUp: Bool = false
    /// Virtual/tunnel/bridge interfaces (utun, awdl, bridge, vmenet, ...). They
    /// are listed in `interfaces` for completeness but excluded from the
    /// headline totals so VPN/VM traffic is not counted twice.
    public var isVirtual: Bool = false

    public init() {}

    public var id: String { name }
}

public struct NetworkSample: Codable, Sendable {
    public var interfaces: [NetworkInterfaceSample] = []
    public var received: Double = 0
    public var sent: Double = 0
    public var totalReceived: UInt64 = 0
    public var totalSent: UInt64 = 0

    public init() {}
}

// MARK: - Disk

public struct VolumeSample: Codable, Sendable, Identifiable {
    public var mountPoint: String = ""
    public var name: String = ""
    public var fileSystem: String = ""
    public var total: UInt64 = 0
    public var free: UInt64 = 0
    public var isRemovable: Bool = false
    /// Derived at sample time so the JSON is self-contained.
    public var used: UInt64 = 0
    public var usedFraction: Double = 0

    public init() {}

    public var id: String { mountPoint }
}

public struct DiskSample: Codable, Sendable {
    public var volumes: [VolumeSample] = []
    public var readBytesPerSecond: Double = 0
    public var writeBytesPerSecond: Double = 0
    public var readOpsPerSecond: Double = 0
    public var writeOpsPerSecond: Double = 0
    public var totalReadBytes: UInt64 = 0
    public var totalWriteBytes: UInt64 = 0

    public init() {}
}

// MARK: - Battery

public struct BatterySample: Codable, Sendable {
    public var isPresent: Bool = false
    public var percentage: Int = 0
    public var isCharging: Bool = false
    public var isPluggedIn: Bool = false
    public var isFullyCharged: Bool = false
    public var minutesRemaining: Int?
    public var cycleCount: Int = 0
    /// Full-charge capacity relative to design capacity, 0...1.
    public var healthFraction: Double = 0
    public var temperature: Double?
    public var voltage: Double = 0
    /// Positive while charging, negative while discharging.
    public var amperage: Double = 0
    /// Positive means power flowing into the battery.
    public var watts: Double = 0
    public var designCapacity: Int = 0
    public var maxCapacity: Int = 0
    public var currentCapacity: Int = 0
    public var adapterWatts: Int?
    public var condition: String = ""

    public init() {}
}

// MARK: - Thermal

public struct SensorSample: Codable, Sendable, Identifiable {
    public var name: String = ""
    public var value: Double = 0
    /// One of `cpu`, `gpu`, `battery`, `other`. Set by the backend rather than
    /// guessed from the name, so classification stays reliable.
    public var role: String = "other"

    public init() {}

    public var id: String { name }
}

public struct ThermalSample: Codable, Sendable {
    public var state: ThermalState = .unknown
    public var cpuTemperature: Double?
    public var gpuTemperature: Double?
    public var batteryTemperature: Double?
    public var fanRPMs: [Int] = []
    public var sensors: [SensorSample] = []
    /// Which backend produced the temperatures: `smc`, `hid`, or `unavailable`.
    public var source: String = "unavailable"

    public init() {}
}

// MARK: - Media engine

/// Power drawn by the SoC blocks that `GPUSample` cannot see.
///
/// The GPU utilisation number comes from `IOAccelerator`, which measures the 3D
/// pipe only. Video decode runs on a separate hardware block, so a machine can
/// be software-decoding 8K video on six CPU cores while the "GPU" reads 15 %.
/// `decoderWatts` is the missing half of that picture: it is non-zero only when
/// the *hardware* decoder is doing the work.
public struct MediaEngineSample: Codable, Sendable {
    /// Bytes per second moved by the video decoder. Measured on an M1: exactly
    /// **0** while idle and **~8 GB per 2 s window** when hardware-decoding
    /// 1080p H.264, so a couple of hundred kilobytes per second is already an
    /// unambiguous "yes". This is the primary hard-decode indicator because
    /// unlike energy it needs no long averaging window.
    public var decoderBytesPerSecond: Double = 0
    /// Watts drawn by the video decoder, from the SoC energy counters. The
    /// absolute numbers are small — 0.005 W decoding 1080p H.264 on an M1,
    /// 0.000 W idle — so this is informative rather than decisive.
    public var decoderWatts: Double = 0
    /// Watts drawn by the video encoder.
    public var encoderWatts: Double = 0
    /// Watts drawn by the GPU, per the SoC's own energy counters. Complements
    /// `GPUSample.utilization`: busy and power-hungry are different questions.
    public var gpuWatts: Double = 0
    /// Seconds the reading was averaged over.
    public var sampleWindow: Double = 0
    /// False when IOReport is unavailable, or on machines with no reporting
    /// group at all.
    public var available: Bool = false
    /// True only when a decoder-traffic channel was actually found and
    /// subscribed. On an M5 the `AMC Stats` counters exist in the channel list
    /// but never appear in a sample, so `decoderBytesPerSecond` would sit at a
    /// permanent zero. Without this flag that reads as "hardware decode is
    /// idle", which is a *false negative* — worse than admitting ignorance.
    public var decoderReporting: Bool = false

    public init() {}

    public var mediaEngineWatts: Double { decoderWatts + encoderWatts }

    /// True when the hardware decoder is doing visible work. Thresholds are far
    /// above the idle floor (0 B/s, 0 mJ) and far below real decode traffic,
    /// so neither a short window nor counter quantisation can trip them.
    public var isHardwareDecoding: Bool { decoderBytesPerSecond > 64 * 1024 }
}

// MARK: - GPU

public struct GPUSample: Codable, Sendable {
    public var name: String = ""
    public var utilization: Double = 0
    public var rendererUtilization: Double = 0
    public var tilerUtilization: Double = 0
    public var memoryInUse: UInt64 = 0
    public var available: Bool = false

    public init() {}
}

// MARK: - System identity

public struct SystemInfo: Codable, Sendable {
    public var model: String = ""
    public var chip: String = ""
    public var osVersion: String = ""
    public var hostName: String = ""
    public var uptime: TimeInterval = 0
    public var logicalCores: Int = 0
    public var physicalCores: Int = 0
    public var memoryTotal: UInt64 = 0

    public init() {}
}

// MARK: - Snapshot

/// One complete, immutable observation of the machine.
public struct Snapshot: Codable, Sendable {
    public var timestamp: Date = Date()
    public var cpu: CPUSample = CPUSample()
    public var memory: MemorySample = MemorySample()
    public var processes: [ProcessSample] = []
    /// Every PID the kernel reported.
    public var processCount: Int = 0
    /// PIDs SysPeek could fully instrument. The remainder belong to other users
    /// and require root to inspect (see `ProcessSampler`).
    public var processReadableCount: Int = 0
    public var processRestrictedCount: Int = 0
    public var network: NetworkSample = NetworkSample()
    public var disk: DiskSample = DiskSample()
    public var battery: BatterySample = BatterySample()
    public var thermal: ThermalSample = ThermalSample()
    public var gpu: GPUSample = GPUSample()
    public var media: MediaEngineSample = MediaEngineSample()
    public var system: SystemInfo = SystemInfo()
    /// Wall time the sampling pass itself took. The headline performance number.
    public var sampleDuration: TimeInterval = 0

    public init() {}
}

// MARK: - Sampling scope

/// Controls how much work each tick performs.
///
/// This is the main power knob: a closed menu bar popover only needs aggregate
/// CPU and memory, which costs two Mach calls, while a full process table costs
/// one `rusage` syscall per running process.
public struct SamplingScope: Sendable, Equatable {
    public var processes: Bool = true
    /// Extra per-process syscalls (`proc_pidinfo` for thread counts).
    public var processDetails: Bool = true
    public var perCore: Bool = true
    /// While `processes` is off, keep a cheap `proc_pid_rusage` baseline so the
    /// first expanded/one-shot sample already has a valid delta window instead
    /// of reporting zeros (or averaging over the whole disabled period).
    public var processBaseline: Bool = false
    /// Same idea for per-core CPU ticks while `perCore` is off.
    public var perCoreBaseline: Bool = false
    public var network: Bool = true
    public var disk: Bool = true
    public var battery: Bool = true
    public var thermal: Bool = true
    public var gpu: Bool = true
    /// SoC block power from IOReport. Cheap when subscribed narrowly.
    public var media: Bool = true
    public var topProcessCount: Int = 12
    public var processSort: ProcessSort = .cpu

    public init() {}

    /// Two Mach calls. Used when nothing is looking at the detail.
    public static var minimal: SamplingScope {
        var scope = SamplingScope()
        scope.processes = false
        scope.processDetails = false
        scope.perCore = false
        scope.network = false
        scope.disk = false
        scope.battery = false
        scope.thermal = false
        scope.gpu = false
        scope.media = false
        return scope
    }

    public static var standard: SamplingScope {
        var scope = SamplingScope()
        scope.perCore = false
        scope.processDetails = false
        scope.topProcessCount = 8
        return scope
    }

    public static var full: SamplingScope { SamplingScope() }
}
